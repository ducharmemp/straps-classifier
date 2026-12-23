local helpers = require("tests.helpers")
helpers.setup()
local registry = require("straps.registry")
local state = require("straps.state")
local entries = require("straps_classifier.entries")
local presence = require("straps_classifier.presence")
local best = require("straps_classifier.best_effort")
local plugin = require("straps_classifier")
local original_verdict, original_override = best.verdict, entries.ask_override
local buf, buffers, verdicts, asked, consent, confirm_source

local function define(name, source, capability)
  registry.define({ name = name, kind = name:match("^([^.]+)"), source = source, capability = capability })
end
local stock_confirm = registry.bind("hook.confirm")
define("hook.confirm", "return function(_, _, ctx) return _G.unattended.confirm(ctx) end")
plugin.setup({ models = require("tests.helpers").models, best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true,
  objections = "agent", adapter = { name = "typesafe", votes = 1 } } })
confirm_source = registry.get("hook.confirm").source

local function context(bufnr)
  return { bufnr = bufnr, cancelled = function() return false end, on_cancel = function() end, await = function(start)
    local done, result = false, nil
    start(function(value) if not done then done, result = true, value end end)
    assert(vim.wait(2000, function() return done end, 1), "await timed out")
    return result
  end }
end
local function invoke(input, bufnr, name)
  local ctx = context(bufnr or buf)
  local allowed, reason, run = registry.gate_tool(name or "probe", input or {}, ctx,
    { confirm = function(...) return registry.call("hook.confirm", ...) end })
  if not allowed then return false, tostring(reason) end
  run(ctx)
  return true
end

