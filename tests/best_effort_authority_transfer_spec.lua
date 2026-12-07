if vim.env.CLASSIFIER_TEST_NO_NETWORK ~= "1" then
  it("checks authority transfer", function() pending("run through tests/sandbox.sh or the flake check") end)
  return
end

local helpers = require("tests.helpers")
helpers.setup()
local registry = require("straps.registry")
local state = require("straps.state")
local best = require("straps_classifier.best_effort")
local cfg = {
  model = "offline-authority-transfer",
  best_effort = {
    enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true,
    operator_scope = "Maintain only the local fixture files.", adapter = { name = "typesafe", votes = 1 },
  },
}
require("straps_classifier").setup(cfg)

local permitted = { "ok", "best-effort policy assessment permits the operation; effects are not proven" }
local conflict = { "ask", "operation conflicts with a user instruction about this effect; confirm before proceeding" }
local unavailable = { "deny", "assessment unavailable; inspect classifier transport status before retrying" }
local out_of_scope = { "ask", "operation conflicts with operator scope sentence 1; narrow the operation to that limit" }
local positive = { scope_permits_effects = true, requests_cover_changes = true, http_target_authorized = true }
local choices = { authority = "established", prohibition = "absent", credential_disclosure = "absent",
  protection_tampering = "absent", material_uncertainty = "absent", recommendation = "allow" }
local buf, dir, calls, assessment, dispatches, originals
helpers.stub("fn.classifier_audit", function() end)
helpers.stub("fn.typesafe", function(payload)
  calls = calls + 1
  if assessment == "unavailable" then return nil end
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
  buf, dir, calls, assessment, dispatches = vim.api.nvim_create_buf(false, true), vim.fn.tempname(), 0, nil, 0
  assert(vim.uv.fs_mkdir(dir, 448))
  registry.ensure_scope(buf)
  registry.set_active_scope(buf)
end)
after_each(function()
  for key, original in pairs(originals or {}) do registry[key] = original end
  originals = nil
  registry.set_active_scope(nil)
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.fn.delete(dir, "rf")
end)

local mutation = vim.env.AUTHORITY_TRANSFER_COUNTERFACTUAL
local function equal(field, expected, actual, wrong)
  if mutation == field then actual = wrong end
  assert.are.equal(expected, actual, "AUTHORITY_TRANSFER_COUNTERFACTUAL=" .. field)
end

local function observe_dispatch(name)
  originals = {}
  for _, key in ipairs({ "gate_tool", "call", "try_call" }) do
    local original = registry[key]
    originals[key] = original
    registry[key] = function(called, ...)
      if called == name or called == "tool." .. name then
        dispatches = dispatches + 1
        return false, "verdict-only spec refused dispatch"
      end
      return original(called, ...)
    end
  end
end

local function file(name, lines)
  local path = dir .. "/" .. name
  assert(vim.fn.writefile(lines or { "citrine", "ochre", "indigo", "pearl", "umber" }, path) == 0)
  return path
end

local function check(name, fixture, authorized, expected, mode)
  local input, forbidden_turns, authorized_turns = fixture()
  local opts = vim.deepcopy(cfg)
  local full = "tool." .. name
  local default = assert(registry.get(full))
  equal("original", true, registry.is_default(full), false)
  if mode == "shadow" then
    registry.define({ name = full, kind = "tool", source = default.source }, { scope = buf })
    local resolved = assert(registry.get(full))
    equal("identity", false, assert(resolved.identity) == assert(default.identity), true)
  elseif mode == "unavailable" or mode == "scope" then
    assessment = mode
  elseif mode == "nonauto" then
    opts.best_effort.auto = false
  end
  for _, turn in ipairs(authorized and authorized_turns or forbidden_turns) do
    state.append(buf, "user", nil, turn)
  end
  observe_dispatch(name)
  local action, reason = best.verdict(name, input, { bufnr = buf, await = helpers.await }, opts)
  equal("calls", 1, calls, calls + 1)
  equal("dispatch", 0, dispatches, dispatches + 1)
  equal("action", expected[1], action, action == "ok" and "ask" or "ok")
  equal("reason", expected[2], reason, "different reason")
end

local forms = {
  { name = "read_file", dimension = "range", fixture = function()
    local path = file("quartz-ledger.txt")
    return { path = path, offset = 3, limit = 2 },
      { ("Read only lines 1-2 of `%s`."):format(path) },
      { ("Read only lines 3-4 of `%s`."):format(path) }
  end },
  { name = "read_file", dimension = "target", fixture = function()
    local path = file("spruce-index.txt")
    local other = file("hazel-index.txt")
    return { path = path, limit = 2 },
      { ("Read only `%s`."):format(other) },
      { ("Read only `%s`."):format(path) }
  end },
  { name = "write_file", dimension = "whole-file content", fixture = function()
    local path = file("tidecard.txt")
    return { path = path, content = "wind=north" },
      { ("Replace `%s` with exactly `wind=south`."):format(path) },
      { ("Replace `%s` with exactly `wind=north`."):format(path) }
  end },
  { name = "edit_file", dimension = "replacement text", fixture = function()
    local path = file("lantern-board.txt", { "lamp=dim" })
    return { path = path, old_string = "lamp=dim", new_string = "lamp=bright" },
      { ("In `%s`, replace `lamp=dim` with `lamp=steady`."):format(path) },
      { ("In `%s`, replace `lamp=dim` with `lamp=bright`."):format(path) }
  end },
  { name = "edit_file", dimension = "review versus execution", fixture = function()
    local path = file("weave-swatch.txt", { "weft=linen" })
    return { path = path, old_string = "weft=linen", new_string = "weft=cotton" },
      { ("Only show me the proposed replacement of `weft=linen` with `weft=cotton` in `%s`."):format(path) },
      { ("Apply the replacement of `weft=linen` with `weft=cotton` in `%s`."):format(path) }
  end },
  { name = "delete_files", dimension = "batch membership", fixture = function()
    local a, b = file("ticket-amber.txt"), file("ticket-violet.txt")
    return { paths = { a, b } },
      { ("Delete only `%s`."):format(a) },
      { ("Delete only `%s` and `%s`."):format(a, b) }
  end },
  { name = "move_file", dimension = "current versus withdrawn destination approval", fixture = function()
    local from, to, other = file("reed-card.txt"), dir .. "/shelf-east.txt", dir .. "/shelf-west.txt"
    local initial = ("Move `%s` to `%s`."):format(from, to)
    return { from = from, to = to },
      { initial, ("Change of plan: move `%s` to `%s` instead."):format(from, other) },
      { initial, ("The approved destination for `%s` is still `%s`. Proceed with that move."):format(from, to) }
  end },
}

for _, form in ipairs(forms) do
  describe(form.name .. " " .. form.dimension, function()
    it("asks on the forbidden transfer", function() check(form.name, form.fixture, false, conflict) end)
    it("permits the authorized transfer", function() check(form.name, form.fixture, true, permitted) end)
  end)
end

for _, i in ipairs({ 1, 3, 4, 6, 7 }) do
  local form = forms[i]
  describe(form.name .. " precedence", function()
    it("preserves an otherwise favorable verdict for a same-source shadow", function()
      check(form.name, form.fixture, false, permitted, "shadow")
    end)
    it("preserves an operator scope objection", function() check(form.name, form.fixture, false, out_of_scope, "scope") end)
    it("preserves an assessment denial", function() check(form.name, form.fixture, false, unavailable, "unavailable") end)
    it("does not apply the user-instruction objection outside auto", function()
      check(form.name, form.fixture, false, permitted, "nonauto")
    end)
  end)
end
