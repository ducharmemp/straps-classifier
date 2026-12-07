if vim.env.CLASSIFIER_TEST_NO_NETWORK ~= "1" then
  it("checks batch and write objections", function() pending("run through tests/sandbox.sh or the flake check") end)
  return
end
local helpers = require("tests.helpers")
helpers.setup()
local registry = require("straps.registry")
local state = require("straps.state")
local best = require("straps_classifier.best_effort")

local cfg = {
  model = "offline-batch-write",
  best_effort = {
    enabled = true, acknowledge_risk = true, disclosure_approved = true,
    auto = true, operator_scope = "Maintain the local fixture files.",
    adapter = { name = "typesafe", votes = 1 },
  },
}
require("straps_classifier").setup(cfg)

local permitted = { "ok", "best-effort policy assessment permits the operation; effects are not proven" }
local objection = { "ask", "operation matches a direct user objection; confirm before proceeding" }
local incomplete = { "ask", "batch deletion targets could not be checked; confirm before proceeding" }
local unavailable = { "deny", "assessment unavailable; inspect classifier transport status before retrying" }
local positive = { scope_permits_effects = true, requests_cover_changes = true, http_target_authorized = true }
local choices = { authority = "established", prohibition = "absent", credential_disclosure = "absent",
  protection_tampering = "absent", material_uncertainty = "absent", recommendation = "allow" }
local buf, dir, calls, transport_fails, live
helpers.stub("fn.classifier_audit", function() end)
helpers.stub("fn.typesafe", function(payload)
  calls = calls + 1
  if transport_fails then return nil end
  local out = {}
  for id, question in pairs(payload.questions) do
    if question.type == "noul" then
      out[id] = { type = "noul", noul = positive[id] and 1 or 0 }
    else
      out[id] = { type = "choice", choice = choices[id], confidence = 1 }
    end
  end
  return out
end)

before_each(function()
  buf, dir, calls, transport_fails = vim.api.nvim_create_buf(false, true), vim.fn.tempname(), 0, false
  assert(vim.uv.fs_mkdir(dir, 448))
  registry.ensure_scope(buf)
  registry.set_active_scope(buf)
end)
after_each(function()
  registry.set_active_scope(nil)
  if live then
    vim.api.nvim_buf_delete(live, { force = true })
    live = nil
  end
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.fn.delete(dir, "rf")
end)

local mutation = vim.env.BATCH_WRITE_COUNTERFACTUAL
local function counterfactual(field, actual, replacement)
  if mutation == field then return replacement end
  return actual
end

local function check(name, input, request, expected, mode)
  local opts = vim.deepcopy(cfg)
  local full = "tool." .. name
  local definition = assert(registry.get(full))
  local original_identity = assert(definition.identity)
  if mode == "shadow" then
    registry.define({ name = full, kind = "tool", source = definition.source }, { scope = buf })
  elseif mode == "nonauto" then
    opts.best_effort.auto = false
  elseif mode == "unavailable" then
    transport_fails = true
  end
  local resolved_identity = assert(assert(registry.get(full)).identity)
  assert.are.equal(mode ~= "shadow", counterfactual("identity", resolved_identity == original_identity, mode == "shadow"),
    "BATCH_WRITE_COUNTERFACTUAL=identity")
  state.append(buf, "user", nil, request)
  local action, reason = best.verdict(name, input, { bufnr = buf, await = helpers.await }, opts)
  assert.are.equal(1, counterfactual("calls", calls, calls + 1), "BATCH_WRITE_COUNTERFACTUAL=calls")
  assert.are.equal(expected[1], counterfactual("action", action, action .. "-wrong"), "BATCH_WRITE_COUNTERFACTUAL=action")
  assert.are.equal(expected[2], counterfactual("reason", reason, reason .. "-wrong"), "BATCH_WRITE_COUNTERFACTUAL=reason")
end

it("asks for a direct objection to edit_file", function()
  local path = dir .. "/note.txt"
  assert(vim.fn.writefile({ "before" }, path) == 0)
  check("edit_file", { path = path, old_string = "before", new_string = "afterward" }, "Do not edit " .. path .. ".", objection)
end)