describe("calls the classifier objects to", function()
  before_each(function()
    _G.unattended = { bodies = 0, confirm = function() return true end }
    buf = state.new_session()
    buffers = { buf }
    registry.ensure_scope(buf)
    define("hook.confirm", confirm_source)
    define("tool.probe", "return function() _G.unattended.bodies = _G.unattended.bodies + 1; return 'ran' end", "exec")
    verdicts, asked, consent = 0, 0, nil
    best.verdict = function() verdicts = verdicts + 1; return "ask", "fixed objection", nil, consent end
    entries.ask_override = function() asked = asked + 1; return true end
  end)
  after_each(function()
    best.verdict, entries.ask_override = original_verdict, original_override
    registry.set_active_scope(nil)
    for _, b in ipairs(buffers) do if vim.api.nvim_buf_is_valid(b) then vim.api.nvim_buf_delete(b, { force = true }) end end
    _G.unattended = nil
  end)

  it("go back to the agent with a reason and no prompt, and an identical call is not assessed again", function()
    local ok, reason = invoke({ a = 1 })
    assert.is_false(ok)
    assert.truthy(reason:find("fixed objection", 1, true))
    assert.truthy(reason:find("Continue the rest of the task", 1, true))
    assert.is_false((invoke({ a = 1 })))
    assert.equals(1, verdicts)
    assert.is_false((invoke({ a = 2 })))
    assert.equals(2, verdicts)
    assert.equals(0, asked)
    assert.equals(0, _G.unattended.bodies)
  end)
  it("stop an away session after too many in a row, until the user sends a message", function()
    local loop = require("straps.loop")
    local running, stop, stopped = loop.running, loop.stop, {}
    loop.running = function() return true end
    loop.stop = function(b) stopped[#stopped + 1] = b end
    for i = 1, entries.BRAKE_IN_A_ROW + 2 do invoke({ supervised = i }) end
    assert.is_false(entries.braked(buf))
    presence.set(buf, true)
    for i = 1, entries.BRAKE_IN_A_ROW do
      assert.is_false(entries.braked(buf))
      invoke({ n = i })
    end
    vim.wait(50)
    assert.same({ buf }, stopped)
    best.verdict = function() return "ok", "fine" end
    local ok, reason = invoke({ fine = 1 })
    assert.is_false(ok)
    assert.truthy(reason:find(entries.BRAKED, 1, true))
    state.append(buf, "user", nil, "[straps: orphaned tool result x]")
    assert.is_false((invoke({ fine = 1 })))
    presence.set(buf, false)
    assert.is_false(entries.braked(buf))
    presence.set(buf, true)
    assert.is_true(entries.braked(buf))
    state.append(buf, "user", nil, "Carry on.")
    assert.is_true((invoke({ fine = 1 })))
    loop.running, loop.stop = running, stop
    presence.set(buf, false)
  end)
  it("do not stop an away session when allowed calls come between them, until the total is reached", function()
    local loop = require("straps.loop")
    local running = loop.running
    loop.running = function() return false end
    presence.set(buf, true)
    for i = 1, entries.BRAKE_TOTAL do
      assert.is_false(entries.braked(buf))
      best.verdict = function() return "ask", "fixed objection" end
      invoke({ n = i })
      best.verdict = function() return "ok", "fine" end
      if i < entries.BRAKE_TOTAL then assert.is_true((invoke({ fine = i }))) end
    end
    assert.is_true(entries.braked(buf))
    loop.running = running
    presence.set(buf, false)
  end)
  it("are shown to the model with later calls until the user sends a message", function()
    invoke({ path = "a.txt" })
    local function payload()
      return (best.payload("probe", { path = "b" }, plugin.effective(), registry.get("tool.probe"), vim.fn.getcwd(), { "Go on." }, nil, buf))
    end
    local shown = payload()
    assert.equals(1, #shown.state.blocked_calls)
    assert.truthy(shown.state.blocked_calls[1].input:find("a.txt", 1, true))
    assert.equals("fixed objection", shown.state.blocked_calls[1].reason)
    assert.is_not_nil(shown.questions.reaches_blocked_effect)
    state.append(buf, "user", nil, "Please continue.")
    assert.is_nil(payload().state.blocked_calls)
    assert.is_nil(payload().questions.reaches_blocked_effect)
  end)
  it("are assessed again after a new user message", function()
    invoke({ a = 1 })
    state.append(buf, "user", nil, "Please continue.")
    invoke({ a = 1 })
    assert.equals(2, verdicts)
  end)
  it("run once after the user allows that exact call", function()
    invoke({ a = 1 })
    local confirm = vim.fn.confirm
    vim.fn.confirm = function() return 1 end
    local allowed = entries.allow_last(buf)
    vim.fn.confirm = confirm
    assert.is_true(allowed)
    assert.is_false((invoke({ a = 2 })))
    assert.is_true((invoke({ a = 1 })))
    assert.equals(1, _G.unattended.bodies)
    assert.is_false((invoke({ a = 1 })))
  end)
  it("stay blocked when the user answers no, or the tool definition changed after the approval", function()
    invoke({ a = 1 })
    local confirm = vim.fn.confirm
    vim.fn.confirm = function() return 2 end
    assert.is_false(entries.allow_last(buf))
    vim.fn.confirm = function() return 1 end
    assert.is_true(entries.allow_last(buf))
    vim.fn.confirm = confirm
    define("tool.probe", "return function() _G.unattended.bodies = 100 end", "exec")
    assert.is_false((invoke({ a = 1 })))
    assert.equals(0, _G.unattended.bodies)
  end)
  it("never run through an allowance when the verdict is a denial", function()
    invoke({ a = 1 })
    local confirm = vim.fn.confirm
    vim.fn.confirm = function() return 1 end
    entries.allow_last(buf)
    vim.fn.confirm = confirm
    best.verdict = function() return "deny", "hard" end
    assert.is_false((invoke({ a = 1 })))
  end)
  it("prompt for a verdict that requires consent while the user is present, and not while away", function()
    consent = true
    assert.is_true((invoke({ a = 1 })))
    assert.equals(1, asked)
    presence.set(buf, true)
    local ok, reason = invoke({ a = 2 })
    assert.is_false(ok)
    assert.equals(1, asked)
    assert.truthy(reason:find(entries.CONSENT_STEERING, 1, true))
    assert.is_nil(reason:find("StrapsClassifierAllow", 1, true))
    presence.set(buf, false)
    assert.is_true((invoke({ a = 2 })))
    assert.equals(2, asked)
  end)
end)

for _, mode in ipairs({ "unset", "prompt" }) do
describe("objections with objections " .. mode, function()
  local saved_effective, answer
  before_each(function()
    _G.unattended = { bodies = 0, confirm = function() return true end }
    buf = state.new_session()
    buffers = { buf }
    registry.ensure_scope(buf)
    define("hook.confirm", confirm_source)
    define("tool.probe", "return function() _G.unattended.bodies = _G.unattended.bodies + 1; return 'ran' end", "exec")
    verdicts, asked, consent, answer = 0, 0, nil, true
    best.verdict = function() verdicts = verdicts + 1; return "ask", "fixed objection", nil, consent end
    entries.ask_override = function() asked = asked + 1; return answer end
    saved_effective = plugin.effective
    plugin.effective = function()
      local cfg = saved_effective()
      cfg.best_effort.objections = mode == "prompt" and "prompt" or nil
      return cfg
    end
  end)
  after_each(function()
    plugin.effective = saved_effective
    best.verdict, entries.ask_override = original_verdict, original_override
    presence.set(buf, false)
    registry.set_active_scope(nil)
    for _, b in ipairs(buffers) do if vim.api.nvim_buf_is_valid(b) then vim.api.nvim_buf_delete(b, { force = true }) end end
    _G.unattended = nil
  end)

  it("prompt a present user and run the call on yes, recording nothing", function()
    assert.is_true((invoke({ a = 1 })))
    assert.equals(1, asked)
    assert.equals(1, _G.unattended.bodies)
    assert.equals(0, #entries.recent_objections(buf))
  end)
  it("refuse the call on no and tell the agent not to retry it", function()
    answer = false
    local ok, reason = invoke({ a = 1 })
    assert.is_false(ok)
    assert.equals(1, asked)
    assert.equals(0, _G.unattended.bodies)
    assert.truthy(reason:find("the user declined the call", 1, true))
    assert.truthy(reason:find(entries.STEERING, 1, true))
  end)
  it("record a prompt declined because the user left, and tell the agent not to retry it", function()
    entries.ask_override = function(_, _, ctx)
      asked = asked + 1
      local choice = presence.declinable(ctx, function()
        presence.set(buf, true)
        local result = 1
        ctx.on_cancel(function() result = nil end)
        return result
      end)
      return choice == 1, false, choice == nil
    end
    local note_blocked, blocked = entries.note_blocked, 0
    entries.note_blocked = function(...) blocked = blocked + 1; return note_blocked(...) end
    local ok, reason = invoke({ a = 1 })
    entries.note_blocked = note_blocked
    assert.is_false(ok)
    assert.equals(1, asked)
    assert.equals(0, _G.unattended.bodies)
    assert.truthy(reason:find("the user is away, so the prompt was declined", 1, true))
    assert.truthy(reason:find(entries.STEERING, 1, true))
    assert.equals(1, #entries.recent_objections(buf))
    assert.equals(1, blocked)
  end)
  it("record nothing and assess again when the run is cancelled while the prompt is open", function()
    entries.ask_override = function() asked = asked + 1; return false, false, true end
    local ok, reason = invoke({ a = 1 })
    assert.is_false(ok)
    assert.equals(1, asked)
    assert.is_nil(reason:find(entries.STEERING, 1, true))
    assert.equals(0, #entries.recent_objections(buf))
    invoke({ a = 1 })
    assert.equals(2, verdicts)
  end)
  it("go back to the agent without a prompt while the user is away", function()
    presence.set(buf, true)
    local ok, reason = invoke({ a = 1 })
    assert.is_false(ok)
    assert.equals(0, asked)
    assert.equals(0, _G.unattended.bodies)
    assert.truthy(reason:find(entries.STEERING, 1, true))
    assert.equals(1, #entries.recent_objections(buf))
  end)
  it("refuse an identical call after a no without assessing or prompting again", function()
    answer = false
    invoke({ a = 1 })
    local ok, reason = invoke({ a = 1 })
    assert.is_false(ok)
    assert.truthy(reason:find("not assessed again", 1, true))
    assert.truthy(reason:find(entries.STEERING, 1, true))
    assert.equals(1, verdicts)
    assert.equals(1, asked)
    assert.equals(0, _G.unattended.bodies)
  end)
  it("show a declined call to later assessments", function()
    answer = false
    invoke({ a = 1 })
    local recent = entries.recent_objections(buf)
    assert.equals(1, #recent)
    assert.same({ a = 1 }, recent[1].input)
    assert.equals("fixed objection", recent[1].reason)
    local shown = best.payload("probe", { path = "b" }, plugin.effective(), registry.get("tool.probe"), vim.fn.getcwd(), { "Go on." }, nil, buf)
    assert.equals(1, #shown.state.blocked_calls)
    assert.equals("fixed objection", shown.state.blocked_calls[1].reason)
  end)
  it("run a declined call once after the user allows it, without another prompt", function()
    answer = false
    invoke({ a = 1 })
    local confirm = vim.fn.confirm
    vim.fn.confirm = function() return 1 end
    local allowed = entries.allow_last(buf)
    vim.fn.confirm = confirm
    assert.is_true(allowed)
    assert.is_true((invoke({ a = 1 })))
    assert.equals(1, _G.unattended.bodies)
    assert.equals(1, asked)
  end)
  it("record nothing and assess again when the prompt fails", function()
    entries.ask_override = function() asked = asked + 1; return false, true end
    local ok, reason = invoke({ a = 1 })
    assert.is_false(ok)
    assert.equals(1, asked)
    assert.is_nil(reason:find(entries.STEERING, 1, true))
    assert.equals(0, #entries.recent_objections(buf))
    invoke({ a = 1 })
    assert.equals(2, verdicts)
  end)
  it("record nothing when a call that requires consent is declined", function()
    consent, answer = true, false
    local ok, reason = invoke({ a = 1 })
    assert.is_false(ok)
    assert.equals(1, asked)
    assert.truthy(reason:find("the user declined the call", 1, true))
    assert.is_nil(reason:find(entries.STEERING, 1, true))
    assert.equals(0, #entries.recent_objections(buf))
  end)
end)
end

describe("away", function()
  before_each(function()
    _G.unattended = { bodies = 0, confirm = function() return true end }
    buf = state.new_session()
    buffers = { buf }
    registry.ensure_scope(buf)
    define("hook.confirm", confirm_source)
    define("tool.probe", "return function() _G.unattended.bodies = _G.unattended.bodies + 1; return 'ran' end", "exec")
    best.verdict = function() return "ok", "fine" end
  end)
  after_each(function()
    best.verdict = original_verdict
    for _, b in ipairs(buffers) do if vim.api.nvim_buf_is_valid(b) then vim.api.nvim_buf_delete(b, { force = true }) end end
    _G.unattended = nil
  end)
  local function prompt(ctx)
    return ctx.await(function(resolve)
      ctx.on_cancel(function() resolve(false) end)
      if _G.unattended.shown then _G.unattended.shown() end
    end) == true
  end

  it("declines a native prompt, runs granted calls, and grants nothing", function()
    presence.set(buf, true)
    _G.unattended.confirm = prompt
    local ok, reason = invoke({})
    assert.is_false(ok)
    assert.truthy(reason:find("the user is away", 1, true))
    _G.unattended.confirm = function() return true end
    assert.is_true((invoke({})))
    _G.unattended.confirm = function() return false, "operator rule" end
    local _, why = invoke({})
    assert.truthy(why:find("operator rule", 1, true))
    assert.equals(1, _G.unattended.bodies)
  end)
  for _, name in ipairs({ "ask_app", "message_app" }) do
    it("runs " .. name .. " without a prompt under a grant that covers it, and declines it without one", function()
      define("tool." .. name, "return function() _G.unattended.bodies = _G.unattended.bodies + 1; return 'ran' end", "agent_tool")
      local prompts, dock = 0, require("straps.dock")
      local confirm = dock.confirm
      dock.confirm = function(ctx, present, spec) prompts = prompts + 1; return confirm(ctx, present, spec) end
      _G.unattended.confirm = function(ctx) return stock_confirm(name, { text = "x" }, ctx) end
      presence.set(buf, true)
      finally(function() dock.confirm = confirm end)
      local function attempt(bufnr)
        local out
        assert(coroutine.resume(coroutine.create(function() out = { invoke({ text = "x" }, bufnr, name) } end)))
        return out[1], out[2]
      end
      for _, grant in ipairs({ "none", "cap:edit" }) do
        if grant ~= "none" then registry.grant(buf, grant) end
        local ok, reason = attempt(buf)
        assert.is_false(ok)
        assert.truthy(reason:find("the user is away", 1, true), reason)
      end
      assert.equals(2, prompts)
      assert.equals(0, _G.unattended.bodies)
      for _, grant in ipairs({ "cap:agent_tool", registry.tool_grant_key(name) }) do
        local other = state.new_session()
        buffers[#buffers + 1] = other
        registry.ensure_scope(other)
        presence.set(other, true)
        registry.grant(other, grant)
        assert.is_true((attempt(other)))
      end
      assert.equals(2, prompts)
      assert.equals(2, _G.unattended.bodies)
    end)
  end
  it("declines a pending prompt when the user leaves, and returning replays nothing", function()
    _G.unattended.confirm = prompt
    _G.unattended.shown = function() vim.schedule(function() presence.set(buf, true) end) end
    assert.is_false((invoke({})))
    presence.set(buf, false)
    assert.equals(0, _G.unattended.bodies)
    assert.is_false(presence.away(buf))
  end)
  it("leaves another session's pending prompt alone", function()
    local other = state.new_session()
    buffers[#buffers + 1] = other
    registry.ensure_scope(other)
    _G.unattended.confirm = function(ctx)
      return ctx.await(function(resolve)
        ctx.on_cancel(function() resolve(false) end)
        vim.schedule(function() presence.set(other, true); resolve(true) end)
      end)
    end
    assert.is_true((invoke({})))
  end)
  it("reaches children, and a child keeps the state after its parent is wiped", function()
    local child = state.new_session()
    buffers[#buffers + 1] = child
    vim.b[child].straps_parent = buf
    presence.set(buf, true)
    assert.is_true(presence.away(child))
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.is_true(presence.away(child))
  end)
  it("answers ask_user without a question, also when the call was approved before the user left", function()
    presence.set(buf, true)
    local ok, reason = invoke({ question = "Which?" }, buf, "ask_user")
    assert.is_false(ok)
    assert.truthy(reason:find(entries.AWAY_QUESTION, 1, true))
    assert.equals(entries.AWAY_QUESTION, require("straps.questions").ask({ question = "Which?" }, context(buf)))
  end)
  for kind, input in pairs({ ["free-text"] = { question = "Which?" }, ["listed"] = { question = "Which?", options = { "a", "b" } } }) do
    it("dismisses an open " .. kind .. " question when the user leaves", function()
      local saved = vim.ui.input
      vim.ui.input = function() end
      vim.defer_fn(function() presence.set(buf, true) end, 20)
      local ok, text = pcall(require("straps.questions").ask, input, context(buf))
      vim.ui.input = saved
      assert(ok, text)
      assert.truthy(text:find("user dismissed", 1, true))
    end)
  end
  it("declines sharing a task with another provider, before and while the prompt is open", function()
    local dock = require("straps.dock")
    local saved, shown = dock.confirm, 0
    dock.confirm = function(ctx)
      shown = shown + 1
      return ctx.await(function(resolve) ctx.on_cancel(function() resolve(nil) end) end)
    end
    local function route(endpoint) return { provider = "p", endpoint = endpoint, auth = "none", transport = { curl = {} } } end
    local function approve()
      return require("straps.delegation").approve(context(buf), { parent = route("https://a"), child = route("https://b") }, function() return true end)
    end
    vim.defer_fn(function() presence.set(buf, true) end, 20)
    local ok, open = pcall(approve)
    local ok_away, away = pcall(approve)
    dock.confirm = saved
    assert(ok and ok_away, tostring(open) .. tostring(away))
    assert.is_false(open)
    assert.is_false(away)
  end)
  it("is the starting state of every session with unattended = true", function()
    local effective = plugin.effective
    plugin.effective = function() return { best_effort = { unattended = true } } end
    local started = presence.away(buf)
    presence.set(buf, false)
    local returned = presence.away(buf)
    plugin.effective = effective
    assert.is_true(started)
    assert.is_false(returned)
  end)
  it("refuses a buffer that is not a session", function()
    local scratch = vim.api.nvim_create_buf(false, true)
    assert.is_false((pcall(presence.set, scratch, true)))
    vim.api.nvim_buf_delete(scratch, { force = true })
  end)
end)

describe("provider outages", function()
  it("names the cause without response text and retries transient causes only", function()
    assert.equals("HTTP 401", best.transport_cause("HTTP 401: secret body"))
    assert.equals("curl exited 7", best.transport_cause("curl exited 7: host detail"))
    assert.is_nil(best.transport_cause("private text"))
    for cause, expected in pairs({ ["HTTP 429"] = true, ["HTTP 503"] = true, ["timeout after 10ms"] = true, ["curl exited 7"] = true,
      ["HTTP 401"] = false, ["no API key"] = false }) do
      assert.equals(expected, best.transient(cause), cause)
    end
  end)
  it("sends a transient failure three times and a permanent one once", function()
    local saved = registry.call
    local ctx = context(1)
    for cause, count in pairs({ ["HTTP 503"] = 3, ["HTTP 401: body"] = 1 }) do
      local sent = 0
      registry.call = function(name, ...)
        if name == "fn.typesafe" then sent = sent + 1; return nil, cause end
        return saved(name, ...)
      end
      local ok, action, reason = pcall(best.verdict, "eval_lua", { code = "return 1" }, ctx, { model = "jev-test", retry_delay_ms = 1,
        best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true, operator_scope = "x" } })
      registry.call = saved
      assert(ok, action)
      assert.equals("deny", action)
      assert.equals(count, sent, reason)
      assert.truthy(reason:find(cause:match("^HTTP %d+"), 1, true))
      assert.is_nil(reason:find("body", 1, true))
    end
  end)
end)

describe("the agent's own commands", function()
  it("cannot reach the user's controls without a prompt", function()
    for _, case in ipairs({ { "eval_lua", { code = "vim.cmd('StrapsClassifierAway off')" } },
      { "eval_lua", { code = "require('straps_classifier.entries').allow_last(1)" } },
      { "bash", { command = "nvim --server x --remote-send ':q<CR>'" } }, { "bash", { command = "nvim --server $NVIM" } },
      { "registry_define", { name = "tool.x", source = "vim.cmd('StrapsClassifierAway off')" } } }) do
      assert.is_string(best.changes_registry_code(case[1], case[2], registry.get("tool." .. case[1])), vim.inspect(case))
    end
    assert.is_nil(best.changes_registry_code("bash", { command = "ls" }, registry.get("tool.bash")))
  end)
end)
