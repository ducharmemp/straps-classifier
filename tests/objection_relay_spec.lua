local helpers = require("tests.helpers")
local straps = helpers.setup()
local registry = require("straps.registry")
local state = require("straps.state")
local relay = require("straps.relay")
local dock = require("straps.dock")
local review = require("straps.permission_review")
local entries = require("straps_classifier.entries")
local presence = require("straps_classifier.presence")
local best = require("straps_classifier.best_effort")
local original_verdict, original_confirm, original_dialog = best.verdict, dock.confirm, vim.fn.confirm
local TITLE = "classifier objected, run anyway: probe"
local buf, phone, dialogs, bodies

local function define(name, source, capability)
  registry.define({ name = name, kind = name:match("^([^.]+)"), source = source, capability = capability })
end
define("hook.confirm", "return function() return true end")
require("straps_classifier").setup({ models = helpers.models, best_effort = { enabled = true, acknowledge_risk = true,
  disclosure_approved = true, auto = true, objections = "prompt", adapter = { name = "typesafe", votes = 1 } } })

local function context()
  local ctx, handlers, stopped = { bufnr = buf }, {}, false
  function ctx.cancelled() return stopped end
  function ctx.on_cancel(handler) handlers[#handlers + 1] = handler end
  function ctx.await(start)
    local done, result = false, nil
    start(function(...) if not done then done, result = true, vim.F.pack_len(...) end end)
    assert(vim.wait(2000, function() return done end, 1), "await timed out")
    return vim.F.unpack_len(result)
  end
  return ctx, function()
    stopped = true
    for _, handler in ipairs(handlers) do handler() end
  end
end
local function invoke(input, ctx)
  local out
  ctx = ctx or context()
  assert(coroutine.resume(coroutine.create(function()
    local allowed, reason, run = registry.gate_tool("probe", input, ctx,
      { confirm = function(...) return registry.call("hook.confirm", ...) end })
    if allowed then run(ctx) end
    out = { allowed = allowed, reason = tostring(reason) }
  end)))
  return assert(out, "the call did not finish")
end
local function pair(on_prompt)
  phone = { requests = {}, closed = {}, active = true }
  relay.set({ active = function() return phone.active end, prompt = function(target, request, answer)
    phone.requests[#phone.requests + 1] = { buf = target, request = request }
    vim.schedule(function() on_prompt(answer) end)
    return function(result) phone.closed[#phone.closed + 1] = result end
  end })
end
local function answer_with(index) return function(answer) phone.accepted = answer(index) end end

describe("an objection with a paired phone", function()
  before_each(function()
    buf = state.new_session()
    registry.ensure_scope(buf)
    dialogs, bodies = {}, 0
    _G.objection_relay = { run = function() bodies = bodies + 1 end }
    define("tool.probe", "return function() _G.objection_relay.run(); return 'ran' end", "exec")
    best.verdict = function() return "ask", "fixed objection" end
    vim.fn.confirm = function(message) dialogs[#dialogs + 1] = message; return 2 end
  end)
  after_each(function()
    relay.set(nil)
    best.verdict, dock.confirm, vim.fn.confirm = original_verdict, original_confirm, original_dialog
    straps.config.permission_review = "deferred"
    registry.set_active_scope(nil)
    vim.api.nvim_buf_delete(buf, { force = true })
    _G.objection_relay = nil
  end)

  it("gives the dock a spec that the phone can show and answer", function()
    local spec
    dock.confirm = function(_, _, given) spec = given; return 2 end
    invoke({ command = "git push" })
    assert.same({ relay = true, arguments = { command = "git push" }, name = "probe", title = TITLE,
      preview = "classifier objection: fixed objection.\nYes continues to the normal permission check. No blocks the call.\n\n" .. vim.inspect({ command = "git push" }),
      choices = { { label = "yes", key = "y", index = 1 }, { label = "no", key = "n", index = 2 } } }, spec)
  end)
  it("says that a check did not finish, on the phone and in the modal prompt", function()
    best.verdict = function() return "ask", "second judge unavailable", nil, nil, true end
    local title = "classifier check not finished, run anyway: probe"
    local preview = "classifier check not finished: second judge unavailable.\nYes continues to the normal permission check. No blocks the call.\n\n" .. vim.inspect({ command = "git push" })
    local spec
    local confirm = dock.confirm
    dock.confirm = function(_, _, given) spec = given; return 2 end
    invoke({ command = "git push" })
    assert.same({ title, preview }, { spec.title, spec.preview })
    dock.confirm = confirm
    straps.config.permission_review = "modal"
    invoke({ command = "git push" })
    assert.same({ "straps: the classifier could not finish checking probe. Run it anyway?\n" .. preview }, dialogs)
  end)
  it("sends the title, the reason and the whole input to the phone", function()
    pair(answer_with(2))
    invoke({ command = "git push" })
    assert.equals(1, #phone.requests)
    assert.equals(buf, phone.requests[1].buf)
    assert.same({ kind = "permission", choices = { "yes", "no" }, free = false, text = TITLE
      .. "\nclassifier objection: fixed objection.\nYes continues to the normal permission check. No blocks the call.\n\n" .. vim.inspect({ command = "git push" })
      .. '\nFull arguments:\n{"command":"git push"}' }, phone.requests[1].request)
  end)
  it("sends an input above 8000 bytes whole", function()
    pair(answer_with(2))
    local command = "echo " .. ("a"):rep(9000) .. "MIDDLE" .. ("b"):rep(9000)
    invoke({ command = command })
    local text = phone.requests[1].request.text
    local preview, arguments = text:match("^(.-)\nFull arguments:\n(.*)$")
    assert.truthy(preview:find("bytes not shown", 1, true))
    assert.is_nil(preview:find("MIDDLE", 1, true))
    assert.same({ command = command }, vim.json.decode(arguments))
  end)
  it("runs the call after a yes on the phone", function()
    pair(answer_with(1))
    assert.is_true(invoke({ a = 1 }).allowed)
    assert.is_true(phone.accepted)
    assert.equals(1, bodies)
    assert.same({ "yes" }, phone.closed)
    assert.equals(0, #review.entries())
    assert.equals(0, #dialogs)
  end)
  it("blocks the call after a no on the phone", function()
    pair(answer_with(2))
    local result = invoke({ a = 1 })
    assert.is_false(result.allowed)
    assert.truthy(result.reason:find("fixed objection; the user declined the call", 1, true))
    assert.equals(0, bodies)
    assert.same({ "no" }, phone.closed)
  end)
  it("closes the request on the phone when Neovim answers, and takes no second answer", function()
    pair(function(answer)
      local request = review.requests(buf)[1]
      phone.answered = review.answer(request.id, "yes", request.text)
      phone.late = answer(2)
    end)
    assert.is_true(invoke({ a = 1 }).allowed)
    assert.is_true(phone.answered)
    assert.is_false(phone.late)
    assert.equals(1, bodies)
    assert.same({ "yes" }, phone.closed)
  end)
  it("closes the request when the run is cancelled", function()
    local ctx, cancel = context()
    pair(function(answer) cancel(); phone.late = answer(1) end)
    assert.is_false(invoke({ a = 1 }, ctx).allowed)
    assert.is_false(phone.late)
    assert.equals(0, bodies)
    assert.same({ "cancelled" }, phone.closed)
    assert.equals(0, #review.entries())
  end)
  it("closes the request when the user goes away, and sends none while the user is away", function()
    pair(function() presence.set(buf, true) end)
    local decide, decided = registry.try_call, {}
    finally(function() registry.try_call = decide end)
    registry.try_call = function(name, ...)
      if name == "fn.classifier_audit_decide" then decided[#decided + 1] = { select(3, ...), (select(4, ...)) } end
      return decide(name, ...)
    end
    assert.truthy(invoke({ a = 1 }).reason:find("the user is away", 1, true))
    assert.same({ "returned to agent", true }, decided[#decided])
    assert.same({ "cancelled" }, phone.closed)
    assert.is_false(invoke({ a = 2 }).allowed)
    assert.equals(1, #phone.requests)
    assert.equals(0, bodies)
    assert.equals(2, #entries.recent_objections(buf))
  end)
  it("records no objection when the user goes away during the prompt of an unfinished check", function()
    best.verdict = function() return "ask", "second judge unavailable", nil, nil, true end
    pair(function() presence.set(buf, true) end)
    assert.truthy(invoke({ a = 1 }).reason:find("the user is away", 1, true))
    assert.equals(1, #phone.requests)
    assert.equals(0, bodies)
    assert.equals(0, #entries.recent_objections(buf))
  end)
  it("waits as a request under permission_review = \"modal\"", function()
    straps.config.permission_review = "modal"
    local waiting
    pair(function(answer)
      waiting = review.requests(buf)
      answer(1)
    end)
    assert.is_true(invoke({ a = 1 }).allowed)
    assert.equals(0, #dialogs)
    assert.equals(1, #waiting)
    assert.equals(TITLE, waiting[1].title)
    assert.is_true(waiting[1].answerable)
  end)
  it("closes a request that waits under permission_review = \"modal\" when the run is cancelled", function()
    straps.config.permission_review = "modal"
    local ctx, cancel = context()
    pair(function(answer) phone.waiting = #review.entries(); cancel(); phone.late = answer(1) end)
    assert.is_false(invoke({ a = 1 }, ctx).allowed)
    assert.equals(1, phone.waiting)
    assert.is_false(phone.late)
    assert.equals(0, bodies)
    assert.same({ "cancelled" }, phone.closed)
    assert.equals(0, #review.entries())
    assert.equals(0, #dialogs)
  end)
  for _, relay_state in ipairs({ "no", "an inactive" }) do
    it("opens the modal prompt with " .. relay_state .. " relay", function()
      straps.config.permission_review = "modal"
      pair(function() end)
      phone.active = false
      if relay_state == "no" then relay.set(nil) end
      assert.is_false(invoke({ command = "git push" }).allowed)
      assert.same({ "straps: the classifier objected to probe. Run it anyway?\nclassifier objection: fixed objection.\nYes continues to the normal permission check. No blocks the call.\n\n"
        .. vim.inspect({ command = "git push" }) }, dialogs)
      assert.equals(0, #phone.requests)
    end)
  end
  it("waits for Neovim alone without a relay", function()
    local shown
    vim.defer_fn(function()
      local request = review.requests(buf)[1]
      shown = request.text
      review.answer(request.id, "yes", request.text)
    end, 20)
    assert.is_true(invoke({ command = "git push" }).allowed)
    assert.equals(TITLE .. "\nclassifier objection: fixed objection.\nYes continues to the normal permission check. No blocks the call.\n\n" .. vim.inspect({ command = "git push" }), shown)
    assert.equals(0, #dialogs)
  end)
end)
