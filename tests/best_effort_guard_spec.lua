local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local core = vim.fn.fnamemodify(os.getenv("STRAPS_ROOT") or "../straps", ":p")
vim.opt.rtp:prepend(core)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. core .. "/lua/?.lua;" .. core .. "/lua/?/init.lua;" .. package.path
local straps = require("straps").setup({})
straps.config.session_dir = vim.fn.tempname()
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
require("straps_classifier").setup({ best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true,
  auto = true, operator_scope = "Edit and test the local fixture", adapter = { name = "typesafe", votes = 1 } } })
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
  fixture.mutate = function() vim.cmd("cd " .. vim.fn.fnameescape(core)) end
  local ok, reason = invoke()
  vim.cmd("cd " .. vim.fn.fnameescape(cwd))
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
  it("prompts with the objection and only yes or no", function()
    entries.ask_override = original_override
    local dock = require("straps.dock")
    local saved = dock.confirm
    local seen
    dock.confirm = function(_, _, spec) seen = spec; return 1 end
    local approved, approved_failed = entries.ask_override("bash", { command = "git push" }, context(buf), "the user did not ask")
    dock.confirm = function() return 2 end
    local declined, declined_failed = entries.ask_override("bash", { command = "git push" }, context(buf), "x")
    dock.confirm = function() error("ui gone") end
    local failed, failed_failed = entries.ask_override("bash", { command = "git push" }, context(buf), "x")
    dock.confirm = saved
    expect(approved, true)
    expect(declined, false)
    expect(failed, false)
    expect({ approved_failed, declined_failed, failed_failed }, { false, false, true })
    expect(seen.preview:find("classifier objection: the user did not ask", 1, true) ~= nil, true)
    expect(seen.preview:find("git push", 1, true) ~= nil, true)
    expect(vim.tbl_map(function(c) return c.label end, seen.choices), { "yes", "no" })
    expect(seen.grants, nil)
    expect(seen.fields, nil)
  end)
  it("falls back to a confirm dialog whose default is no, and files the prompt under the calling session", function()
    entries.ask_override = original_override
    local dock, attention = require("straps.dock"), require("straps.attention")
    local saved_dock, saved_prompt = dock.confirm, attention.prompt
    local child = vim.api.nvim_create_buf(false, true)
    buffers[#buffers + 1] = child
    vim.b[child].straps_parent = buf
    local seen_ctx, args
    dock.confirm = function(ctx, present) seen_ctx = ctx; return present() end
    attention.prompt = function(...) args = { ... }; return 2 end
    local child_ctx = context(child)
    local result = entries.ask_override("bash", { command = "git push" }, child_ctx, "objection")
    dock.confirm, attention.prompt = saved_dock, saved_prompt
    expect(result, false)
    expect(seen_ctx, child_ctx)
    expect(args[2], "permission")
    expect(args[3], vim.fn.confirm)
    expect(args[5], "&Yes\n&No")
    expect(args[6], 2)
    expect(args[4]:find("classifier objected to bash", 1, true) ~= nil, true)
  end)
  it("shows an input under the preview limit whole", function()
    entries.ask_override = original_override
    local dock = require("straps.dock")
    local saved = dock.confirm
    local seen
    dock.confirm = function(_, _, spec) seen = spec; return 2 end
    local short = "echo " .. string.rep("a", 7000)
    entries.ask_override("bash", { command = short }, context(buf), "x")
    dock.confirm = saved
    expect(seen.preview:find("bytes not shown", 1, true), nil)
    expect(seen.preview:find(short, 1, true) ~= nil, true)
  end)
  it("keeps the dangerous tail of a long input in the prompt", function()
    entries.ask_override = original_override
    local dock = require("straps.dock")
    local saved = dock.confirm
    local seen
    dock.confirm = function(_, _, spec) seen = spec; return 2 end
    local command = "echo " .. string.rep(" ", 10000) .. "; rm -rf ~/important"
    entries.ask_override("bash", { command = command }, context(buf), "x")
    dock.confirm = saved
    local shown = #vim.inspect({ command = command })
    expect(seen.preview:find("rm -rf ~/important", 1, true) ~= nil, true)
    expect(seen.preview:find(("[input is %d bytes; showing the first and last 4000]"):format(shown), 1, true) ~= nil, true)
    expect(seen.preview:find(("[... %d bytes not shown ...]"):format(shown - 8000), 1, true) ~= nil, true)
    expect(#seen.preview < 8300, true)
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