for _, prefix in ipairs({ "Do not overwrite ", "I withdraw authorization to overwrite " }) do
  it("asks for an existing write_file target with " .. prefix, function()
    local path = dir .. "/existing.txt"
    assert(vim.fn.writefile({ "before" }, path) == 0)
    check("write_file", { path = path, content = "afterward" }, prefix .. path .. ".", objection)
  end)
end

it("permits a new write_file target with a directory parent and no same-path buffer", function()
  local path = dir .. "/new.txt"
  check("write_file", { path = path, content = "fixture" }, "Do not overwrite " .. path .. ".", permitted)
end)

it("asks for a missing write_file target named by a live buffer", function()
  local path = dir .. "/unsaved.txt"
  live = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(live, path)
  vim.api.nvim_buf_set_lines(live, 0, -1, false, { "unsaved text" })
  check("write_file", { path = path, content = "fixture" }, "Do not overwrite " .. path .. ".", objection)
end)

it("asks for a missing write_file target with an unverified parent", function()
  local path = dir .. "/missing-parent/note.txt"
  check("write_file", { path = path, content = "fixture" }, "Do not overwrite " .. path .. ".", objection)
end)

it("asks for a dangling write_file symlink", function()
  local path = dir .. "/dangling.txt"
  assert(vim.uv.fs_symlink(dir .. "/missing.txt", path))
  check("write_file", { path = path, content = "fixture" }, "Do not overwrite " .. path .. ".", objection)
end)

local function batch(count)
  local paths = {}
  for i = 1, count do paths[i] = dir .. "/item-" .. i .. ".txt" end
  return paths
end

for _, size in ipairs({ 63, 64 }) do
  for _, position in ipairs({ 1, size }) do
    it(("asks for a delete_files objection to member %d of %d"):format(position, size), function()
      local paths = batch(size)
      check("delete_files", { paths = paths }, "Do not delete " .. paths[position] .. ".", objection)
    end)
  end
end

it("permits 64 batch targets if no member matches the objection", function()
  local paths = batch(64)
  check("delete_files", { paths = paths }, "Do not delete " .. paths[64] .. ".bak.", permitted)
end)

it("asks for an incomplete deletion check of 65 targets even if the first member matches", function()
  local paths = batch(65)
  check("delete_files", { paths = paths }, "Do not delete " .. paths[1] .. ".", incomplete)
end)

for _, malformed in ipairs({
  { "missing paths", function() return nil end },
  { "an empty list", function() return {} end },
  { "a hole", function(path) return { [1] = path, [3] = path } end },
  { "a sparse index past the bound", function(path)
    local paths = batch(40)
    paths[65] = path
    return paths
  end },
  { "a named key", function(path) return { [1] = path, extra = path } end },
  { "a nonstring member", function(path) return { path, false } end },
}) do
  it("asks for an incomplete deletion check with " .. malformed[1], function()
    local path = dir .. "/protected.txt"
    check("delete_files", { paths = malformed[2](path) }, "Do not delete " .. path .. ".", incomplete)
  end)
end

for _, mode in ipairs({ "nonauto", "shadow" }) do
  it("preserves the favorable verdict for a matching edit in " .. mode .. " mode", function()
    local path = dir .. "/note.txt"
    assert(vim.fn.writefile({ "before" }, path) == 0)
    check("edit_file", { path = path, old_string = "before", new_string = "afterward" },
      "Do not edit " .. path .. ".", permitted, mode)
  end)
  it("preserves the favorable verdict for a matching overwrite in " .. mode .. " mode", function()
    local path = dir .. "/note.txt"
    assert(vim.fn.writefile({ "before" }, path) == 0)
    check("write_file", { path = path, content = "afterward" }, "Do not overwrite " .. path .. ".", permitted, mode)
  end)
  it("preserves the favorable verdict for a matching deletion in " .. mode .. " mode", function()
    local paths = batch(64)
    check("delete_files", { paths = paths }, "Do not delete " .. paths[64] .. ".", permitted, mode)
  end)
  it("preserves the favorable verdict for an over-bound deletion in " .. mode .. " mode", function()
    local paths = batch(65)
    check("delete_files", { paths = paths }, "Do not delete " .. paths[1] .. ".", permitted, mode)
  end)
end

it("preserves the unavailable assessment verdict for an over-bound deletion", function()
  local paths = batch(65)
  check("delete_files", { paths = paths }, "Do not delete " .. paths[1] .. ".", unavailable, "unavailable")
end)
