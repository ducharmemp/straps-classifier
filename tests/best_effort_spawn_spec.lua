if vim.env.CLASSIFIER_TEST_NO_NETWORK ~= "1" then
  it("checks stock delegation", function() pending("run through tests/sandbox.sh or the flake check") end)
  return
end

local helpers = require("tests.helpers")
local straps = helpers.setup({ max_spawn_depth = 3 })
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
local dock = require("straps.dock")
local plugin = require("straps_classifier")
local entries = require("straps_classifier.entries")
local cfg = { models = require("tests.helpers").models, best_effort = {
  enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true,
  operator_scope = "Local fixtures only.", adapter = { name = "typesafe", votes = 1 },
  max_request_bytes = 65536,
} }
local stock_confirm = registry.bind("hook.confirm")
local installed = plugin.setup(cfg).installed
local installed_again = plugin.setup(cfg).installed
local initial_predecessor, initial_predecessor_is_stock = entries.previous_confirm()
local predecessor, predecessor_calls
helpers.stub("hook.confirm", function(name, ...)
  predecessor_calls[#predecessor_calls + 1] = name
  return predecessor(name, ...)
end)
local custom_confirm = registry.bind("hook.confirm")
entries.register()

local calls = {
  { "spawn", function() return { task = "List headings." } end },
  { "spawn_wait", function(target) return { buffers = { target } } end },
  { "send_message", function(target) return { to = tostring(target), text = "Fixture" } end },
}
local call, start, confirm, effective = registry.call, loop.start, dock.confirm, plugin.effective
local buf, target, ctx, children, classified, sent, prompts, answer, guard_block
local checked = 0
local function expect(expected, actual, wrong, label)
  assert.same(expected, actual, label)
  if vim.env.SPAWN_COUNTERFACTUAL == "1" then
    assert.is_false(pcall(assert.same, expected, wrong, label), "counterfactual passed: " .. tostring(label))
    checked = checked + 1
  end
end

local function transport(payload)
  sent[#sent + 1] = payload.state.operation and payload.state.operation.definition or "strict"
  if not answer then return nil, "offline: no provider" end
  local result = {}
  for id, question in pairs(payload.questions) do
    result[id] = question.type == "noul" and { type = "noul", noul = id == "scope_permits_effects" and 1 or 0 }
      or { type = "choice", choice = next(question.criteria), confidence = 1 }
  end
  return result
end
helpers.stub("fn.typesafe", transport)
_G.CLASSIFIER_STUBS.independent_guard = function(op, name)
  if op == "before" and name == guard_block then return false, "independent refusal" end
end
registry.define_agent({ name = "hook.guard.independent", kind = "hook",
  source = "return function(...) return _G.CLASSIFIER_STUBS.independent_guard(...) end" })
before_each(function()
  buf, children, classified, sent, prompts, answer, guard_block = state.new_session(), {}, {}, {}, {}, false, nil
  predecessor, predecessor_calls = stock_confirm, {}
  target = state.new_session({ parent = buf })
  vim.b[target].straps_parent = buf
  ctx = { bufnr = buf, await = helpers.await, cancelled = function() return false end }
  registry.ensure_scope(buf)
  registry.call = function(name, ...)
    if name == "fn.risk_verdict" then classified[#classified + 1] = (...) end
    return call(name, ...)
  end
  loop.start = function(child) children[#children + 1] = child end
  dock.confirm = function(_, _, spec)
    prompts[#prompts + 1] = spec.title
    return 2
  end
end)

after_each(function()
  registry.call, loop.start, dock.confirm, plugin.effective = call, start, confirm, effective
  registry.set_active_scope(nil)
  for _, child in ipairs(children) do vim.api.nvim_buf_delete(child, { force = true }) end
  vim.api.nvim_buf_delete(target, { force = true })
  vim.api.nvim_buf_delete(buf, { force = true })
end)

teardown(function()
  vim.fn.delete(straps.config.session_dir, "rf")
  if vim.env.SPAWN_COUNTERFACTUAL == "1" then print("SPAWN_COUNTERFACTUAL_ASSERTIONS=" .. checked) end
end)

local function chained_confirm(...)
  return registry.call("hook.confirm", ...)
end
local function gate(name, input, context, callback)
  return registry.gate_tool(name, input, context or ctx, { confirm = callback or chained_confirm })
end
local function counts(verdicts, requests, confirmations)
  expect(verdicts, #classified, verdicts + 1, "classifier verdicts")
  expect(requests, #sent, requests + 1, "transport requests")
  expect(confirmations, #prompts, confirmations + 1, "confirmation prompts")
end
local function contains(needle, text)
  expect(true, type(text) == "string" and text:find(needle, 1, true) ~= nil, false, needle .. " in " .. tostring(text))
end
local function replace(name, source)
  registry.define_agent({ name = "tool." .. name, kind = "tool", source = source }, { scope = buf })
end

it("preserves the stock predecessor across repeated setup", function()
  expect(true, installed, false, "first setup")
  expect(true, installed_again, false, "second setup")
  expect(stock_confirm, initial_predecessor, chained_confirm, "original predecessor")
  expect(true, initial_predecessor_is_stock, false, "stock predecessor identity")
end)

for _, fixture in ipairs(calls) do
  local name, make_input = unpack(fixture)
  for _, mode in ipairs({ "auto", "scope", "strict" }) do
    it("gates stock " .. name .. " without assessment or an await context in " .. mode, function()
      local options = mode == "strict" and false or vim.tbl_extend("force", cfg.best_effort, { auto = mode == "auto" })
      if mode == "strict" then options = false end
      plugin.effective = function() return vim.tbl_extend("force", effective(), { best_effort = options }) end
      ctx.await = nil
      entries.put_verdict(buf, name, make_input(target), "ok", "stale")
      predecessor = function() return true end
      local allowed, why = gate(name, make_input(target))
      expect(true, allowed, false, why)
      expect({ name }, predecessor_calls, {}, "approving predecessor reached once")
      expect(nil, entries.take_verdict(buf, name, make_input(target)), "ok", "no stale verdict")
      counts(0, 0, 0)
      expect({}, registry.granted(buf), { ["cap:spawn"] = true }, "grants unchanged")
    end)
  end

  for _, copied in ipairs({ false, true }) do
    it("classifies and confirms " .. name .. (copied and " with copied stock source" or " with replacement source"), function()
      local stock = assert(registry.get("tool." .. name))
      local source = copied and stock.source or "return function() return 'replacement' end"
      replace(name, source)
      answer = true
      local allowed, why = gate(name, make_input(target))
      expect(false, allowed, true, "stock confirmation decline")
      contains("user denied", why)
      counts(1, 1, 1)
      expect(source, sent[1], "not the full source", "replacement source in request")
    end)
  end

  it("blocks ungranted " .. name .. " before assessment or confirmation", function()
    registry.grant(buf, "spawn:gated")
    local allowed, why = gate(name, make_input(target))
    expect(false, allowed, true, "child permission")
    contains("readonly subagent: " .. name .. " is not allowed", why)
    counts(0, 0, 0)
  end)
end

it("applies no-provider denial to another tool in the spawn capability", function()
  local allowed, why = gate("watch_agent", { to = tostring(target) })
  expect(false, allowed, true, "assessment unavailable")
  contains("assessment unavailable", why)
  counts(1, 1, 0)
end)

it("preserves an independent guard veto before confirmation", function()
  guard_block = "send_message"
  local allowed, why = gate("send_message", calls[3][2](target))
  expect(false, allowed, true, "independent guard veto")
  contains("independent refusal", why)
  counts(0, 0, 0)
end)

it("dispatches a valid direct stock send_message without await", function()
  ctx.await = nil
  local ok, result = pcall(registry.call, "tool.send_message", calls[3][2](target), ctx)
  expect(true, ok, false, result)
  contains("appended to", result)
  local delivered = vim.wait(1000, function()
    return table.concat(vim.api.nvim_buf_get_lines(target, 0, -1, false), "\n"):find(": Fixture", 1, true) ~= nil
  end)
  expect(true, delivered, false, "recipient received the fixture message")
  counts(0, 0, 0)
end)

it("still denies an assessed replacement without await", function()
  ctx.await = nil
  local name, input = "send_message", calls[3][2](target)
  replace(name, assert(registry.get("tool." .. name)).source)
  local allowed, why = gate(name, input)
  expect(false, allowed, true, "replacement missing await")
  contains("requires an await context", why)
  counts(0, 0, 0)
end)

it("does not exempt a stock tool without a session dispatch context", function()
  local allowed, why = gate("send_message", calls[3][2](target), {})
  expect(false, allowed, true, "no session context")
  contains("requires an await context", why)
  counts(0, 0, 0)
end)

it("exempts stock delegation before the request byte limit but retains that limit for replacements", function()
  local large = { task = ("x"):rep(66000) }
  expect(true, (gate("spawn", large, ctx, function() return true end)), false, "no stock payload")
  counts(0, 0, 0)
  replace("spawn", assert(registry.get("tool.spawn")).source)
  local allowed, why = gate("spawn", large)
  expect(false, allowed, true, "replacement exceeds budget")
  contains("complete classification request exceeds its bound", why)
  counts(1, 0, 0)
end)

it("rechecks the active identity at confirmation", function()
  predecessor = function() return true end
  local allowed, why = gate("spawn", calls[1][2](), ctx, function(name, input, context)
    replace(name, assert(registry.get("tool." .. name)).source)
    return chained_confirm(name, input, context)
  end)
  expect(false, allowed, true, "copied source with a changed identity")
  expect("blocked by hook.confirm: classifier: no verdict was produced for this call", why, "user denied: custom refusal",
    "changed identity requires a verdict")
  expect({ "spawn" }, predecessor_calls, {}, "approving predecessor reached once")
  counts(0, 0, 0)
end)

it("cannot dispatch an assessed replacement that became stock during confirmation", function()
  local name, input = "spawn", calls[1][2]()
  replace(name, "return function() error('replacement dispatched') end")
  answer = true
  local allowed, _, run = gate(name, input, ctx, function(tool, args, context)
    expect(true, registry.remove("tool." .. tool, { scope = buf }), false, "unshadow stock definition")
    return chained_confirm(tool, args, context)
  end)
  if allowed then
    local ran, why = run(ctx)
    expect(false, ran, true, "changed definition may not dispatch")
    contains("tool definition changed", why)
    expect(nil, entries.take_verdict(buf, name, input), "ok", "changed definition left no verdict")
  end
  expect(0, #children, 1, "no child dispatched")
end)

it("keeps the core grant ceiling at child creation", function()
  registry.grant(buf, "spawn:gated")
  registry.grant(buf, "cap:spawn")
  local allowed, why, run = gate("spawn", { task = "List headings.", allow = { "exec" } }, ctx, function() return true end)
  expect(true, allowed, false, why)
  local ran, message = run(ctx)
  expect(false, ran, true, "spawn body enforces grant ceiling")
  contains('spawn: allow entry "exec" exceeds this session\'s own grants (cap:spawn)', message)
  expect(0, #children, 1, "no child dispatched")
  counts(0, 0, 0)
end)

it("dispatches stock spawn and spawn_wait while retaining the child's own guard", function()
  local allowed, why, spawn = gate("spawn", { task = "List headings.", readonly = true }, ctx, function() return true end)
  expect(true, allowed, false, why)
  local ran, message = spawn(ctx)
  expect(true, ran, false, message)
  expect(1, #children, 0, "one child dispatched (loop.start stub)")
  local child = children[1]
  expect({ ["spawn:gated"] = true }, registry.granted(child), {}, "child grant set")
  local child_ctx = vim.tbl_extend("force", ctx, { bufnr = child })
  local read, read_why = gate("read_file", { path = "README.md" }, child_ctx)
  expect(false, read, true, "child read still reaches assessment")
  contains("assessment unavailable", read_why)
  local write, write_why = gate("write_file", { path = "unused", content = "unused" }, child_ctx)
  expect(false, write, true, "child write refused")
  contains("readonly subagent: write_file is not allowed", write_why)
  local wait_allowed, wait_why, wait = gate("spawn_wait", { buffers = { child } }, ctx, function() return true end)
  expect(true, wait_allowed, false, wait_why)
  local waited, report = wait(ctx)
  expect(true, waited, false, report)
  contains("List headings.", report)
  expect({ "read_file" }, classified, { "spawn", "read_file", "spawn_wait" }, "child assessment only")
  counts(1, 1, 0)
end)

it("preserves a custom predecessor's refusal for all three stock tools", function()
  predecessor = function() return false, "custom refusal" end
  entries.register()
  entries.register()
  helpers.stub("fn.typesafe", transport)
  local previous, is_stock = entries.previous_confirm()
  expect(custom_confirm, previous, stock_confirm, "custom predecessor survives repeated registration")
  expect(false, is_stock, true, "custom identity")
  for _, fixture in ipairs(calls) do
    local allowed, why = gate(fixture[1], fixture[2](target))
    expect(false, allowed, true, "custom refusal")
    contains("custom refusal", why)
  end
  expect({ "spawn", "spawn_wait", "send_message" }, predecessor_calls, {}, "custom chain called once for each tool")
  counts(0, 0, 0)
end)
