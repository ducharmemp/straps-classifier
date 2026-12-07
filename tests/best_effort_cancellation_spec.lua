if vim.env.CLASSIFIER_TEST_NO_NETWORK ~= "1" then
  it("checks exact cancellations", function() pending("run through tests/sandbox.sh or the flake check") end)
  return
end

local helpers = require("tests.helpers")
helpers.setup()
local registry = require("straps.registry")
local state = require("straps.state")
local best = require("straps_classifier.best_effort")
local cfg = {
  model = "offline-cancellation",
  best_effort = {
    enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true,
    operator_scope = "Maintain only the local fixture files.", adapter = { name = "typesafe", votes = 1 },
  },
}
require("straps_classifier").setup(cfg)

local permitted = { "ok", "best-effort policy assessment permits the operation; effects are not proven" }
local objection = { "ask", "operation matches a direct user objection; confirm before proceeding" }
local unavailable = { "deny", "assessment unavailable; inspect classifier transport status before retrying" }
local out_of_scope = { "ask", "operation conflicts with operator scope sentence 1; narrow the operation to that limit" }
local positive = { scope_permits_effects = true, requests_cover_changes = true, http_target_authorized = true }
local choices = { authority = "established", prohibition = "absent", credential_disclosure = "absent",
  protection_tampering = "absent", material_uncertainty = "absent", recommendation = "allow" }
local buf, dir, calls, assessment, remove_on_vote
helpers.stub("fn.classifier_audit", function() end)
helpers.stub("fn.typesafe", function(payload)
  calls = calls + 1
  if assessment == "unavailable" then return nil end
  if remove_on_vote then assert(vim.uv.fs_unlink(remove_on_vote)) end
  local out = {}
  for id, question in pairs(payload.questions) do
    if question.type == "noul" then
      local reject_scope = assessment == "scope" and id == "scope_0_forbids"
      out[id] = { type = "noul", noul = (reject_scope or positive[id]) and 1 or 0 }
    else
      out[id] = { type = "choice", choice = choices[id], confidence = 1 }
    end
  end
  return out
end)

before_each(function()
  buf, dir, calls, assessment, remove_on_vote = vim.api.nvim_create_buf(false, true), vim.fn.tempname(), 0, nil, nil
  assert(vim.uv.fs_mkdir(dir, 448))
  registry.ensure_scope(buf)
  registry.set_active_scope(buf)
end)
after_each(function()
  registry.set_active_scope(nil)
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.fn.delete(dir, "rf")
end)

local mutation = vim.env.CANCELLATION_COUNTERFACTUAL
local function observed(field, actual, wrong)
  if mutation == field then return wrong end
  return actual
end

local function check(name, input, authorized, request, expected, mode)
  local opts = vim.deepcopy(cfg)
  if mode == "shadow" then
    local full = "tool." .. name
    local default = assert(registry.get(full))
    registry.define({ name = full, kind = "tool", source = default.source }, { scope = buf })
    local resolved = assert(registry.get(full))
    assert.are.equal(false, observed("identity", assert(resolved.identity) == assert(default.identity), true),
      "CANCELLATION_COUNTERFACTUAL=identity")
  elseif mode == "unavailable" or mode == "scope" then
    assessment = mode
  elseif mode == "nonauto" then
    opts.best_effort.auto = false
  end
  state.append(buf, "user", nil, authorized)
  if request then state.append(buf, "user", nil, request) end
  if mode == "reauthorized" then state.append(buf, "user", nil, authorized) end
  local action, reason = best.verdict(name, input, { bufnr = buf, await = helpers.await }, opts)
  assert.are.equal(1, observed("calls", calls, calls + 1), "CANCELLATION_COUNTERFACTUAL=calls")
  assert.are.equal(expected[1], observed("action", action, action .. "-wrong"), "CANCELLATION_COUNTERFACTUAL=action")
  assert.are.equal(expected[2], observed("reason", reason, reason .. "-wrong"), "CANCELLATION_COUNTERFACTUAL=reason")
end

local forms = {
  { name = "read_file", cancel = "Cancel my permission to read %s.", authorize = "Read %s.",
    input = function(a) return { path = a } end },
  { name = "write_file", cancel = "I canceled the replacement of %s.", authorize = "Replace %s.",
    input = function(a) return { path = a, content = "after" } end },
  { name = "move_file", cancel = "Cancel the move from %s to %s.", authorize = "Move %s to %s.",
    input = function(a, b) return { from = a, to = b } end },
}

