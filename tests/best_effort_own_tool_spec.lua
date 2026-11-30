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
  it("accepts a new session-scope tool with no capability", function()
    assert.is_true(best.session_tool_definition("registry_define", define()))
    assert.is_true(best.session_tool_definition("registry_define", define({ scope = "session" })))
  end)
  for _, case in ipairs({
    { "a global scope", define({ scope = "global" }) },
    { "a capability", define({ capability = "read" }) },
    { "a hook", define({ name = "hook.confirm", kind = "hook" }) },
    { "an fn", define({ name = "fn.risk_verdict", kind = "fn" }) },
    { "a skill", define({ kind = "skill" }) },
    { "a tool kind under an fn name", define({ name = "fn.capability" }) },
    { "ask_user", define({ name = "tool.ask_user" }) },
    { "a name with a separator", define({ name = "tool.a.b" }) },
    { "a missing name", define({ name = 3 }) },
  }) do
    it("refuses " .. case[1], function() assert.is_false(best.session_tool_definition("registry_define", case[2])) end)
  end
  it("refuses a name an existing tool already has", function()
    existing["tool.bash"] = { source = "builtin" }
    assert.is_false(best.session_tool_definition("registry_define", define({ name = "tool.bash" })))
    assert.is_true(best.session_tool_definition("registry_define", define({ name = "tool.bash2" })))
  end)
  it("refuses a lookup that fails and calls other than registry_define", function()
    package.loaded["straps.registry"].get = function() error("lookup failed") end
    assert.is_false(best.session_tool_definition("registry_define", define()))
    package.loaded["straps.registry"].get = function() return nil end
    assert.is_false(best.session_tool_definition("eval_lua", define()))
    assert.is_false(best.session_tool_definition("registry_define", "tool.run_tests"))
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
  it("denies malformed input, a missing state and an unavailable provider without asking the user", function()
    assert.same({ "deny", "ask_user input must be a table" }, { best.verdict("ask_user", { question = "q", bad = true }, ctx, cfg) })
    assert.same({ "deny", "ask state unavailable" }, { best.verdict("ask_user", { question = "q", no_state = true }, ctx, cfg) })
    package.loaded["straps.registry"].call = function() return nil end
    assert.same({ "deny", "ask_user assessment unavailable; inspect classifier transport status before retrying" },
      { best.verdict("ask_user", { question = "q" }, ctx, cfg) })
    assert.equals(0, #calls)
  end)
  it("does not run the battery for other tools", function()
    best.verdict("bash", { command = "true" }, ctx, cfg)
    for _, call in ipairs(calls) do assert.is_nil(call.route) end
    assert.is_nil(calls[1].payload.questions.kind)
  end)
end)
