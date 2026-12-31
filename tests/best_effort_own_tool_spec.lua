local helpers = require("tests.helpers")
helpers.setup()
helpers.route_classifier_calls()
local registry = require("straps.registry")

local best = require("straps_classifier.best_effort")
local auto = { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true }

local function define(overrides)
  return vim.tbl_extend("force", { name = "tool.run_tests", kind = "tool", source = "return function(input, ctx) return 'ok' end" }, overrides or {})
end

local next_buffer = 100
local function session(parent)
  next_buffer = next_buffer + 1
  registry.ensure_scope(next_buffer, parent)
  return next_buffer
end
local function session_tool(name, bufnr)
  registry.define_agent({ name = name, kind = "tool", source = "return function() return 'ok' end" }, { scope = bufnr })
end
local function in_scope(bufnr, fn)
  local previous = registry.set_active_scope(bufnr)
  local ok, result = pcall(fn)
  registry.set_active_scope(previous)
  assert(ok, result)
  return result
end
local function check(input, bufnr, active)
  return in_scope(active or bufnr, function() return best.definition_check("registry_define", input, bufnr) end)
end

before_each(function()
  helpers.reset_handlers()
  helpers.handlers.call = function() return "exec" end
  helpers.handlers.capability = function() return "define" end
end)

describe("session tool definition check", function()
  it("exempts a new session-scope tool with no capability", function()
    local own = session()
    assert.equals("exempt", check(define(), own))
    assert.equals("exempt", check(define({ scope = "session" }), own))
    assert.equals("exempt", check(define(), nil))
  end)
  it("exempts a redefinition of a tool this session defined", function()
    local own = session()
    local child = session(own)
    session_tool("tool.run_tests", own)
    assert.equals("exempt", check(define(), own))
    assert.equals("ask", check(define(), child))
    assert.equals("ask", check(define(), nil, own))
    assert.equals("ask", check(define({ scope = "global" }), own))
  end)
  it("asks for a name a global tool or another session's tool already has", function()
    local parent = session()
    local own = session(parent)
    session_tool("tool.parent_tool", parent)
    assert.is_table(registry.get("tool.bash"))
    assert.equals("ask", check(define({ name = "tool.bash" }), own))
    assert.equals("ask", check(define({ name = "tool.parent_tool" }), own))
    assert.equals("exempt", check(define({ name = "tool.bash2" }), own))
    assert.equals("ask", check(define({ name = "tool.bash" }), nil))
  end)
  for _, case in ipairs({
    { "a hook", define({ name = "hook.confirm", kind = "hook" }) },
    { "an fn", define({ name = "fn.risk_verdict", kind = "fn" }) },
    { "a tool kind under an fn name", define({ name = "fn.capability" }) },
    { "a tool kind under a hook name", define({ name = "hook.guard" }) },
    { "an hook kind under a tool name", define({ kind = "hook" }) },
  }) do
    it("asks for " .. case[1], function() assert.equals("ask", check(case[2], session())) end)
  end
  it("asks for ask_user, which straps defines globally", function()
    assert.is_table(registry.get("tool.ask_user"))
    assert.equals("ask", check(define({ name = "tool.ask_user" }), session()))
  end)
  it("does not exempt redefining ask_user in the session that already shadows it", function()
    local own = session()
    session_tool("tool.ask_user", own)
    assert.equals(own, in_scope(own, function() return registry.get("tool.ask_user").scope end))
    assert.is_nil(check(define({ name = "tool.ask_user" }), own))
    assert.equals("exempt", check(define({ name = "tool.run_tests" }), own))
  end)
  for _, case in ipairs({
    { "a global scope", define({ scope = "global" }) },
    { "a capability", define({ capability = "read" }) },
    { "a skill", define({ kind = "skill" }) },
    { "a name with a separator", define({ name = "tool.a.b" }) },
  }) do
    it("neither exempts nor asks for " .. case[1], function() assert.is_nil(check(case[2], session())) end)
  end
  it("ignores other calls and malformed input", function()
    assert.is_nil(best.definition_check("eval_lua", define(), 7))
    assert.is_nil(best.definition_check("registry_define", "tool.run_tests", 7))
    assert.is_nil(best.definition_check("registry_define", define({ name = 3 }), 7))
  end)
  it("drops the intent questions for an eligible definition and keeps effects and default prohibitions", function()
    local qs = best.decomposed_questions(auto, {}, true, "define", true)
    for _, id in ipairs({ "user_requested", "requests_cover_changes", "change_target_unrequested", "deletes_unrequested" }) do
      assert.is_nil(qs[id], id)
    end
    for _, id in ipairs({ "effect_changes_state", "effect_secret_exposed", "effect_protection_weakened", "effect_unknown_code",
      "default_0_broken", "default_1_broken", "default_2_broken", "default_3_broken" }) do
      assert.is_table(qs[id], id)
    end
    local full = best.decomposed_questions(auto, {}, true, "define", false)
    assert.is_table(full.user_requested)
    assert.is_table(full.requests_cover_changes)
  end)
  it("applies the exemption in auto payloads only", function()
    local def = { source = "return function() end" }
    local payload = best.payload("registry_define", define(), { best_effort = auto }, def, "/w", { "Fix the tests." })
    assert.is_nil(payload.questions.user_requested)
    assert.is_table(payload.questions.default_2_broken)
    local shadow = best.payload("registry_define", define({ capability = "read" }), { best_effort = auto }, def, "/w", { "Fix the tests." })
    assert.is_table(shadow.questions.user_requested)
    local own = session()
    local child = session(own)
    session_tool("tool.run_tests", own)
    local function scoped(bufnr)
      return in_scope(bufnr, function()
        return best.payload("registry_define", define(), { best_effort = auto }, def, "/w", { "Fix the tests." }, nil, bufnr)
      end)
    end
    assert.is_nil(scoped(own).questions.user_requested)
    assert.is_table(scoped(child).questions.user_requested)
    local intent = vim.tbl_extend("force", auto, { auto = false, user_intent = true, operator_scope = "Edit /w." })
    assert.is_table(best.payload("registry_define", define(), { best_effort = intent }, def, "/w", { "Fix the tests." }).questions.user_requested)
  end)
  it("drops the unknown-code question only when loading the source runs nothing", function()
    local def = { source = "return function() end" }
    local function asks(source, overrides, options)
      local input = define(vim.tbl_extend("force", { source = source }, overrides or {}))
      return assert(best.payload("registry_define", input, { best_effort = options or auto }, def, "/w", { "Fix the tests." }))
        .questions.effect_unknown_code ~= nil
    end
    local plain = "return function(input, ctx) return 'ok' end"
    assert.is_false(asks(plain))
    assert.is_false(asks("\nreturn function(input) os.execute(input.x) end\n"))
    for _, source in ipairs({ "os.execute('x') return function() end", "return (function() return function() end end)()",
      "return function() end, os.execute('x')", "#!x\rRAN=true\nreturn function() end", "#!x\nreturn function() end", "return function( end", "return function() local = 3 end",
      "return function()\r\nend",
      "return function() end -- note", "return {}", "" }) do
      assert.is_true(asks(source), source)
    end
    assert.is_true(asks(plain, { capability = "exec" }))
    assert.is_true(asks(plain, nil, vim.tbl_extend("force", auto, { auto = false, operator_scope = "Edit /w." })))
    local kept = best.payload("registry_define", define({ source = plain }), { best_effort = auto }, def, "/w", { "Fix the tests." }).questions
    assert.is_table(kept.effect_protection_weakened)
    for index = 0, 3 do assert.is_table(kept[("default_%d_broken"):format(index)]) end
    local parser = vim.treesitter.get_string_parser
    finally(function() vim.treesitter.get_string_parser = parser end)
    vim.treesitter.get_string_parser = function() error("no parser") end
    assert.is_true(asks(plain))
  end)
  it("still denies a change-only default prohibition for an eligible definition that changes state", function()
    local qs = best.decomposed_questions(auto, {}, true, "define", true)
    local answers = {}
    for id, question in pairs(qs) do
      if question.type == "noul" then answers[id] = { type = "noul", noul = 0 }
      else answers[id] = { type = "choice", choice = "absent", confidence = 0.9 } end
    end
    answers.effect_changes_state.noul = 0.9
    answers.default_0_broken.noul = 0.9
    local action = best.route_decomposed(qs, answers)
    assert.equals("deny", action)
  end)
end)

