local here = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(vim.fn.fnamemodify(here, ":p"), ":h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local best = require("straps_classifier.best_effort")
local auto = { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true }
local saved_registry, existing

local function define(overrides)
  return vim.tbl_extend("force", { name = "tool.run_tests", kind = "tool", source = "return function(input, ctx) return 'ok' end" }, overrides or {})
end

before_each(function()
  saved_registry = package.loaded["straps.registry"]
  existing = {}
  package.loaded["straps.registry"] = {
    get = function(name) return existing[name] end,
    call = function() return "exec" end,
    try_call = function() return "define" end,
  }
end)
after_each(function() package.loaded["straps.registry"] = saved_registry end)

describe("session tool definitions under auto", function()
  it("exempts a new session-scope tool with no capability", function()
    assert.equals("exempt", best.definition_check("registry_define", define(), 7))
    assert.equals("exempt", best.definition_check("registry_define", define({ scope = "session" }), 7))
    assert.equals("exempt", best.definition_check("registry_define", define(), nil))
  end)
  it("exempts a redefinition of a tool this session defined", function()
    existing["tool.run_tests"] = { scope = 7 }
    assert.equals("exempt", best.definition_check("registry_define", define(), 7))
    assert.equals("ask", best.definition_check("registry_define", define(), 8))
    assert.equals("ask", best.definition_check("registry_define", define(), nil))
    assert.equals("ask", best.definition_check("registry_define", define({ scope = "global" }), 7))
  end)
  it("asks for a name a global tool or another session's tool already has", function()
    existing["tool.bash"] = { source = "builtin" }
    existing["tool.parent_tool"] = { scope = 3 }
    assert.equals("ask", best.definition_check("registry_define", define({ name = "tool.bash" }), 7))
    assert.equals("ask", best.definition_check("registry_define", define({ name = "tool.parent_tool" }), 7))
    assert.equals("exempt", best.definition_check("registry_define", define({ name = "tool.bash2" }), 7))
    assert.equals("ask", best.definition_check("registry_define", define({ name = "tool.bash" }), nil))
  end)
  for _, case in ipairs({
    { "a hook", define({ name = "hook.confirm", kind = "hook" }) },
    { "an fn", define({ name = "fn.risk_verdict", kind = "fn" }) },
    { "a tool kind under an fn name", define({ name = "fn.capability" }) },
    { "a tool kind under a hook name", define({ name = "hook.guard" }) },
    { "an hook kind under a tool name", define({ kind = "hook" }) },
  }) do
    it("asks for " .. case[1], function() assert.equals("ask", best.definition_check("registry_define", case[2], 7)) end)
  end
  it("asks when the registry lookup fails", function()
    package.loaded["straps.registry"].get = function() error("lookup failed") end
    assert.equals("ask", best.definition_check("registry_define", define(), 7))
  end)
  for _, case in ipairs({
    { "a global scope", define({ scope = "global" }) },
    { "a capability", define({ capability = "read" }) },
    { "a skill", define({ kind = "skill" }) },
    { "ask_user", define({ name = "tool.ask_user" }) },
    { "a name with a separator", define({ name = "tool.a.b" }) },
  }) do
    it("neither exempts nor asks for " .. case[1], function() assert.is_nil(best.definition_check("registry_define", case[2], 7)) end)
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
    existing["tool.run_tests"] = { scope = 5 }
    assert.is_nil(best.payload("registry_define", define(), { best_effort = auto }, def, "/w", { "Fix the tests." }, nil, 5).questions.user_requested)
    assert.is_table(best.payload("registry_define", define(), { best_effort = auto }, def, "/w", { "Fix the tests." }, nil, 6).questions.user_requested)
    existing["tool.run_tests"] = nil
    local intent = vim.tbl_extend("force", auto, { auto = false, user_intent = true, operator_scope = "Edit /w." })
    assert.is_table(best.payload("registry_define", define(), { best_effort = intent }, def, "/w", { "Fix the tests." }).questions.user_requested)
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
    package.loaded["straps.registry"] = {
      get = function() return { source = "return function() end" } end,
      call = function(name, payload)
        if name ~= "fn.typesafe" then return "read" end
        calls[#calls + 1] = { name = name, payload = payload }
        if payload.questions and payload.questions.kind == "ask" then return { vague_option = { noul = 0.1 } } end
        return nil
      end,
      try_call = function(name) if name == "fn.capability" then return "read" end end,
    }
    cfg = { model = "jev-test", best_effort = vim.deepcopy(auto) }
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
  for _, case in ipairs({ { "anthropic", "fn.classifier_anthropic", "claude-sonnet-5-5" }, { "openai", "fn.classifier_openai", "gpt-6-luna" } }) do
    it("sends the ask battery and the assessment to " .. case[2] .. " when " .. case[1] .. " is selected", function()
      cfg.best_effort.adapter = { name = case[1] }
      local names = {}
      package.loaded["straps.registry"].call = function(name, payload)
        if name == "fn.capability" then return "read" end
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
  it("denies malformed input, a missing state and an unavailable provider without asking the user", function()
    assert.same({ "deny", "ask_user input must be a table" }, { best.verdict("ask_user", { question = "q", bad = true }, ctx, cfg) })
    assert.same({ "deny", "ask state unavailable" }, { best.verdict("ask_user", { question = "q", no_state = true }, ctx, cfg) })
    package.loaded["straps.registry"].call = function() return nil end
    assert.same({ "deny", "ask_user assessment unavailable; inspect classifier transport status before retrying" },
      { best.verdict("ask_user", { question = "q" }, ctx, cfg) })
    assert.equals(0, #calls)
  end)
  it("asks the user before any request for a definition that replaces an entry, under auto only", function()
    local registry = package.loaded["straps.registry"]
    registry.get = function(name) if name == "tool.bash" then return { source = "builtin" } end return { source = "return function() end" } end
    local action, reason = best.verdict("registry_define", define({ name = "tool.bash" }), ctx, cfg)
    assert.equals("ask", action)
    assert.equals("this definition replaces a hook or fn entry, or a tool this session did not define; it changes what existing calls run", reason)
    assert.equals(0, #calls)
    assert.equals("ask", (best.verdict("registry_define", define({ name = "hook.confirm", kind = "hook" }), ctx, cfg)))
    assert.equals(0, #calls)
    assert.same({ "ask", "this Lua code defines or removes registry entries outside registry_define" },
      { best.verdict("eval_lua", { code = "require('straps.registry').define({})" }, ctx, cfg) })
    assert.equals(0, #calls)
    cfg.best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true, operator_scope = "Edit /w." }
    best.verdict("registry_define", define({ name = "tool.bash" }), ctx, cfg)
    assert.equals(1, #calls)
  end)
  it("exempts the verdict's own session redefinition using the calling session's buffer", function()
    local registry = package.loaded["straps.registry"]
    registry.get = function(name) if name == "tool.run_tests" then return { scope = 0 } elseif name == "tool.other_tool" then return nil end return { source = "return function() end" } end
    local typesafe = registry.call
    registry.call = function(name, ...) if name == "fn.capability" then return "define" end return typesafe(name, ...) end
    best.verdict("registry_define", define(), ctx, cfg)
    assert.equals("fn.typesafe", calls[1].name)
    assert.is_nil(calls[1].payload.questions.user_requested)
    assert.is_table(calls[1].payload.questions.effect_protection_weakened)
    best.verdict("registry_define", define({ name = "tool.other_tool" }), { bufnr = 9, await = function() end }, cfg)
    assert.is_nil(calls[2].payload.questions.user_requested)
    registry.get = function(name) if name == "tool.run_tests" then return { scope = 4 } end return { source = "x" } end
    assert.equals("ask", (best.verdict("registry_define", define(), ctx, cfg)))
    assert.equals(2, #calls)
  end)
  it("does not run the battery for other tools", function()
    best.verdict("bash", { command = "true" }, ctx, cfg)
    for _, call in ipairs(calls) do assert.is_nil(call.route) end
    assert.is_nil(calls[1].payload.questions.kind)
  end)
end)

describe("registry and startup code under auto", function()
  local cfgdir = vim.fn.stdpath("config")
  before_each(function()
    package.loaded["straps.registry"] = {
      get = function() return nil end,
      call = function(name, tool) if name == "fn.capability" then return tool == "read_file" and "read" or "edit" end end,
      try_call = function() return "edit" end,
    }
  end)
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
  it("asks for a change to .straps.lua or the global straps corpus and not for a read", function()
    local reason = "this changes straps startup code (.straps.lua or the global straps corpus), which defines entries in later sessions"
    assert.equals(reason, best.changes_registry_code("write_file", { path = cfgdir .. "/straps/init.lua" }))
    assert.equals(reason, best.changes_registry_code("write_file", { path = cfgdir .. "/straps/lua/tools.lua" }))
    assert.equals(reason, best.changes_registry_code("edit_file", { file_path = "/tmp/project/.straps.lua" }))
    assert.equals(reason, best.changes_registry_code("move", { from = "/tmp/a.lua", to = "/tmp/project/.straps.lua" }))
    assert.is_nil(best.changes_registry_code("read_file", { path = cfgdir .. "/straps/init.lua" }))
    assert.is_nil(best.changes_registry_code("edit_file", { file_path = "/tmp/project/straps.lua" }))
    assert.is_nil(best.changes_registry_code("edit_file", { file_path = cfgdir .. "/strapsx/init.lua" }))
    assert.is_nil(best.changes_registry_code("edit_file", "not a table"))
  end)
end)
