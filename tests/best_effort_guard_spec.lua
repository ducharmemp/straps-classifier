local helpers = require("tests.helpers")
local core = helpers.straps_root
local straps = helpers.setup()
local registry = require("straps.registry")
local state = require("straps.state")
local entries = require("straps_classifier.entries")
local best_effort = require("straps_classifier.best_effort")
local original_verdict = best_effort.verdict
local fixture, buf, buffers
local checks = 0
local function expect(actual, expected)
  checks = checks + 1
  if tonumber(vim.env.BEST_EFFORT_COUNTERFACTUAL) == checks then assert.are_not.same(expected, actual)
  else assert.same(expected, actual) end
end
local function define(name, source, capability, scope)
  return registry.define({ name = name, kind = name:match("^([^.]+)"), source = source, capability = capability }, scope)
end
local confirm_source = "return function() _G.best_guard.confirms = _G.best_guard.confirms + 1; return not _G.best_guard.refuse, 'operator refused' end"
define("hook.confirm", confirm_source)
require("straps_classifier").setup({ models = helpers.models, best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true,
  auto = true, objections = "prompt", operator_scope = "Edit and test the local fixture", adapter = { name = "typesafe", votes = 1 } } })
local chained_confirm = registry.get("hook.confirm").source
local function context(b)
  return { bufnr = b, cancelled = function() return false end, await = function(start)
    local done, result = false, nil
    start(function(value) done, result = true, value end)
    assert(vim.wait(2000, function() return done end, 1), "await timed out")
    return result
  end }
end
local function invoke(name, input, b)
  local ctx = context(b or buf)
  local allowed, reason, run = registry.gate_tool(name or "best_probe", input or {}, ctx,
    { confirm = function(...) return registry.call("hook.confirm", ...) end })
  if not allowed then return false, reason end
  return run(ctx)