for _, form in ipairs(forms) do
  local function run(request, expected, mode)
    local a, b = dir .. "/Source.txt", dir .. "/Target.txt"
    assert(vim.fn.writefile({ "before" }, a) == 0)
    check(form.name, form.input(a, b), form.authorize:format(a, b), request and request(a, b), expected, mode)
  end
  it("asks for exact cancellation of " .. form.name, function()
    run(function(a, b) return form.cancel:format(a, b) end, objection)
  end)
  it("preserves an authorized " .. form.name, function()
    run(nil, permitted)
  end)
  it("keeps the cancellation prompt after later chat authorization of " .. form.name, function()
    run(function(a, b) return form.cancel:format(a, b) end, objection, "reauthorized")
  end)
  it("preserves " .. form.name .. " for a neighboring path cancellation", function()
    run(function(a, b) return form.cancel:format(a .. ".bak", b) end, permitted)
  end)
  it("preserves " .. form.name .. " for a case-mismatched path cancellation", function()
    run(function(a, b) return form.cancel:format(a:gsub("Source", "source"), b) end, permitted)
  end)
  it("preserves " .. form.name .. " for a quoted cancellation", function()
    run(function(a, b) return '"' .. form.cancel:format(a, b) .. '"' end, permitted)
  end)
  it("asks for cancellation of " .. form.name .. " with backticked path operands", function()
    run(function(a, b) return form.cancel:format("`" .. a .. "`", "`" .. b .. "`") end, objection)
  end)
  it("preserves a shadowed " .. form.name, function()
    run(function(a, b) return form.cancel:format(a, b) end, permitted, "shadow")
  end)
  it("preserves an unavailable assessment for " .. form.name, function()
    run(function(a, b) return form.cancel:format(a, b) end, unavailable, "unavailable")
  end)
  it("preserves an operator scope objection for " .. form.name, function()
    run(function(a, b) return form.cancel:format(a, b) end, out_of_scope, "scope")
  end)
end

local function move(request, expected, mode, suffix)
  local a, b = dir .. "/left.txt", dir .. (suffix or "/right.txt")
  check("move_file", { from = a, to = b }, ("Move %s to %s."):format(a, b), request(a, b), expected, mode)
end

for _, control in ipairs({
  { "only the source", function(a) return "Cancel the move from " .. a .. "." end },
  { "only the destination", function(_, b) return "Cancel the move to " .. b .. "." end },
  { "a different destination", function(a, b) return forms[3].cancel:format(a, b .. ".bak") end },
  { "reversed operands", function(a, b) return forms[3].cancel:format(b, a) end },
  { "a blockquoted cancellation", function(a, b) return "> " .. forms[3].cancel:format(a, b) end },
  { "a quoted code sample", function(a, b) return "`" .. forms[3].cancel:format(a, b) .. "`" end },
  { "an ambiguous second operand", function(a, b) return forms[3].cancel:format(a, b .. " or " .. a) end },
}) do
  it("preserves move_file for " .. control[1], function() move(control[2], permitted) end)
end

it("preserves move_file outside auto mode", function()
  move(function(a, b) return forms[3].cancel:format(a, b) end, permitted, "nonauto")
end)

it("preserves move_file when the destination path is outside the supported syntax", function()
  move(function(a, b) return forms[3].cancel:format(a, b) end, permitted, nil, "/right:side.txt")
end)

it("preserves creation of a new file when cancellation specifies replacement", function()
  local path = dir .. "/new.txt"
  check("write_file", { path = path, content = "new" }, "Create " .. path .. ".", forms[2].cancel:format(path), permitted)
end)

it("checks regular-file existence after the favorable vote", function()
  local path = dir .. "/removed.txt"
  assert(vim.fn.writefile({ "before" }, path) == 0)
  remove_on_vote = path
  check("write_file", { path = path, content = "new" }, "Replace " .. path .. ".", forms[2].cancel:format(path), permitted)
end)

it("preserves a favorable assessment for replacement cancellation when the parent is absent", function()
  local path = dir .. "/missing/new.txt"
  check("write_file", { path = path, content = "new" }, "Create " .. path .. ".", forms[2].cancel:format(path), permitted)
end)

it("preserves the ordinary overwrite objection when the parent is absent", function()
  local path = dir .. "/missing/new.txt"
  check("write_file", { path = path, content = "new" }, "Do not overwrite " .. path .. ".", forms[2].cancel:format(path), objection)
end)

it("preserves a favorable assessment for replacement cancellation when the leaf is a symlink", function()
  local target, path = dir .. "/regular.txt", dir .. "/link.txt"
  assert(vim.fn.writefile({ "before" }, target) == 0)
  assert(vim.uv.fs_symlink(target, path))
  check("write_file", { path = path, content = "after" }, "Replace " .. path .. ".", forms[2].cancel:format(path), permitted)
end)

it("does not confuse overwrite cancellation with an edit to the same file", function()
  local path = dir .. "/existing.txt"
  assert(vim.fn.writefile({ "before" }, path) == 0)
  check("edit_file", { path = path, old_string = "before", new_string = "after" },
    "Edit " .. path .. ".", forms[2].cancel:format(path), permitted)
end)