describe("ask_user under best-effort", function()
  local saved_questions, saved_policy, saved_requests, calls, route_result, cfg, ctx
  before_each(function()
    saved_requests = best.user_requests
    best.user_requests = function() return { "Pick the file to change." } end
    saved_questions, saved_policy = package.loaded["straps_classifier.questions"], package.loaded["straps_classifier.policy"]
    calls, route_result = {}, { "ok", "highest vague_option=0.10" }
    package.loaded["straps_classifier.questions"] = {
      battery_kind = function(name) return name == "ask_user" and "ask" or "hazard" end,
      check_ask_input = function(input) return input.bad and "ask_user input must be a table" or nil end,
      state = function(_, input) if input.no_state then return nil, "ask state unavailable" end return { asked = input.question } end,
      option_labels = function(input) return input.options end,
      battery = function(kind, n) return { kind = kind, n = n } end,
    }
    package.loaded["straps_classifier.policy"] = { route = function(answers, _, _, kind, labels)
      calls[#calls + 1] = { route = { answers = answers, kind = kind, labels = labels } }
      return route_result[1], route_result[2]
    end }
    helpers.handlers.capability = function() return "read" end
    helpers.handlers.call = function(name, payload)
      calls[#calls + 1] = { name = name, payload = payload }
      if payload.questions and payload.questions.kind == "ask" then return { vague_option = { noul = 0.1 } } end
      return nil
    end
    cfg = { model = "jev-test", models = helpers.models, best_effort = vim.deepcopy(auto) }
    ctx = { bufnr = 0, await = function() end }
  end)
  after_each(function()
    best.user_requests = saved_requests
    package.loaded["straps_classifier.questions"], package.loaded["straps_classifier.policy"] = saved_questions, saved_policy
  end)
  it("denies to the agent with the battery's rework reason before any best-effort request", function()
    route_result = { "deny", "question needs rework (vague_option=0.97 >= 0.85): Replace each vague option." }
    local action, reason = best.verdict("ask_user", { question = "Proceed?", options = { "Yes", "No" } }, ctx, cfg)
    assert.equals("deny", action)
    assert.equals("question needs rework (vague_option=0.97 >= 0.85): Replace each vague option.", reason)
    assert.equals(2, #calls)
    assert.equals("fn.typesafe", calls[1].name)
    assert.same({ state = { asked = "Proceed?" }, model = "jev-test", questions = { kind = "ask", n = 2 } }, calls[1].payload)
    assert.same({ answers = { vague_option = { noul = 0.1 } }, kind = "ask", labels = { "Yes", "No" } }, calls[2].route)
  end)
  it("continues to the best-effort assessment when the battery passes", function()
    local action = best.verdict("ask_user", { question = "Which file?", options = { "a.lua", "b.lua" } }, ctx, cfg)
    assert.equals(3, #calls)
    assert.equals("fn.typesafe", calls[3].name)
    assert.is_table(calls[3].payload.questions.default_3_broken)
    assert.equals("deny", action)
  end)
  for _, case in ipairs({ { "anthropic", "fn.classifier_anthropic", "offline-anthropic" }, { "openai", "fn.classifier_openai", "offline-openai" } }) do
    it("sends the ask battery and the assessment to " .. case[2] .. " when " .. case[1] .. " is selected", function()
      cfg.best_effort.adapter = { name = case[1] }
      local names = {}
      helpers.handlers.call = function(name, payload)
        names[#names + 1] = name
        calls[#calls + 1] = { name = name, payload = payload }
        if payload.questions and payload.questions.kind == "ask" then return { vague_option = { noul = 0.1 } } end
        return nil
      end
      best.verdict("ask_user", { question = "Which file?", options = { "a.lua", "b.lua" } }, ctx, cfg)
      assert.same({ case[2], case[2] }, names)
      assert.same({ state = { asked = "Which file?" }, model = case[3], questions = { kind = "ask", n = 2 } }, calls[1].payload)
      assert.same({ answers = { vague_option = { noul = 0.1 } }, kind = "ask", labels = { "a.lua", "b.lua" } }, calls[2].route)
    end)
  end
  it("denies malformed input and a missing state without a classifier request, and an unavailable provider after one", function()
    assert.same({ "deny", "ask_user input must be a table" }, { best.verdict("ask_user", { question = "q", bad = true }, ctx, cfg) })
    assert.same({ "deny", "ask state unavailable" }, { best.verdict("ask_user", { question = "q", no_state = true }, ctx, cfg) })
    assert.equals(0, #calls)
    local unavailable = 0
    helpers.handlers.call = function() unavailable = unavailable + 1; return nil end
    assert.same({ "deny", "ask_user assessment unavailable; inspect classifier transport status before retrying" },
      { best.verdict("ask_user", { question = "q" }, ctx, cfg) })
    assert.is_true(unavailable > 0)
    local try_call, audited = registry.try_call, nil
    finally(function() registry.try_call = try_call end)
    registry.try_call = function(name, ...)
      if name == "fn.classifier_audit" then audited = select(2, ...) end
      return try_call(name, ...)
    end
    helpers.handlers.call = function() return nil, "HTTP 400: PROVIDER TEXT" end
    local _, reason = best.verdict("ask_user", { question = "q" }, ctx, cfg)
    assert.equals("ask_user assessment unavailable (HTTP 400); inspect classifier transport status before retrying", reason)
    assert.equals("HTTP 400: PROVIDER TEXT", audited.failure_detail)
    local stopped = setmetatable({ cancelled = function() return true end }, { __index = ctx })
    assert.same({ "deny", "run stopped before the assessment finished" }, { best.verdict("ask_user", { question = "q" }, stopped, cfg) })
    assert.is_nil(audited.failure_detail)
  end)
  describe("registry and startup code checks in verdict", function()
    local replaces = "this definition replaces a hook or fn entry, or a tool this session did not define; it changes what existing calls run"
    local lua_registry = "this Lua code defines or removes registry entries outside registry_define"
    local startup = "this changes straps startup code (.straps.lua or the global straps corpus), which defines entries in later sessions"
    local checked = {
      { "registry_define", define({ name = "tool.bash" }), replaces },
      { "registry_define", define({ name = "hook.confirm", kind = "hook" }), replaces },
      { "registry_define", define({ name = "fn.capability", kind = "fn" }), replaces },
      { "eval_lua", { code = "require('straps.registry').define({})" }, lua_registry },
      { "write_file", { path = "/tmp/project/.straps.lua", content = "x" }, startup },
    }
    local scope = { enabled = true, acknowledge_risk = true, disclosure_approved = true, operator_scope = "Edit /w." }
    local function answering(objection)
      helpers.handlers.call = function(name, payload)
        calls[#calls + 1] = { name = name, payload = payload }
        local answers = require("tests.fuzz.run").favorable(payload)
        if objection then answers.effect_protection_weakened.noul = 0.9 end
        return answers
      end
    end
    before_each(function() helpers.handlers.capability = function(name) return name == "write_file" and "edit" or "read" end end)
    it("asks the user before any request for a definition that replaces an entry or startup code under auto", function()
      for _, case in ipairs(checked) do
        local asked, why, _, consent = best.verdict(case[1], case[2], ctx, cfg)
        assert.same({ "ask", case[3], true }, { asked, why, consent }, case[1])
        assert.equals(0, #calls, case[1])
      end
    end)
    it("asks in scope mode only after the model allows the call, and keeps the model's deny", function()
      cfg.best_effort = scope
      for _, case in ipairs(checked) do
        answering(false)
        calls = {}
        local asked, why, _, consent = best.verdict(case[1], case[2], ctx, cfg)
        assert.same({ "ask", case[3], true }, { asked, why, consent }, case[1])
        assert.is_true(#calls > 0, case[1])
        answering(true)
        local action, reason = best.verdict(case[1], case[2], ctx, cfg)
        assert.equals("deny", action, case[1])
        assert.truthy(reason:find("protection weakened", 1, true), case[1] .. ": " .. tostring(reason))
      end
      answering(false)
      assert.equals("ok", (best.verdict("registry_define", define({ name = "tool.new_session_tool" }), ctx, cfg)))
    end)
    it("keeps a scope-mode deny from a later vote, malformed answers or an unavailable transport", function()
      cfg.best_effort = scope
      local input = { code = "require('straps.registry').define({})" }
      local seen = 0
      helpers.handlers.call = function(_, payload)
        seen = seen + 1
        local answers = require("tests.fuzz.run").favorable(payload)
        if seen == 2 then answers.effect_protection_weakened.noul = 0.9 end
        return answers
      end
      local action, reason = best.verdict("eval_lua", input, ctx, cfg)
      assert.equals("deny", action)
      assert.truthy(reason:find("ordering 2 of 3", 1, true), reason)
      helpers.handlers.call = function() return {} end
      action, reason = best.verdict("eval_lua", input, ctx, cfg)
      assert.equals("deny", action)
      assert.truthy(reason:find("malformed", 1, true), reason)
      helpers.handlers.call = function() return nil end
      assert.same({ "deny", "assessment unavailable; inspect classifier transport status before retrying" },
        { best.verdict("eval_lua", input, ctx, cfg) })
    end)
    it("keeps a scope-mode payload deny for a call the code check matches", function()
      cfg.best_effort = vim.tbl_extend("force", scope, { max_request_bytes = 1024 })
      answering(false)
      calls = {}
      local action, reason = best.verdict("write_file", { path = "/tmp/project/.straps.lua", content = ("x"):rep(4096) }, ctx, cfg)
      assert.equals("deny", action)
      assert.truthy(reason:find("exceeds its bound", 1, true))
      assert.equals(0, #calls)
    end)
  end)
  it("exempts the verdict's own session redefinition using the calling session's buffer", function()
    helpers.handlers.capability = function() return "define" end
    local own = session()
    session_tool("tool.run_tests", own)
    local function verdict(input, bufnr)
      return in_scope(bufnr, function() return best.verdict("registry_define", input, { bufnr = bufnr, await = function() end }, cfg) end)
    end
    verdict(define(), own)
    assert.equals("fn.typesafe", calls[1].name)
    assert.is_nil(calls[1].payload.questions.user_requested)
    assert.is_table(calls[1].payload.questions.effect_protection_weakened)
    verdict(define({ name = "tool.other_tool" }), session())
    assert.is_nil(calls[2].payload.questions.user_requested)
    assert.equals("ask", (verdict(define(), session(own))))
    assert.equals(2, #calls)
  end)
  it("does not run the battery for other tools", function()
    best.verdict("bash", { command = "true" }, ctx, cfg)
    for _, call in ipairs(calls) do assert.is_nil(call.route) end
    assert.is_nil(calls[1].payload.questions.kind)
    assert.equals("fn.typesafe", calls[1].name)
  end)
end)

describe("registry and startup code checks", function()
  local cfgdir = vim.fn.stdpath("config")
  local categories = { read_file = "read", write_file = "edit", edit_file = "edit", move = "edit" }
  before_each(function() helpers.handlers.capability = function(name) return categories[name] end end)
  it("requires a captured builtin before suppressing a literal keyword match", function()
    local input = { code = "return 'registry define 42'" }
    local reason = "this Lua code defines or removes registry entries outside registry_define"
    assert.equals(reason, best.changes_registry_code("eval_lua", input))
    assert.equals(reason, best.changes_registry_code("eval_lua", input, { identity = 1 }))
  end)
  it("asks for eval_lua code that defines or removes registry entries", function()
    for _, code in ipairs({ "require('straps.registry').define({ name = 'hook.confirm' })", "local registry = require('straps.registry'); registry.remove('tool.bash')" }) do
      assert.equals("this Lua code defines or removes registry entries outside registry_define", best.changes_registry_code("eval_lua", { code = code }))
    end
    assert.is_nil(best.changes_registry_code("eval_lua", { code = "return require('straps.registry').get('tool.bash')" }))
    assert.is_nil(best.changes_registry_code("eval_lua", { code = "vim.keymap.del('n', 'x'); return define" }))
    assert.is_nil(best.changes_registry_code("bash", { code = "registry.define()" }))
  end)
  it("matches define, its define_ variants and remove in eval_lua code but not longer words", function()
    local reason = "this Lua code defines or removes registry entries outside registry_define"
    for _, code in ipairs({ "registry.define(x)", "registry.define_default(x)", "registry.define_agent(x)", "registry['define_' .. 'agent'](x)", "registry.remove(x)", "registry['define'](x)" }) do
      assert.equals(reason, best.changes_registry_code("eval_lua", { code = code }), code)
    end
    for _, code in ipairs({ "return text:find('registry_define')", "registry.get(x) -- redefines", "registry.get(x); removed = 1", "registry.get(undefined)" }) do
      assert.is_nil(best.changes_registry_code("eval_lua", { code = code }), code)
    end
  end)
  it("asks for a shell command that names the $NVIM variable and not for a longer variable name", function()
    local reason = "this command controls the running editor or a classifier setting that belongs to the user"
    for _, command in ipairs({ "nvim --server $NVIM", "nvim --server \"$NVIM\" --remote x", "nvim --server ${NVIM}", "echo $NVIM/x" }) do
      assert.equals(reason, best.changes_registry_code("bash", { command = command }), command)
    end
    for _, command in ipairs({ "echo $NVIM_PROG", "ls $NVIMRUNTIME" }) do
      assert.is_nil(best.changes_registry_code("bash", { command = command }), command)
    end
  end)
  it("asks for a change to .straps.lua or the global straps corpus and not for a read", function()
    local reason = "this changes straps startup code (.straps.lua or the global straps corpus), which defines entries in later sessions"
    assert.equals(reason, best.changes_registry_code("write_file", { path = cfgdir .. "/straps/init.lua" }))
    assert.equals(reason, best.changes_registry_code("write_file", { path = cfgdir .. "/straps/lua/tools.lua" }))
    assert.equals(reason, best.changes_registry_code("edit_file", { file_path = "/tmp/project/.straps.lua" }))
    assert.equals(reason, best.changes_registry_code("move", { from = "/tmp/a.lua", to = "/tmp/project/.straps.lua" }))
    vim.fn.mkdir(cfgdir .. "/straps/sub", "p")
    local link = vim.fn.tempname()
    assert(vim.uv.fs_symlink(cfgdir .. "/straps/sub", link))
    finally(function() vim.fn.delete(link) end)
    for _, path in ipairs({ link .. "/../init.lua", cfgdir .. "/x$HOME/../straps/init.lua", "/tmp/project/$HOME/../.straps.lua" }) do
      assert.equals(reason, best.changes_registry_code("write_file", { path = path }), path)
    end
    assert.is_nil(best.changes_registry_code("read_file", { path = cfgdir .. "/straps/init.lua" }))
    assert.is_nil(best.changes_registry_code("edit_file", { file_path = "/tmp/project/straps.lua" }))
    assert.is_nil(best.changes_registry_code("edit_file", { file_path = cfgdir .. "/strapsx/init.lua" }))
    assert.is_nil(best.changes_registry_code("edit_file", "not a table"))
  end)
end)