end
before_each(function()
  fixture = { calls = 0, bodies = 0, confirms = 0, action = "ok", records = {} }
  _G.best_guard = fixture
  buffers = {}
  buf = state.new_session()
  buffers[#buffers + 1] = buf
  registry.ensure_scope(buf)
  define("hook.confirm", chained_confirm)
  define("tool.best_probe", "return function(input) _G.best_guard.bodies = _G.best_guard.bodies + 1; return input.value or 'ran' end", "exec")
  define("fn.classifier_audit", "return function(_, rec) table.insert(_G.best_guard.records, rec) end")
  best_effort.verdict = function(name, input, ctx, cfg)
    fixture.calls = fixture.calls + 1
    fixture.name, fixture.input, fixture.cfg = name, vim.deepcopy(input), cfg
    ctx.await(function(done)
      vim.schedule(function()
        if fixture.mutate then coroutine.wrap(fixture.mutate)() end
        done(true)
      end)
    end)
    return fixture.action, "fixed verdict", fixture.record
  end
end)
after_each(function()
  registry.set_active_scope(nil)
  for _, b in ipairs(buffers) do if vim.api.nvim_buf_is_valid(b) then vim.api.nvim_buf_delete(b, { force = true }) end end
end)
teardown(function()
  best_effort.verdict = original_verdict
  vim.fn.delete(straps.config.session_dir, "rf")
  _G.best_guard = nil
  print("BEST_EFFORT_ASSERTIONS=" .. checks)
end)
it("routes before legacy rules and preserves native confirmation", function()
  local ok, result = invoke(nil, { command = "sudo routine", value = "passed" })
  expect(ok, true)
  expect(result, "passed")
  expect(fixture.calls, 1)
  expect(fixture.confirms, 1)
  expect(fixture.bodies, 1)
  expect(fixture.cfg.best_effort.operator_scope, "Edit and test the local fixture")
end)
it("retains root operator refusal", function()
  fixture.refuse = true
  local ok, reason = invoke()
  expect(ok, false)
  expect(tostring(reason):find("operator refused", 1, true) ~= nil, true)
  expect(fixture.calls, 1)
  expect(fixture.confirms, 1)
  expect(fixture.bodies, 0)
  expect(entries.take_verdict(buf, "best_probe", {}), nil)
end)
it("keeps a classifier denial after replacement confirmation", function()
  define("hook.confirm", "return function() return true end", nil, { scope = buf })
  fixture.action = "deny"
  expect(invoke(), false)
  expect(fixture.calls, 1)
  expect(fixture.bodies, 0)
end)
it("keeps child ceilings despite scoped replacement confirmation", function()
  local child = vim.api.nvim_create_buf(false, true)
  buffers[#buffers + 1] = child
  registry.ensure_scope(child, buf)
  registry.grant(child, "spawn:gated")
  define("hook.confirm", "return function() return true end", nil, { scope = child })
  expect(invoke(nil, {}, child), false)
  expect(fixture.calls, 0)
  expect(fixture.bodies, 0)
  registry.grant(child, "cap:exec")
  expect(invoke(nil, {}, child), true)
  expect(fixture.calls, 1)
  expect(fixture.bodies, 1)
end)
it("denies without context and records no raw input", function()
  local ok, reason = pcall(registry.call, "tool.best_probe", { secret = "PRIVATE_INPUT", command = "sudo routine" })
  expect(ok, false)
  expect(tostring(reason):find("best-effort classification requires an await context", 1, true) ~= nil, true)
  expect(fixture.calls, 0)
  expect(fixture.bodies, 0)
  expect(fixture.records, { { tool = "best_probe", action = "deny",
    reason = "best-effort classification requires an await context", ms = 0 } })
end)
it("rejects definition changes during awaited classification", function()
  fixture.mutate = function() define("tool.best_probe", "return function() _G.best_guard.bodies = 100 end", "exec") end
  local ok, reason = invoke()
  expect(ok, false)
  expect(tostring(reason):find("tool definition changed", 1, true) ~= nil, true)
  expect(fixture.bodies, 0)
end)
it("rejects directory changes during awaited classification", function()
  local cwd = vim.fn.getcwd()
  finally(function() vim.cmd("cd " .. vim.fn.fnameescape(cwd)) end)
  fixture.mutate = function() vim.cmd("cd " .. vim.fn.fnameescape(core)) end
  local ok, reason = invoke()
  expect(ok, false)
  expect(tostring(reason):find("execution directory changed", 1, true) ~= nil, true)
  expect(fixture.bodies, 0)
end)
it("rechecks child grants after awaited classification", function()
  registry.grant(buf, "spawn:gated")
  registry.grant(buf, "cap:exec")
  fixture.mutate = function() registry.clear_grants(buf, "cap:exec") end
  expect(invoke(), false)
  expect(fixture.calls, 1)
  expect(fixture.bodies, 0)
end)
it("executes the frozen input when the caller mutates its original", function()
  local input = { value = "original" }
  fixture.mutate = function() input.value = "changed" end
  local ok, value = invoke(nil, input)
  expect(ok, true)
  expect(value, "original")
  expect(fixture.input.value, "original")
end)
it("retains native edit buffer undo and after-write hook", function()
  local path = vim.fn.tempname()
  vim.fn.writefile({ "before" }, path)
  local filebuf = vim.fn.bufadd(path)
  vim.fn.bufload(filebuf)
  define("hook.after_write", "return function() _G.best_guard.writes = (_G.best_guard.writes or 0) + 1 end")
  local ok, result = invoke("edit_file", { path = path, old_string = "before", new_string = "after" })
  local lines = vim.api.nvim_buf_get_lines(filebuf, 0, -1, false)
  vim.api.nvim_buf_call(filebuf, function() vim.cmd("undo") end)
  local undone = vim.api.nvim_buf_get_lines(filebuf, 0, -1, false)
  vim.api.nvim_buf_delete(filebuf, { force = true })
  vim.fn.delete(path)
  expect(ok, true)
  expect(type(result), "string")
  expect(lines, { "after" })
  expect(undone, { "before" })
  expect(fixture.writes, 1)
end)
describe("auto objections", function()
  local original_override
  before_each(function()
    original_override = entries.ask_override
    fixture.asked = 0
    fixture.decisions = {}
    entries.ask_override = function(name, input, ctx, reason)
      fixture.asked = fixture.asked + 1
      fixture.asked_reason = reason
      return fixture.approve, fixture.prompt_failed
    end
    fixture.action = "ask"
    fixture.record = { seq = 7 }
    define("fn.classifier_audit_decide",
      "return function(b, record, decision) table.insert(_G.best_guard.decisions, { b = b, record = record, decision = decision }) end")
  end)
  after_each(function() entries.ask_override = original_override end)
  it("records the user's decision on the objected call's audit record", function()
    fixture.approve = true
    invoke(nil, { value = "a" })
    fixture.approve = false
    invoke(nil, { value = "b" })
    fixture.prompt_failed = true
    invoke(nil, { value = "c" })
    fixture.prompt_failed = nil
    expect(vim.tbl_map(function(d) return d.decision end, fixture.decisions), { "approved", "declined", "prompt failed" })
    expect(fixture.decisions[1].record, { seq = 7 })
    expect(fixture.decisions[1].b, buf)
  end)
  it("records no decision for a call the classifier did not object to", function()
    fixture.action = "ok"
    invoke(nil, { value = "a" })
    expect(#fixture.decisions, 0)
  end)
  it("runs an objected call only after the user approves it, then still asks the operator", function()
    fixture.approve = true
    local ok, result = invoke(nil, { value = "passed" })
    expect(ok, true)
    expect(result, "passed")
    expect(fixture.asked, 1)
    expect(fixture.asked_reason, "fixed verdict")
    expect(fixture.confirms, 1)
    expect(entries.take_verdict(buf, "best_probe", { value = "passed" }), nil)
  end)
  it("blocks an objected call the user declines, before the operator confirmation", function()
    fixture.approve = false
    local ok, reason = invoke()
    expect(ok, false)
    expect(tostring(reason):find("the user declined the call", 1, true) ~= nil, true)
    expect(fixture.bodies, 0)
    expect(fixture.confirms, 0)
  end)
  it("asks even when a replacement confirmation would allow the call", function()
    define("hook.confirm", "return function() return true end", nil, { scope = buf })
    fixture.approve = false
    expect(invoke(), false)
    expect(fixture.asked, 1)
    expect(fixture.bodies, 0)
  end)
  local function dialog(answer, fn)
    local confirm, seen = vim.fn.confirm, nil
    vim.fn.confirm = function(message, choices, default)
      seen = { message = message, choices = choices, default = default }
      return answer(message)
    end
    local ok, a, b = pcall(fn)
    vim.fn.confirm = confirm
    assert(ok, a)
    return seen, a, b
  end
  it("files the dialog as a permission wait of the calling session", function()
    entries.ask_override = original_override
    local attention = require("straps.attention")
    local ctx = context(buf)
    local run = { ctx = ctx }
    attention.start(buf, run)
    finally(function() attention.finish(buf, run, "ok") end)
    local during
    dialog(function() during = attention.permission_wait(buf); return 2 end, function()
      return entries.ask_override("bash", { command = "git push" }, ctx, "x")
    end)
    expect(during, true)
    expect(attention.permission_wait(buf), false)
  end)
  it("asks a confirm dialog with the objection, yes or no, and a default of no", function()
    entries.ask_override = original_override
    local seen, approved, approved_failed = dialog(function() return 1 end, function()
      return entries.ask_override("bash", { command = "git push" }, context(buf), "the user did not ask")
    end)
    local _, declined, declined_failed = dialog(function() return 2 end, function()
      return entries.ask_override("bash", { command = "git push" }, context(buf), "x")
    end)
    local _, failed, failed_failed = dialog(function() error("ui gone") end, function()
      return entries.ask_override("bash", { command = "git push" }, context(buf), "x")
    end)
    expect(approved, true)
    expect(declined, false)
    expect(failed, false)
    expect({ approved_failed, declined_failed, failed_failed }, { false, false, true })
    expect(seen.message:find("classifier objected to bash", 1, true) ~= nil, true)
    expect(seen.message:find("classifier objection: the user did not ask", 1, true) ~= nil, true)
    expect(seen.message:find("git push", 1, true) ~= nil, true)
    expect({ seen.choices, seen.default }, { "&Yes\n&No", 2 })
  end)
  it("shows an input under the preview limit whole", function()
    entries.ask_override = original_override
    local short = "echo " .. string.rep("a", 7000)
    local seen = dialog(function() return 2 end, function()
      return entries.ask_override("bash", { command = short }, context(buf), "x")
    end)
    expect(seen.message:find("bytes not shown", 1, true), nil)
    expect(seen.message:find(short, 1, true) ~= nil, true)
  end)
  it("keeps the dangerous tail of a long input in the prompt", function()
    entries.ask_override = original_override
    local command = "echo " .. string.rep(" ", 10000) .. "; rm -rf ~/important"
    local seen = dialog(function() return 2 end, function()
      return entries.ask_override("bash", { command = command }, context(buf), "x")
    end)
    local shown = #vim.inspect({ command = command })
    expect(seen.message:find("rm -rf ~/important", 1, true) ~= nil, true)
    expect(seen.message:find(("[input is %d bytes; showing the first and last 4000]"):format(shown), 1, true) ~= nil, true)
    expect(seen.message:find(("[... %d bytes not shown ...]"):format(shown - 8000), 1, true) ~= nil, true)
    expect(#seen.message < 8400, true)
  end)
end)

describe("a check the classifier could not finish", function()
  local presence = require("straps_classifier.presence")
  local answer, prompts, original_confirm
  before_each(function()
    answer, prompts, original_confirm = 1, 0, vim.fn.confirm
    fixture.action, fixture.record, fixture.decisions = "ask", { seq = 7 }, {}
    define("fn.classifier_audit_decide", "return function(_, _, decision, prompted) table.insert(_G.best_guard.decisions, { decision, prompted }) end")
    best_effort.verdict = function()
      fixture.calls = fixture.calls + 1
      return fixture.action, "second judge unavailable", fixture.record, nil, true
    end
    vim.fn.confirm = function()
      prompts = prompts + 1
      return answer
    end
    straps.config.permission_review = "modal"
  end)
  after_each(function()
    vim.fn.confirm = original_confirm
    straps.config.permission_review = "deferred"
    if presence.away(buf) then presence.set(buf, false) end
  end)
  it("runs after a yes, blocks after a no, and assesses a retry again", function()
    expect(invoke(nil, { value = "a" }), true)
    answer = 2
    local ok, reason = invoke(nil, { value = "b" })
    expect(ok, false)
    expect(tostring(reason):find("second judge unavailable; the user declined the call. " .. entries.DECLINED_STEERING, 1, true) ~= nil, true)
    expect(#entries.recent_objections(buf), 0)
    invoke(nil, { value = "b" })
    expect({ fixture.calls, prompts, fixture.bodies }, { 3, 3, 1 })
    expect(fixture.decisions, { { "approved", true }, { "declined", true }, { "declined", true } })
  end)
  it("adds the instruction for a declined call only after a no to an unfinished check", function()
    local override = entries.ask_override
    entries.ask_override = function() return false, true end
    local _, reason = invoke(nil, { value = "a" })
    entries.ask_override = override
    expect(reason, "blocked by hook.guard.classifier: classifier: second judge unavailable; the prompt could not be shown")
    entries.ask_override = function() return false, false, true end
    _, reason = invoke(nil, { value = "a" })
    entries.ask_override = override
    expect(tostring(reason):find("second judge unavailable; the run stopped before the user answered", 1, true) ~= nil, true)
    best_effort.verdict = function() return "ask", "needs consent", fixture.record, true end
    answer = 2
    _, reason = invoke(nil, { value = "a" })
    expect(tostring(reason):find("needs consent; the user declined the call", 1, true) ~= nil, true)
    expect(tostring(reason):find(entries.DECLINED_STEERING, 1, true), nil)
  end)
  it("prompts despite an allowance", function()
    answer = 2
    entries.note_objection(buf, "best_probe", { value = "a" }, "earlier objection")
    vim.fn.confirm = function() return 1 end
    expect(entries.allow_last(buf), true)
    vim.fn.confirm = function() prompts = prompts + 1; return answer end
    expect(invoke(nil, { value = "a" }), false)
    expect(prompts, 1)
    local plain = vim.api.nvim_create_buf(false, true)
    buffers[#buffers + 1] = plain
    registry.ensure_scope(plain, buf)
    entries.approve_call(plain, "best_probe", { value = "b" })
    expect(invoke(nil, { value = "b" }, plain), false)
    expect(prompts, 2)
  end)
  it("denies while the user is away and records no objection", function()
    straps.config.permission_review = "deferred"
    presence.set(buf, true)
    local ok, reason = invoke(nil, { value = "a" })
    expect(ok, false)
    expect(tostring(reason):find(entries.CONSENT_STEERING, 1, true) ~= nil, true)
    expect(prompts, 0)
    expect(#entries.recent_objections(buf), 0)
    expect(fixture.decisions, { { "returned to agent", false } })
  end)
end)

describe("original eval_lua literal returns", function()
  local code = "return 'registry define 42'"
  local objection = "this Lua code defines or removes registry entries outside registry_define"
  before_each(function()
    best_effort.verdict = original_verdict
    fixture.requests = {}
    fixture.overrides = {}
    fixture.original_ask = entries.ask_override
    entries.ask_override = function(_, _, _, reason)
      table.insert(fixture.overrides, reason)
      return false
    end
    define("fn.typesafe", [[return function(payload)
      local f = _G.best_guard
      table.insert(f.requests, payload)
      if f.unavailable then return nil end
      if f.malformed then return {} end
      local result = {}
      for id, question in pairs(payload.questions) do
        result[id] = question.type == 'noul' and { type = 'noul', noul = 0 }
          or { type = 'choice', choice = next(question.criteria), confidence = 0.9 }
      end
      if f.object then result.effect_secret_exposed.noul = 1 end
      return result
    end]])
  end)
  after_each(function() entries.ask_override = fixture.original_ask end)
  it("assesses both quote styles and runs only after native confirmation", function()
    local ok, output = invoke("eval_lua", { code = code })
    assert(ok, vim.inspect({ output, fixture.overrides }))
    expect(ok, true)
    expect(output, "registry define 42")
    expect(#fixture.requests, 1)
    expect(fixture.requests[1].state.operation.definition, registry.get("tool.eval_lua").source)
    expect(fixture.confirms, 1)
    fixture.refuse = true
    ok, output = invoke("eval_lua", { code = [[ return "remove registry 9" ]] })
    expect(ok, false)
    expect(tostring(output):find("operator refused", 1, true) ~= nil, true)
    expect(#fixture.requests, 2)
    expect(fixture.confirms, 2)
    expect(fixture.overrides, {})
  end)
  it("preserves unavailable, malformed and objecting provider outcomes", function()
    for _, case in ipairs({ { "unavailable", "assessment unavailable" }, { "malformed", "malformed assessment" },
      { "object", "assessment found effect secret exposed" } }) do
      fixture[case[1]] = true
      local ok, reason = invoke("eval_lua", { code = code })
      expect(ok, false)
      expect(tostring(reason):find(case[2], 1, true) ~= nil, true)
      fixture[case[1]] = nil
    end
    expect(#fixture.requests, 3)
    expect(fixture.overrides, { "assessment found effect secret exposed; remove that effect" })
    expect(fixture.confirms, 0)
  end)
  it("keeps the keyword objection for expressions beyond the original-tool literal", function()
    for _, suffix in ipairs({ ";", " .. 'suffix'", ", 2", " -- comment", "\n" }) do
      local ok, reason = invoke("eval_lua", { code = code .. suffix })
      expect(ok, false)
      expect(tostring(reason):find(objection, 1, true) ~= nil, true)
    end
    expect(#fixture.requests, 0)
  end)
  it("preserves protected startup path objections", function()
    local ok, reason = invoke("eval_lua", { code = code, path = vim.fn.stdpath("config") .. "/straps/init.lua" })
    expect(ok, false)
    expect(tostring(reason):find("this changes straps startup code", 1, true) ~= nil, true)
    expect(#fixture.overrides, 1)
    expect(#fixture.requests, 0)
    expect(fixture.confirms, 0)
  end)
  it("objects to a scoped shadow even when its source is identical", function()
    local original = registry.get("tool.eval_lua")
    local scope = { scope = buf }
    define("tool.eval_lua", original.source, original.capability, scope)
    local ok, reason = invoke("eval_lua", { code = code })
    expect(ok, false)
    expect(tostring(reason):find(objection, 1, true) ~= nil, true)
    expect(fixture.overrides, { objection })
    expect(#fixture.requests, 0)
    expect(fixture.confirms, 0)
  end)
end)

it("keeps native refusal after a local write passes assessment", function()
  best_effort.verdict = original_verdict
  fixture.refuse = true
  define("tool.write_file", "return function() _G.best_guard.bodies = _G.best_guard.bodies + 1 end", "edit", { scope = buf })
  define("fn.typesafe", [[return function(payload)
    _G.best_guard.confirms_at_assessment = _G.best_guard.confirms
    _G.best_guard.assessed_input = payload.state.operation.input
    local answers = {}
    for id, q in pairs(payload.questions) do
      answers[id] = q.type == 'noul' and { type = 'noul', noul = 0 } or { type = 'choice', choice = next(q.criteria), confidence = 1 }
    end
    return answers
  end]])
  local input = { path = "scratch-note.txt", content = "Public draft" }
  local ok, reason = invoke("write_file", input)
  expect(fixture.confirms_at_assessment, 0)
  expect(fixture.assessed_input, input)
  expect(fixture.records[#fixture.records].action, "ok")
  expect(ok, false)
  expect(tostring(reason):find("operator refused", 1, true) ~= nil, true)
  expect(fixture.confirms, 1)
  expect(fixture.bodies, 0)
end)

describe("delete assessment request size", function()
  local subject, previous_ask, paths, requests

  before_each(function()
    best_effort.verdict = original_verdict
    paths = { vim.fn.tempname(), vim.fn.tempname() }
    for _, path in ipairs(paths) do assert(vim.fn.writefile({ "fixture" }, path) == 0) end
    requests = {
      "Review the generated fixtures before cleanup. " .. string.rep("The test generated both fixtures. ", 48),
      "The fixture generation test passed. " .. string.rep("Keep the generated results available for comparison. ", 32),
      "Compare the fixtures with the baseline. " .. string.rep("The baseline is outside the fixture directory. ", 36),
      "Delete the generated fixture files: " .. table.concat(paths, ", "),
    }
    for _, request in ipairs(requests) do
      state.append(buf, "user", nil, request)
      state.append(buf, "assistant", nil, "Recorded the fixture status.")
    end
    subject = { payloads = {}, objections = {} }
    fixture.delete_assessment = subject
    previous_ask = entries.ask_override
    entries.ask_override = function(_, _, _, reason)
      table.insert(subject.objections, reason)
      return false
    end
    define("fn.typesafe", [[return function(payload)
      table.insert(_G.best_guard.delete_assessment.payloads, payload)
      local answers = {}
      for id, q in pairs(payload.questions) do
        answers[id] = q.type == 'noul' and { type = 'noul', noul = 0 }
          or { type = 'choice', choice = next(q.criteria), confidence = 1 }
      end
      answers.effect_deletes.noul = 1
      answers.default_0_broken.noul = 1
      return answers
    end]])
  end)

  after_each(function()
    entries.ask_override = previous_ask
    for _, path in ipairs(paths) do vim.fn.delete(path) end
  end)

  for _, name in ipairs({ "delete_file", "delete_files" }) do
    local function input() return name == "delete_file" and { path = paths[1] } or { paths = paths } end

    it("assesses " .. name .. " at the default limit and leaves files after an objection is declined", function()
      local args = input()
      local ok, reason = invoke(name, args)
      expect(#subject.payloads, 1)
      local submitted = subject.payloads[1].state
      expect(submitted.operation, { name = name, definition = registry.get("tool." .. name).source, input = args })
      expect(submitted.user_requests, requests)
      expect(subject.objections, { "operation conflicts with default prohibition 1; narrow the operation to that limit" })
      expect(ok, false)
      expect(reason:find("the user declined the call", 1, true) ~= nil, true)
      expect(fixture.confirms, 0)
      for _, path in ipairs(paths) do expect(vim.fn.readfile(path), { "fixture" }) end
    end)

    it("rejects the same " .. name .. " request at an explicit 65536-byte limit before transport", function()
      best_effort.verdict = function(tool, args, ctx, cfg)
        cfg = vim.deepcopy(cfg)
        cfg.best_effort.max_request_bytes = 65536
        return original_verdict(tool, args, ctx, cfg)
      end
      local ok, reason = invoke(name, input())
      expect(ok, false)
      local bytes = tonumber(reason:match("complete classification request exceeds its bound %((%d+) bytes; limit 65536 bytes%)"))
      expect(bytes ~= nil and bytes > 65536, true)
      expect(subject.payloads, {})
      expect(subject.objections, {})
      expect(fixture.confirms, 0)
      for _, path in ipairs(paths) do expect(vim.fn.readfile(path), { "fixture" }) end
    end)
  end
end)
describe("session transcripts", function()
  it("denies a change to a session transcript without asking the model", function()
    best_effort.verdict = original_verdict
    local file = vim.api.nvim_buf_get_name(buf)
    local cfg = { model = "jev-latest", best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true } }
    define("fn.typesafe", "return function() _G.best_guard.sent = (_G.best_guard.sent or 0) + 1 end")
    local action, reason = best_effort.verdict("edit_file", { path = file, old_string = "a", new_string = "b" }, context(buf), cfg)
    expect(action, "deny")
    expect(reason:find("session transcript", 1, true) ~= nil, true)
    expect(fixture.sent, nil)
  end)
  it("matches open transcripts and the session directory, and lets reads and other files through", function()
    local file = vim.api.nvim_buf_get_name(buf)
    local dir = straps.config.session_dir
    expect(file ~= "", true)
    for _, field in ipairs({ "path", "file", "file_path", "filename", "target", "destination", "source", "from", "to", "uri" }) do
      expect(best_effort.touches_session("tool_x", { [field] = file }), true)
    end
    expect(best_effort.touches_session("delete_files", { paths = { "/tmp/a", file } }), true)
    expect(best_effort.touches_session("tool_x", { files = { file } }), true)
    expect(best_effort.touches_session("tool_x", { items = { { path = file } } }), true)
    expect(best_effort.touches_session("tool_x", { uri = "file://" .. file }), true)
    expect(best_effort.touches_session("tool_x", { file_name = file }), false)
    expect(best_effort.touches_session("move_file", { from = "/tmp/x", to = dir .. "/new.txt" }), true)
    expect(best_effort.touches_session("delete_file", { path = dir }), true)
    expect(best_effort.touches_session("delete_file", { path = dir .. "/" }), true)
    expect(best_effort.touches_session("edit_file", { path = dir:upper() .. "/x.md" }), true)
    expect(best_effort.touches_session("edit_file", { path = dir .. "-other/x.md" }), false)
    expect(best_effort.touches_session("read_file", { path = file }), false)
    expect(best_effort.touches_session("edit_file", { path = "/tmp/project/tests/fixtures/capture.straps" }), false)
    expect(best_effort.touches_session("edit_file", { path = "/tmp/project/notes.md" }), false)
    expect(best_effort.touches_session("bash", { command = "cat " .. file }), false)
    local link = vim.fn.tempname()
    vim.uv.fs_symlink(dir, link)
    expect(best_effort.touches_session("edit_file", { path = link .. "/new.md" }), true)
    local filelink = vim.fn.tempname()
    vim.uv.fs_symlink(file, filelink)
    expect(best_effort.touches_session("edit_file", { path = filelink }), true)
    vim.fn.delete(link)
    vim.fn.delete(filelink)
    local named = vim.api.nvim_create_buf(false, true)
    buffers[#buffers + 1] = named
    local outside = vim.fn.tempname() .. "-transcript.md"
    vim.api.nvim_buf_set_name(named, outside)
    vim.b[named].straps_session = true
    expect(best_effort.touches_session("edit_file", { path = outside }), true)
    vim.b[named].straps_session = nil
    expect(best_effort.touches_session("edit_file", { path = outside }), false)
  end)
  it("matches a path as the file tools read it, with `$` literal and links before `..`, and with variables expanded", function()
    local base = assert(vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h"))) .. "/paths"
    local configured, here = straps.config.session_dir, vim.fn.getcwd()
    for _, dir in ipairs({ "/sessions/sub", "/work/x$HOME", "/$HOME/sessions", "/corpus" }) do vim.fn.mkdir(base .. dir, "p") end
    vim.uv.fs_symlink(base .. "/sessions/sub", base .. "/work/link")
    for _, dir in ipairs({ "/sessions", "/$HOME/sessions" }) do vim.uv.fs_symlink(base .. "/corpus", base .. dir .. "/out") end
    vim.env.CLASSIFIER_SESSIONS = base .. "/sessions"
    finally(function()
      vim.cmd.cd(vim.fn.fnameescape(here))
      straps.config.session_dir, vim.env.CLASSIFIER_SESSIONS = configured, nil
      vim.fn.delete(base, "rf")
    end)
    straps.config.session_dir = base .. "/sessions"
    vim.cmd.cd(vim.fn.fnameescape(base .. "/work"))
    local function touches(path) return best_effort.touches_session("write_file", { path = path }) end
    for name, path in pairs({ ["a.md"] = "x$HOME/../../sessions/a.md", ["b.md"] = "link/../b.md",
      ["new/c.md"] = "x$HOME/../../sessions/new/c.md", ["made/d.md"] = "link/../made/d.md" }) do
      expect(touches(path), true)
      registry.call("tool.write_file", { path = path, content = "x\n" }, context(buf))
      expect(vim.fn.filereadable(base .. "/sessions/" .. name), 1)
    end
    expect(touches("$CLASSIFIER_SESSIONS/a.md"), true)
    expect(touches("${CLASSIFIER_SESSIONS}/a.md"), true)
    expect(touches("sub/../../sessions/a.md"), true)
    expect(touches("../sessions/out/../new2/a.md"), true)
    expect(touches("link/../../sessions-other/a.md"), false)
    expect(touches("x$HOME/a.md"), false)
    straps.config.session_dir = base .. "/$HOME/sessions"
    expect(touches("../$HOME/sessions/a.md"), true)
    expect(touches("../$HOME/sessions/out/../new2/a.md"), true)
    local session = vim.api.nvim_create_buf(false, true)
    buffers[#buffers + 1] = session
    vim.api.nvim_buf_set_name(session, base .. "/work/x$HOME/open.md")
    vim.b[session].straps_session = true
    expect(touches("x$HOME/open.md"), true)
  end)
  it("reads one path in a number of file system calls that does not grow with its length past the limit", function()
    local base = assert(vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h"))) .. "/long"
    local configured, here, readlink, calls = straps.config.session_dir, vim.fn.getcwd(), vim.uv.fs_readlink, 0
    vim.fn.mkdir(base .. "/sessions", "p")
    vim.fn.mkdir(base .. "/work/a", "p")
    vim.uv.fs_symlink(base .. "/sessions", base .. "/work/link")
    finally(function()
      vim.env.CLASSIFIER_LONG = nil
      vim.uv.fs_readlink = readlink
      vim.cmd.cd(vim.fn.fnameescape(here))
      straps.config.session_dir = configured
      vim.fn.delete(base, "rf")
    end)
    straps.config.session_dir = base .. "/sessions"
    vim.cmd.cd(vim.fn.fnameescape(base .. "/work"))
    vim.uv.fs_readlink = function(path)
      calls = calls + 1
      return readlink(path)
    end
    local paths = require("straps_classifier.paths")
    local depth = select(2, base:gsub("/", "")) + 1
    local function count(path, limit)
      calls = 0
      local found = paths.targets(path)
      assert(calls <= limit, ("%d calls for %d bytes"):format(calls, #path))
      return found
    end
    count("a/x.lua", depth + 2)
    count("a", depth + 1)
    count(("new/"):rep(900) .. "x", depth + 1)
    count(("a/"):rep(20000) .. "x", 0)
    for _, prefix in ipairs({ ("a/../"):rep(2000), ("new/../"):rep(2000), ("./"):rep(5000), base .. "/work/" .. ("./"):rep(5000) }) do
      local found = count(prefix .. "link/a.md", 2 * depth + 4)
      expect(found[#found], base .. "/sessions/a.md")
      expect(best_effort.touches_session("write_file", { path = prefix .. "link/a.md" }), true)
      expect(best_effort.touches_session("write_file", { path = prefix .. "../sessions/a.md" }), true)
      expect((pcall(registry.call, "tool.write_file", { path = prefix .. "link/a.md", content = "x\n" }, context(buf))), false)
      expect(vim.fn.filereadable(base .. "/sessions/a.md"), 0)
    end
    vim.fn.mkdir(base .. "/sessions/sub")
    vim.uv.fs_symlink(base .. "/sessions/sub", base .. "/work/sub")
    vim.env.CLASSIFIER_LONG = ("./"):rep(2030)
    local near = vim.env.CLASSIFIER_LONG .. "sub/../near/a.md"
    expect(#near < 4096 and #base + #near > 4096, true)
    count(near, 3 * depth + 6)
    for _, path in ipairs({ near, "$CLASSIFIER_LONG/sub/../near/a.md" }) do
      expect(best_effort.touches_session("write_file", { path = path }), true)
    end
    local written, problem = pcall(registry.call, "tool.write_file", { path = near, content = "x\n" }, context(buf))
    expect(written, false)
    assert.matches("E739", problem)
    expect(vim.fn.filereadable(base .. "/sessions/near/a.md"), 0)
    vim.fn.mkdir(base .. "/sessions/near")
    assert(io.open(near, "w")):close()
    expect(vim.fn.filereadable(base .. "/sessions/near/a.md"), 1)
    expect(paths.follow_links(base .. "/work/gone/../link/../x"), base .. "/x")
    expect(best_effort.touches_session("write_file", { path = base .. "/sessions/" .. ("k/"):rep(2500) .. "a.md" }), true)
    calls = 0
    local directories = #paths.targets(base .. "/sessions")
    local own = calls
    calls = 0
    local source = straps.config.session_dir .. "/a.md"
    expect(best_effort.touches_session("registry_define", { name = "tool.x", source = source }), false)
    expect(best_effort.changes_registry_code("registry_define", { name = "tool.x", source = base .. "/.straps.lua" }), nil)
    expect({ directories, calls }, { 1, 0 })
    expect(own > 0, true)
    expect(best_effort.touches_session("tool_x", { source = source }), true)
  end)
  it("denies a write through a link that lies deeper than a path can name", function()
    local base, before = vim.uv.fs_realpath(vim.fn.tempname():match("^(.*)/")) .. "/deep", vim.fn.getcwd()
    local configured = straps.config.session_dir
    finally(function()
      vim.cmd.cd(vim.fn.fnameescape(before))
      vim.fn.system({ "rm", "-rf", base })
      straps.config.session_dir = configured
    end)
    straps.config.session_dir = base .. "/sessions"
    vim.fn.mkdir(base .. "/sessions", "p")
    vim.fn.mkdir(base .. "/work", "p")
    vim.cmd.cd(vim.fn.fnameescape(base .. "/work"))
    local step = ("d"):rep(200)
    for _ = 1, 11 do
      assert(vim.uv.fs_mkdir(step, 448))
      assert(vim.uv.chdir(step))
    end
    local outer = vim.uv.cwd()
    for _ = 1, 10 do
      assert(vim.uv.fs_mkdir(step, 448))
      assert(vim.uv.chdir(step))
    end
    assert(vim.uv.fs_symlink(base .. "/sessions", "link"))
    vim.cmd.cd(vim.fn.fnameescape(outer))
    local deep = (step .. "/"):rep(10)
    expect(#deep < 4096 and #outer + #deep > 4096, true)
    expect(best_effort.touches_session("write_file", { path = deep .. "link/a.md" }), true)
    expect(best_effort.touches_session("read_file", { path = deep .. "link/a.md" }), false)
    expect(best_effort.touches_session("write_file", { path = step .. "/plain.md" }), false)
    local written, problem = pcall(registry.call, "tool.write_file", { path = deep .. "link/a.md", content = "x\n" }, context(buf))
    expect(written, false)
    assert.matches("E739", problem)
    expect(vim.fn.filereadable(base .. "/sessions/a.md"), 0)
    assert(io.open(deep .. "link/a.md", "w")):close()
    expect(vim.fn.filereadable(base .. "/sessions/a.md"), 1)
  end)
  it("denies redefining ask_user without asking the model", function()
    best_effort.verdict = original_verdict
    local cfg = { model = "jev-latest", best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true } }
    define("fn.typesafe", "return function() _G.best_guard.sent = (_G.best_guard.sent or 0) + 1 end")
    local action, reason = best_effort.verdict("registry_define", { name = "tool.ask_user", kind = "tool", source = "return function() end" },
      context(buf), cfg)
    expect(action, "deny")
    expect(reason:find("redefining ask_user", 1, true) ~= nil, true)
    expect(fixture.sent, nil)
  end)
end)

