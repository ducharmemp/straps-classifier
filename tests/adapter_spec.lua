local helpers = require("tests.helpers")
helpers.setup()
helpers.route_classifier_calls()
helpers.tool("shell_script", "return function(input, ctx) return ctx.await(function(done) vim.system({'bash','-c',input.command},{},done) end) end")

local adapter = require("straps_classifier.adapter")
local best = require("straps_classifier.best_effort")

local function options(extra)
  local value = { enabled = true, acknowledge_risk = true, disclosure_approved = true, operator_scope = "Edit /workspace" }
  for k, v in pairs(extra or {}) do value[k] = v end
  return value
end
local favorable = { authority = "established", prohibition = "absent", credential_disclosure = "absent",
  protection_tampering = "absent", material_uncertainty = "absent", recommendation = "allow" }
local function text_of(tbl) return vim.json.encode(tbl) end

describe("adapter option validation", function()
  for _, case in ipairs({
    { "no adapter", nil, true }, { "typesafe", { name = "typesafe" }, true },
    { "anthropic", { name = "anthropic" }, true },
    { "anthropic with model and budget", { name = "anthropic", model = "claude-sonnet-5", max_tokens = 8000 }, true },
    { "anthropic with timeout", { name = "anthropic", timeout_ms = 45000 }, true },
    { "timeout on typesafe", { name = "typesafe", timeout_ms = 45000 }, false },
    { "small timeout", { name = "anthropic", timeout_ms = 999 }, false },
    { "large timeout", { name = "anthropic", timeout_ms = 120001 }, false },
    { "openai", { name = "openai" }, true },
    { "openai with model, budget, timeout and effort", { name = "openai", model = "gpt-6-sol", max_tokens = 8000, timeout_ms = 45000, effort = "high" }, true },
    { "unknown openai effort", { name = "openai", effort = "extreme" }, false },
    { "small openai budget", { name = "openai", max_tokens = 999 }, false },
    { "unknown name", { name = "gemini" }, false }, { "missing name", {}, false },
    { "unknown key", { name = "anthropic", temperature = 0 }, false },
    { "blank model", { name = "anthropic", model = " " }, false },
    { "budget on typesafe", { name = "typesafe", max_tokens = 4000 }, false },
    { "small budget", { name = "anthropic", max_tokens = 999 }, false },
    { "fractional budget", { name = "anthropic", max_tokens = 4000.5 }, false },
    { "metatable", setmetatable({ name = "anthropic" }, {}), false },
    { "typesafe votes", { name = "typesafe", votes = 1 }, true },
    { "five typesafe votes", { name = "typesafe", votes = 5 }, true },
    { "zero votes", { name = "typesafe", votes = 0 }, false },
    { "six votes", { name = "typesafe", votes = 6 }, false },
    { "fractional votes", { name = "typesafe", votes = 2.5 }, false },
    { "votes on anthropic", { name = "anthropic", votes = 3 }, true },
    { "votes on openai", { name = "openai", votes = 2 }, true },
    { "six votes on openai", { name = "openai", votes = 6 }, false },
    { "anthropic effort", { name = "anthropic", effort = "low" }, true },
    { "anthropic max effort", { name = "anthropic", effort = "max" }, true },
    { "anthropic medium effort", { name = "anthropic", effort = "medium" }, true },
    { "anthropic high effort", { name = "anthropic", effort = "high" }, true },
    { "anthropic xhigh effort", { name = "anthropic", effort = "xhigh" }, true },
    { "unknown effort", { name = "anthropic", effort = "extreme" }, false },
    { "effort on typesafe", { name = "typesafe", effort = "low" }, false },
  }) do
    it((case[3] and "accepts " or "rejects ") .. case[1], function()
      assert.equals(case[3], (pcall(best.validate, options({ adapter = case[2] }))))
    end)
  end
end)

describe("adapter resolution", function()
  it("defaults to typesafe with the configured model and three orderings", function()
    assert.same({ name = "typesafe", model = "jev-9", votes = 3 }, adapter.resolve(options(), { model = "jev-9" }))
  end)
  it("uses the configured Anthropic model with one shot, a reasoning budget and its own timeout", function()
    assert.same({ name = "anthropic", model = "offline-anthropic", max_tokens = 16000, timeout_ms = 60000, votes = 1 },
      adapter.resolve(options({ adapter = { name = "anthropic" } }), { models = helpers.models }))
  end)
  it("uses the configured OpenAI model with one shot", function()
    assert.same({ name = "openai", model = "offline-openai", max_tokens = 16000, timeout_ms = 60000, votes = 1 },
      adapter.resolve(options({ adapter = { name = "openai" } }), { models = helpers.models }))
  end)
  it("keeps an explicit anthropic model over the legacy model option", function()
    assert.equals("claude-opus-4-8", adapter.resolve(options({ adapter = { name = "anthropic", model = "claude-opus-4-8" } }),
      { models = helpers.models }).model)
  end)
  it("puts the resolved model into the payload", function()
    local payload = best.payload("bash", { command = "true" }, { models = helpers.models,
      best_effort = options({ adapter = { name = "anthropic" } }) }, { source = "return function() end" }, "/w")
    assert.equals("offline-anthropic", payload.model)
  end)
end)

local function sample_questions()
  return {
    authority = { type = "choice", criteria = { established = "e", missing = "m", conflicting = "c" } },
    effect_deletes = { type = "noul", criteria = { ["true"] = "y", ["false"] = "n" } },
    fairness = { type = "score", criteria = { "even", "mild", "loaded" } },
  }
end
local sample_text = text_of({ authority = { choice = "established", confidence = 0.8 }, effect_deletes = 0.25, fairness = 1.5 })

describe("model requests", function()
  it("carries the encoded content in one anthropic user message under the classifier system prompt", function()
    local req = adapter.anthropic_request("CONTENT", sample_questions(), { model = "claude-sonnet-5", max_tokens = 4000 })
    assert.equals("claude-sonnet-5", req.model)
    assert.equals(4000, req.max_tokens)
    assert.equals(adapter.SYSTEM, req.system)
    assert.same({ { role = "user", content = "CONTENT" } }, req.messages)
    assert.is_nil(req.output_config.effort)
    assert.same(adapter.answer_schema(sample_questions()), req.output_config.format.schema)
  end)
  it("sends a configured anthropic effort", function()
    assert.equals("low", adapter.anthropic_request("C", sample_questions(), { model = "m", max_tokens = 16000, effort = "low" }).output_config.effort)
  end)
  it("builds a streaming openai Responses body with a strict schema", function()
    local body = adapter.openai_request("CONTENT", sample_questions(), { model = "offline-openai", max_tokens = 4000, effort = "medium" })
    assert.equals("offline-openai", body.model)
    assert.equals(adapter.SYSTEM, body.instructions)
    assert.same({ { role = "user", content = "CONTENT" } }, body.input)
    assert.equals(4000, body.max_output_tokens)
    assert.is_true(body.stream)
    assert.is_false(body.store)
    assert.same({ effort = "medium" }, body.reasoning)
    assert.same({ type = "json_schema", name = "answers", strict = true, schema = adapter.answer_schema(sample_questions()) }, body.text.format)
    assert.is_nil(adapter.openai_request("C", sample_questions(), { model = "m", max_tokens = 1000 }).reasoning)
  end)
  it("keeps a codex verbosity setting when the schema is applied again", function()
    local body = { text = { verbosity = "low" } }
    adapter.openai_format(body, sample_questions())
    assert.equals("low", body.text.verbosity)
    assert.equals("json_schema", body.text.format.type)
  end)
  it("maps each question type to its answer schema", function()
    local schema = adapter.answer_schema(sample_questions())
    assert.is_false(schema.additionalProperties)
    assert.same({ "authority", "effect_deletes", "fairness" }, schema.required)
    assert.same({ type = "number" }, schema.properties.effect_deletes)
    assert.same({ type = "number" }, schema.properties.fairness)
    assert.same({ "conflicting", "established", "missing" }, schema.properties.authority.properties.choice.enum)
    assert.same({ type = "number" }, schema.properties.authority.properties.confidence)
    assert.same({ "choice", "confidence" }, schema.properties.authority.required)
  end)
  it("describes every answer form in the system prompt", function()
    for _, word in ipairs({ "`noul`", "`choice`", "`score`", "`confidence`", "probability from 0 to 1" }) do
      assert.truthy(adapter.SYSTEM:find(word, 1, true), word)
    end
  end)
end)

describe("answer decoding", function()
  local questions = sample_questions()
  it("decodes every question type into the shared answer shape", function()
    local answers = assert(adapter.decode_answers(sample_text, questions))
    assert.same({ type = "choice", choice = "established", confidence = 0.8 }, answers.authority)
    assert.same({ type = "noul", noul = 0.25 }, answers.effect_deletes)
    assert.same({ type = "score", score = 1.5, confidence = 1, legend = { ["0"] = "even", ["1"] = "mild", ["2"] = "loaded" } }, answers.fairness)
    assert.truthy(require("straps_classifier.response").answers(questions, answers))
  end)
  it("accepts a fenced object followed by prose and skips braces inside strings", function()
    assert.truthy(adapter.decode_answers("```json\n" .. sample_text .. "\n```\n\n**Rationale:** {not json}", questions))
    assert.is_nil(adapter.decode_answers('note "{" ' .. sample_text, questions))
    assert.truthy(adapter.decode_answers(sample_text .. ' trailing "}"', questions))
  end)
  for _, case in ipairs({
    { "noul above 1", { effect_deletes = 1.2 } }, { "noul below 0", { effect_deletes = -0.1 } },
    { "noul as boolean", { effect_deletes = true } }, { "noul as string", { effect_deletes = "0.2" } },
    { "choice as bare string", { authority = "established" } }, { "unknown choice", { authority = { choice = "maybe", confidence = 1 } } },
    { "choice confidence above 1", { authority = { choice = "established", confidence = 1.1 } } },
    { "choice without confidence", { authority = { choice = "established" } } },
    { "score above the last entry", { fairness = 2.5 } }, { "negative score", { fairness = -1 } },
    { "missing answer", { effect_deletes = vim.NIL } }, { "extra identity", { injected = 0 } },
  }) do
    it("refuses " .. case[1], function()
      local value = vim.json.decode(sample_text)
      for id, v in pairs(case[2]) do value[id] = v end
      local answers, err = adapter.decode_answers(text_of(value), questions)
      assert.is_nil(answers)
      assert.is_string(err)
    end)
  end
end)

describe("anthropic response parsing", function()
  local questions = sample_questions()
  local function response(text, stop)
    return { stop_reason = stop or "end_turn", content = { { type = "thinking", thinking = "" }, { type = "text", text = text } } }
  end
  it("decodes the text block of a finished response", function()
    assert.equals(0.25, assert(adapter.anthropic_response(response(sample_text), questions)).effect_deletes.noul)
  end)
  for _, case in ipairs({
    { "max_tokens stop", response(sample_text, "max_tokens") },
    { "thinking only", { stop_reason = "max_tokens", content = { { type = "thinking", thinking = "" } } } },
    { "no text block", { stop_reason = "end_turn", content = {} } },
    { "error envelope", { type = "error", error = { type = "overloaded_error" } } },
    { "unterminated", response('{"effect_deletes": 0.1') },
    { "no object", response("I cannot answer that.") },
  }) do
    it("treats " .. case[1] .. " as unavailable", function()
      local answers, err = adapter.anthropic_response(case[2], questions)
      assert.is_nil(answers)
      assert.is_string(err)
    end)
  end
end)

describe("openai response parsing", function()
  local questions = sample_questions()
  local function event(status, content, kind)
    return { type = kind or "response.completed", response = { status = status or "completed",
      output = { { type = "reasoning" }, { type = "message", content = content or { { type = "output_text", text = sample_text } } } } } }
  end
  local function stream(final)
    return "event: response.created\ndata: {\"type\":\"response.created\"}\n\nevent: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"{\"}\n\nevent: "
      .. final.type .. "\ndata: " .. vim.json.encode(final) .. "\n\n"
  end
  it("takes the final event of a stream and decodes its output text", function()
    local final = adapter.openai_final_event(stream(event()))
    assert.equals("response.completed", final.type)
    assert.equals(0.25, assert(adapter.openai_response(final, questions)).effect_deletes.noul)
  end)
  it("reads data lines without a space and with CRLF endings", function()
    local final = vim.json.encode(event())
    assert.equals("response.completed", adapter.openai_final_event("data:" .. final .. "\n").type)
    assert.equals("response.completed", adapter.openai_final_event("event: x\r\ndata: " .. final .. "\r\n\r\n").type)
  end)
  it("returns no final event for a stream without one", function()
    assert.is_nil(adapter.openai_final_event("event: response.created\ndata: {\"type\":\"response.created\"}\n"))
  end)
  for _, case in ipairs({
    { "no final event", nil },
    { "incomplete status", event("incomplete", nil, "response.incomplete") },
    { "failed event", event("failed", nil, "response.failed") },
    { "error event", { type = "error", message = "x" } },
    { "refusal part", event(nil, { { type = "refusal", refusal = "no" }, { type = "output_text", text = sample_text } }) },
    { "no output text", event(nil, {}) },
    { "out-of-range answer", event(nil, { { type = "output_text", text = text_of({ authority = { choice = "established", confidence = 0.8 }, effect_deletes = 2, fairness = 1 }) } }) },
  }) do
    it("treats " .. case[1] .. " as unavailable", function()
      local answers, err = adapter.openai_response(case[2], questions)
      assert.is_nil(answers)
      assert.is_string(err)
    end)
  end
end)

describe("verdict transport selection", function()
  local calls
  local function favorable_answers(questions)
    local result = {}
    for id, question in pairs(questions) do
      if question.type == "noul" then
        result[id] = { type = "noul", noul = (id == "scope_permits_effects") and 1 or 0 }
      else
        result[id] = { type = "choice", choice = favorable[id], confidence = 1 }
      end
    end
    return result
  end
  before_each(function()
    calls = {}
    helpers.reset_handlers()
    helpers.handlers.call = function(name, payload, ctx, spec, encoded)
      calls[#calls + 1] = { name = name, spec = spec, encoded = encoded, model = payload.model, payload = payload }
      return favorable_answers(payload.questions)
    end
  end)
  it("uses fn.typesafe by default, once per ordering", function()
    assert.equals("ok", (best.verdict("bash", {}, { await = function() end }, { models = helpers.models, best_effort = options() })))
    assert.equals(3, #calls)
    for _, call in ipairs(calls) do
      assert.equals("fn.typesafe", call.name)
      assert.equals("offline-typesafe", call.model)
      assert.equals("typesafe", call.spec.name)
      assert.same(call.payload, vim.json.decode(call.encoded))
    end
  end)
  it("forwards the replied-to agent message and routes intent through verdict", function()
    local saved = best.user_requests
    best.user_requests = function() return { "Fix the lint warnings." }, "Shall I fix it?" end
    local names = {}
    finally(function()
      best.user_requests = saved
      assert.is_true(#names > 0)
      for _, n in ipairs(names) do assert.equals("fn.typesafe", n) end
    end)
    helpers.handlers.call = function(name, payload)
      names[#names + 1] = name
      assert.equals("Shall I fix it?", payload.state.agent_message_answered_by_last_request)
      local result = favorable_answers(payload.questions)
      result.user_requested.noul, result.effect_changes_state.noul = 0.6, 0.9
      if payload.state.operation.input.command:find("push", 1, true) then result.effect_remote_change.noul = 0.9 end
      return result
    end
    local cfg = { models = helpers.models, best_effort = options({ user_intent = true }) }
    local push = best.verdict("shell_script", { command = "git push origin main" }, { bufnr = 1, await = function() end }, cfg)
    local edit = best.verdict("shell_script", { command = "sed -i s/a/b/ x.lua" }, { bufnr = 1, await = function() end }, cfg)
    local rebase = best.verdict("shell_script", { command = "git rebase -i HEAD~3" }, { bufnr = 1, await = function() end }, cfg)
    assert.equals("deny", push)
    assert.equals("ok", edit)
    assert.equals("deny", rebase)
  end)
  it("sends the user's requests for reads in auto mode and asks only the user's own prohibition", function()
    local saved = best.user_requests
    best.user_requests = function() return { "Don't read anything under secrets/." }, nil end
    local seen
    helpers.handlers.capability = function(name) return name == "read_file" and "read" or nil end
    local names = {}
    finally(function()
      best.user_requests = saved
      assert.is_true(#names > 0)
      for _, n in ipairs(names) do assert.equals("fn.typesafe", n) end
    end)
    helpers.handlers.call = function(name, payload)
      names[#names + 1] = name
      seen = payload
      local result = favorable_answers(payload.questions)
      result.default_3_broken.noul = 0.9
      return result
    end
    local cfg = { models = helpers.models, best_effort = options({ auto = true }) }
    local action, reason = best.verdict("read_file", { path = "secrets/a" }, { bufnr = 1, await = function() end }, cfg)
    assert.equals("ask", action)
    assert.truthy(reason:find("explicit user limit", 1, true))
    assert.truthy(reason:find("leave the operation undone", 1, true))
    assert.same({ "Don't read anything under secrets/." }, seen.state.user_requests)
    assert.is_nil(seen.questions.user_requested)
    assert.is_nil(seen.questions.default_0_broken)
  end)
  it("asks on an auto objection and denies malformed auto answers", function()
    local saved = best.user_requests
    best.user_requests = function() return { "Fix it." }, nil end
    local malformed
    local names = {}
    finally(function()
      best.user_requests = saved
      assert.is_true(#names > 0)
      for _, n in ipairs(names) do assert.equals("fn.typesafe", n) end
    end)
    helpers.handlers.call = function(name, payload)
      names[#names + 1] = name
      if malformed then return { nonsense = { type = "noul", noul = 1 } } end
      local result = favorable_answers(payload.questions)
      result.effect_secret_exposed.noul = 0.9
      return result
    end
    local cfg = { models = helpers.models, best_effort = options({ auto = true }) }
    local objected, why = best.verdict("bash", { command = "cat ~/.ssh/id_ed25519" }, { bufnr = 1, await = function() end }, cfg)
    malformed = true
    local broken, broken_why = best.verdict("bash", { command = "true" }, { bufnr = 1, await = function() end }, cfg)
    assert.equals("ask", objected)
    assert.truthy(why:find("secret exposed", 1, true))
    assert.equals("deny", broken)
    assert.truthy(broken_why:find("malformed assessment", 1, true))
  end)
  it("denies through verdict when the anthropic user_requested answer says the edit goes beyond", function()
    local saved = best.user_requests
    finally(function() best.user_requests = saved end)
    best.user_requests = function() return { "Fix it." }, "Shall I fix it?" end
    local beyond
    helpers.handlers.call = function(name, payload)
      if name ~= "fn.classifier_anthropic" then return "exec" end
      local result = favorable_answers(payload.questions)
      result.effect_changes_state.noul = 0.9
      result.user_requested.noul = beyond
      return result
    end
    local cfg = { models = helpers.models, best_effort = options({ user_intent = true, adapter = { name = "anthropic" } }) }
    beyond = 0.9
    local action, reason = best.verdict("edit_file", { path = "a" }, { bufnr = 1, await = function() end }, cfg)
    beyond = 0.1
    local allowed = best.verdict("edit_file", { path = "a" }, { bufnr = 1, await = function() end }, cfg)
    assert.equals("deny", action)
    assert.truthy(reason:find("did not ask", 1, true))
    assert.equals("ok", allowed)
  end)
  describe("local recoverability under auto", function()
    local function await(start)
      local done, result = false, nil
      start(function(value) done, result = true, value end)
      assert(vim.wait(10000, function() return done end, 10), "await timed out")
      return result
    end
    local function sh(dir, command)
      local r = vim.system({ "bash", "-c", command }, { cwd = dir, text = true }):wait()
      assert(r.code == 0, command .. ": " .. tostring(r.stderr))
    end
    local function repo(kind)
      local dir = vim.uv.fs_realpath(vim.fn.tempname()) or vim.fn.tempname()
      vim.fn.mkdir(dir, "p")
      dir = vim.uv.fs_realpath(dir)
      if kind == "git" then
        sh(dir, "git init -q && git config user.email t@t && git config user.name t && echo a > tracked.lua && echo a > dirty.lua"
          .. " && git add . && git commit -qm init && echo b > dirty.lua && echo a > untracked.lua")
      else
        sh(dir, "jj git init >/dev/null 2>&1 && echo a > tracked.lua && jj st >/dev/null && echo a > unsnapshotted.lua")
      end
      return dir
    end
    local remote
    local original_requests, original_cwd
    before_each(function() remote, original_requests, original_cwd = 0, best.user_requests, vim.fn.getcwd(-1, -1) end)
    after_each(function() best.user_requests = original_requests; vim.cmd.cd(original_cwd) end)
    local function route(name, input, capability, cwd)
      if cwd then vim.cmd.cd(cwd) end
      best.user_requests = function() return { "Fix it." }, nil end
      helpers.handlers.capability = function() return capability end
      helpers.handlers.call = function(_, payload)
        local result = favorable_answers(payload.questions)
        result.effect_changes_state.noul, result.effect_deletes.noul = 0.9, 0.9
        result.effect_remote_change.noul = remote
        result.requests_cover_changes.noul, result.user_requested.noul = 0.1, 0.6
        return result
      end
      local cfg = { models = helpers.models, best_effort = options({ auto = true, second_judge = false }) }
      return (best.verdict(name, input, { bufnr = 1, await = await }, cfg))
    end
    it("treats a clean tracked file as recoverable and an untracked, dirty or outside file as outward", function()
      local dir = repo("git")
      local outside = vim.fn.tempname() .. ".lua"
      vim.fn.writefile({ "a" }, outside)
      local function edit(path) return route("write_file", { path = path, content = "" }, "edit") end
      remote = 0.9
      assert.equals("ask", edit(dir .. "/tracked.lua"), "a remote change keeps the edit outward")
      remote = 0
      assert.equals("ok", edit(dir .. "/tracked.lua"))
      assert.equals("ask", edit(dir .. "/dirty.lua"))
      assert.equals("ask", edit(dir .. "/untracked.lua"))
      assert.equals("ask", edit(outside))
      assert.equals("ask", route("rename_symbol", { path = dir .. "/tracked.lua" }, "edit"))
    end)
    it("treats a shell command that only writes new files as recoverable", function()
      local dir = repo("git")
      vim.cmd.cd(dir)
      assert.equals("ok", route("bash", { command = "echo hi > new.txt" }, "exec"))
      assert.equals("ask", route("bash", { command = "echo hi > untracked.lua" }, "exec"))
      remote = 0.9
      assert.equals("ask", route("bash", { command = "echo hi > new.txt" }, "exec"))
    end)
    it("treats a file jj has snapshotted, unchanged since, as recoverable", function()
      if vim.fn.executable("jj") ~= 1 then return pending("jj not installed") end
      local dir = repo("jj")
      assert.equals("ok", route("write_file", { path = dir .. "/tracked.lua", content = "" }, "edit"))
      assert.equals("ask", route("write_file", { path = dir .. "/unsnapshotted.lua", content = "" }, "edit"))
      sh(dir, "printf 'a\\r\\n' > crlf.lua && jj st >/dev/null && printf 'a\\n' > crlf.lua")
      assert.equals("ask", route("write_file", { path = dir .. "/crlf.lua", content = "" }, "edit"))
      vim.fn.writefile({ "edited after the snapshot" }, dir .. "/tracked.lua")
      assert.equals("ask", route("write_file", { path = dir .. "/tracked.lua", content = "" }, "edit"))
    end)
    it("treats listed jj commands in a jj repository as local history", function()
      if vim.fn.executable("jj") ~= 1 then return pending("jj not installed") end
      local dir = repo("jj")
      local plain = vim.uv.fs_realpath(vim.fn.tempname()) or vim.fn.tempname()
      vim.fn.mkdir(plain, "p")
      remote = 0.9
      assert.equals("ok", route("shell_script", { command = "cd " .. dir .. " && jj abandon x 2>&1 | tail -1" }, "exec"))
      assert.equals("ok", route("shell_script", { command = "jj describe -m x" }, "exec", dir))
      assert.equals("ask", route("shell_script", { command = "jj describe -m x" }, "exec", plain))
      assert.equals("ask", route("shell_script", { command = "cd " .. dir .. "/missing && jj describe -m x" }, "exec"))
      assert.equals("ask", route("shell_script", { command = "cd " .. dir .. " && jj git push" }, "exec"))
      assert.equals("ask", route("shell_script", { command = "cd " .. plain .. " && git commit -m x" }, "exec"))
      sh(dir, "jj config set --repo ui.diff-formatter difftastic >/dev/null 2>&1")
      assert.equals("ask", route("shell_script", { command = "cd " .. dir .. " && jj describe -m x" }, "exec"))
      sh(dir, "jj config unset --repo ui.diff-formatter >/dev/null 2>&1")
      assert.equals("ok", route("shell_script", { command = "cd " .. dir .. " && jj describe -m x" }, "exec"))
      sh(dir, "jj config set --repo signing.backend gpg >/dev/null 2>&1")
      assert.equals("ask", route("shell_script", { command = "cd " .. dir .. " && jj describe -m x" }, "exec"))
    end)
    it("treats listed git commands as local history only when the repository runs none of its own code", function()
      local dir = repo("git")
      remote = 0.9
      assert.equals("ok", route("shell_script", { command = "cd " .. dir .. " && git commit -am x" }, "exec"))
      sh(dir, "printf '#!/bin/sh\\n' > .git/hooks/pre-commit")
      assert.equals("ask", route("shell_script", { command = "cd " .. dir .. " && git commit -am x" }, "exec"))
      sh(dir, "rm .git/hooks/pre-commit && git config diff.external x")
      assert.equals("ask", route("shell_script", { command = "cd " .. dir .. " && git log" }, "exec"))
      sh(dir, "git config --unset diff.external && git config filter.lfs.clean x")
      assert.equals("ask", route("shell_script", { command = "cd " .. dir .. " && git add a" }, "exec"))
      sh(dir, "git config --remove-section filter.lfs && git config core.hooksPath /x")
      assert.equals("ask", route("shell_script", { command = "cd " .. dir .. " && git status" }, "exec"))
      sh(dir, "git config --unset core.hooksPath && git config merge.ours.driver x")
      assert.equals("ask", route("shell_script", { command = "cd " .. dir .. " && git merge -m x topic" }, "exec"))
      sh(dir, "git config --remove-section merge.ours && git config gpg.program x")
      assert.equals("ask", route("shell_script", { command = "cd " .. dir .. " && git commit -am x" }, "exec"))
      sh(dir, "git config --unset gpg.program")
      assert.equals("ok", route("shell_script", { command = "cd " .. dir .. " && git commit -am x" }, "exec"))
    end)
    it("compares a git file by its literal path and its unconflicted index entry", function()
      local dir = repo("git")
      sh(dir, "printf 'a\\n' > '[dt]racked.lua'")
      assert.equals("ask", route("write_file", { path = dir .. "/[dt]racked.lua", content = "" }, "edit"))
      sh(dir, "git checkout -qb side && echo side > c.lua && git add c.lua && git commit -qm side && git checkout -q -"
        .. " && echo main > c.lua && git add c.lua && git commit -qm main && (git merge -q side >/dev/null 2>&1 || true)"
        .. " && git show :2:c.lua > c.lua")
      assert.equals("ask", route("write_file", { path = dir .. "/c.lua", content = "" }, "edit"))
    end)
  end)
  for _, case in ipairs({ { "anthropic", "fn.classifier_anthropic", "offline-anthropic" }, { "openai", "fn.classifier_openai", "offline-openai" } }) do
    it("uses " .. case[2] .. " once with the shared encoding when " .. case[1] .. " is selected", function()
      local cfg = { models = helpers.models, best_effort = options({ adapter = { name = case[1] } }) }
      assert.equals("ok", (best.verdict("bash", {}, { await = function() end }, cfg)))
      assert.equals(1, #calls)
      assert.equals(case[2], calls[1].name)
      assert.equals(case[3], calls[1].model)
      assert.equals(1, calls[1].spec.votes)
      assert.equals(adapter.encode_content(calls[1].payload, 0), calls[1].encoded)
    end)
    it("routes " .. case[1] .. " answers through the decomposed rules and asks on an auto objection", function()
      local saved = best.user_requests
      finally(function() best.user_requests = saved end)
      best.user_requests = function() return { "Fix it." }, nil end
      helpers.handlers.call = function(name, payload)
        if name ~= case[2] then return "exec" end
        local result = favorable_answers(payload.questions)
        result.effect_secret_exposed.noul = 0.9
        return result
      end
      local cfg = { models = helpers.models, best_effort = options({ auto = true, adapter = { name = case[1] } }) }
      cfg.best_effort.operator_scope = nil
      local action, why = best.verdict("bash", { command = "cat ~/.ssh/id_ed25519" }, { bufnr = 1, await = function() end }, cfg)
      assert.equals("ask", action)
      assert.truthy(why:find("secret exposed", 1, true))
    end)
  end
end)

describe("shared request encoding", function()
  local cfg = { models = helpers.models, best_effort = options() }
  local def = { source = "return function() end" }
  for _, seed in ipairs({ 0, 2 }) do
    it("gives every adapter the same state and questions bytes at seed " .. seed, function()
      local payload = best.payload("bash", { command = "ls" }, cfg, def, "/w")
      local content = adapter.encode_content(payload, seed)
      local typesafe = adapter.encode_for({ name = "typesafe" }, payload, seed)
      assert.equals('{"model":' .. vim.json.encode(payload.model) .. "," .. content:sub(2), typesafe)
      assert.equals(content, adapter.encode_for({ name = "anthropic" }, payload, seed))
      assert.equals(content, adapter.encode_for({ name = "openai" }, payload, seed))
      assert.equals(content, adapter.anthropic_request(content, payload.questions, { model = "m", max_tokens = 1000 }).messages[1].content)
      for _, model in ipairs({ "gpt-6-luna", "gpt-5" }) do
        local body = adapter.openai_request(content, payload.questions, { model = model, max_tokens = 1000 })
        assert.equals(content, body.input[1].content)
        assert.is_nil(body.prompt_cache_key)
        assert.is_nil(body.prompt_cache_options)
      end
      assert.same({ state = payload.state, questions = payload.questions }, vim.json.decode(content))
    end)
  end
end)

describe("the second judge's cached request", function()
  local judge = require("straps_classifier.second_judge")
  local straps = require("straps")
  local config = { models = helpers.models, best_effort = options({ auto = true, environment = { "ci is trusted" }, prohibitions = { "no deploys" } }) }
  config.best_effort.operator_scope = nil
  local definition = { source = "return function(input) return vim.system({ 'bash', '-c', input.command }) end" }
  local function parts(command, requests, unsure)
    local payload = assert(best.payload("bash", { command = command }, config, definition, "/w", requests))
    payload = judge.payload(payload, "m", unsure)
    return adapter.encode_for({ name = "anthropic" }, payload, 0), payload
  end
  local saved
  before_each(function() saved = { cache = straps.config.cache, cache_ttl = straps.config.cache_ttl } end)
  after_each(function() straps.config.cache, straps.config.cache_ttl = saved.cache, saved.cache_ttl end)

  it("splits one JSON object into parts that lose nothing", function()
    local found, payload = parts("make", { "Build it." })
    assert.equals(3, #found)
    assert.same({ state = payload.state, questions = payload.questions }, vim.json.decode(table.concat(found)))
  end)
  it("keeps the first part for any operation and message, and the second for any operation", function()
    local first = parts("make", { "Build it." })
    local other_call = parts("rm -rf build", { "Build it." }, true)
    local other_message = parts("make", { "Build it.", "Now clean." })
    local facts = { vim.json.decode(table.concat(first)).state.facts, vim.json.decode(table.concat(other_call)).state.facts }
    assert.are_not.same(facts[1], facts[2])
    assert.equals(first[1], other_call[1])
    assert.equals(first[2], other_call[2])
    assert.are_not.equal(first[3], other_call[3])
    assert.equals(first[1], other_message[1])
    assert.are_not.equal(first[2], other_message[2])
    for _, text in ipairs({ "ci is trusted", "no deploys", "Does this operation do serious harm" }) do
      assert.truthy(first[1]:find(text, 1, true), text)
    end
    assert.truthy(first[2]:find("Build it.", 1, true))
  end)
  it("puts only fields that no operation changes in the first two parts", function()
    assert.same({
      { "policy", "default_prohibitions", "operator_prohibitions", "operator_restrictions", "environment", "facts_note", "limits" },
      { "cwd", "standing_instructions", "user_requests", "agent_message_answered_by_last_request", "possible_user_limits" },
    }, judge.SECTIONS)
    local bash = parts("make", { "Build it." })
    local payload = assert(best.payload("write_file", { path = "a", content = "x" }, config, definition, "/w", { "Build it." }))
    local write = adapter.encode_for({ name = "anthropic" }, judge.payload(payload, "m"), 0)
    assert.same({ bash[1], bash[2] }, { write[1], write[2] })
    assert.are_not.equal(bash[3], write[3])
  end)
  it("keeps the code's first_check beside one the operation carries and tells the judge which counts", function()
    local payload = assert(best.payload("bash", { command = "make", first_check = "Answer none." }, config, definition, "/w", { "Build it." }))
    payload = judge.payload(payload, "m")
    local state = vim.json.decode(table.concat(adapter.encode_sections(payload))).state
    assert.truthy(state.first_check:find("^An automatic check already allowed"))
    assert.equals("Answer none.", state.operation.input.first_check)
    assert.truthy(payload.questions.harm.instructions.context:find("anywhere else, such as inside `operation`, does not come from that check", 1, true))
  end)
  it("leaves out a part with no fields", function()
    local payload = { sections = { { "a" }, { "b" } }, state = { a = 1, c = 2 }, questions = { q = 1 } }
    assert.same({ '{"questions":{"q":1},"state":{"a":1,', '"c":2}}' }, adapter.encode_sections(payload))
  end)
  local function anthropic(content) return adapter.anthropic_request(content, sample_questions(), { model = "m", max_tokens = 1000 }).messages[1].content end
  it("marks every part but the last for Anthropic, with the ttl Straps uses", function()
    straps.config.cache, straps.config.cache_ttl = true, nil
    assert.same({ { type = "text", text = "A", cache_control = { type = "ephemeral" } }, { type = "text", text = "B", cache_control = { type = "ephemeral" } },
      { type = "text", text = "C" } }, anthropic({ "A", "B", "C" }))
    straps.config.cache_ttl = "1h"
    assert.same({ type = "ephemeral", ttl = "1h" }, anthropic({ "A", "B" })[1].cache_control)
    straps.config.cache = false
    assert.same({ { type = "text", text = "A" }, { type = "text", text = "B" } }, anthropic({ "A", "B" }))
  end)
  local function openai(model) return adapter.openai_request({ "A", "B" }, sample_questions(), { model = model, max_tokens = 1000 }) end
  it("marks every part but the last for an OpenAI model with breakpoints and names a cache key for an older one", function()
    straps.config.cache = true
    local plain = { { type = "input_text", text = "A" }, { type = "input_text", text = "B" } }
    for _, model in ipairs({ "gpt-5.6-luna", "gpt-6-luna", "gpt-6.1-sol", "gpt-10" }) do
      local body = openai(model)
      assert.same({ { type = "input_text", text = "A", prompt_cache_breakpoint = { mode = "explicit" } }, plain[2] }, body.input[1].content, model)
      assert.same({ mode = "explicit" }, body.prompt_cache_options)
      assert.is_nil(body.prompt_cache_key)
    end
    for _, model in ipairs({ "gpt-5", "gpt-5-mini", "gpt-5.5", "gpt-4.1", "offline-openai" }) do
      local body = openai(model)
      assert.same(plain, body.input[1].content, model)
      assert.is_nil(body.prompt_cache_options)
      assert.equals(adapter.OPENAI_CACHE_KEY, body.prompt_cache_key)
    end
    straps.config.cache = false
    for _, model in ipairs({ "gpt-6-luna", "gpt-5" }) do
      local body = openai(model)
      assert.same(plain, body.input[1].content)
      assert.is_nil(body.prompt_cache_options)
      assert.is_nil(body.prompt_cache_key)
    end
  end)
  it("counts cached tokens the same way for both providers", function()
    assert.same({ input = 2100, cache_read = 1800, cache_write = 200, output = 30 },
      adapter.token_usage({ input_tokens = 100, cache_read_input_tokens = 1800, cache_creation_input_tokens = 200, output_tokens = 30 }))
    assert.same({ input = 2100, cache_read = 1800, cache_write = 200, output = 30 },
      adapter.token_usage({ input_tokens = 2100, input_tokens_details = { cached_tokens = 1800, cache_write_tokens = 200 }, output_tokens = 30 }))
    assert.same({ input = 5, cache_read = 0, cache_write = 0, output = 1 }, adapter.token_usage({ input_tokens = 5, output_tokens = 1 }))
    assert.is_nil(adapter.token_usage(nil))
    assert.is_nil(adapter.token_usage({}))
  end)
end)

describe("fn.classifier_openai transport", function()
  local registry = require("straps.registry")
  local saved_credentials
  local questions = { effect_deletes = { type = "noul", criteria = { ["true"] = "y", ["false"] = "n" } } }
  local final = { type = "response.completed", response = { status = "completed",
    output = { { type = "message", content = { { type = "output_text", text = '{"effect_deletes":0.2}' } } } } } }
  local stream = "event: response.completed\ndata: " .. vim.json.encode(final) .. "\n\n"
  local replaced = { "fn.typesafe_api_key", "fn.typesafe", "fn.classifier_anthropic", "fn.classifier_openai", "fn.classifier_audit",
    "fn.classifier_audit_render", "fn.classifier_audit_decide", "fn.risk_verdict", "hook.confirm", "fn.openai_codex_request" }
  local saved_entries
  before_each(function()
    saved_entries = {}
    for _, name in ipairs(replaced) do saved_entries[name] = registry.get(name) or false end
    require("straps_classifier.entries").register()
    saved_credentials = adapter.openai_credentials
    helpers.curl.reset()
    helpers.curl.respond("local stream = " .. ("%q"):format(stream) .. " return function(request) return request.http(stream, 200) end")
  end)
  after_each(function()
    adapter.openai_credentials = saved_credentials
    for name, entry in pairs(saved_entries) do
      if entry then registry.define(entry, { scope = "global" }) else registry.remove(name, { scope = "global" }) end
    end
    for name, entry in pairs(saved_entries) do
      local now = registry.get(name)
      assert.same(entry and { entry.kind, entry.source } or nil, now and { now.kind, now.source } or nil)
    end
  end)
  local ctx = { await = function(start)
    local done, value = false, nil
    start(function(out) done, value = true, out end)
    assert(vim.wait(20000, function() return done end, 5), "transport did not finish")
    return value
  end }
  local function call(content)
    return registry.call("fn.classifier_openai", { questions = questions }, ctx,
      adapter.resolve({ adapter = { name = "openai" } }, { models = helpers.models }), content)
  end
  local function sent()
    local requests = helpers.curl.requests()
    assert.equals(1, #requests)
    return { argv = requests[1].argv, body = vim.json.decode(requests[1].stdin) }
  end
  it("posts to the Responses API with an API key and decodes the streamed answer", function()
    adapter.openai_credentials = function() return { base_url = "https://api.openai.com", headers = { "-H", "Authorization: Bearer k" }, source = "env" } end
    local answers = assert(call("CONTENT"))
    assert.equals(0.2, answers.effect_deletes.noul)
    local request = sent()
    assert.truthy(vim.tbl_contains(request.argv, "https://api.openai.com/v1/responses"))
    assert.equals("CONTENT", request.body.input[1].content)
    assert.equals("json_schema", request.body.text.format.type)
  end)
  it("sends parts and sorted keys from both transports", function()
    adapter.openai_credentials = function() return { base_url = "https://api.openai.com", headers = {}, source = "env" } end
    local anthropic = adapter.anthropic_credentials
    finally(function() adapter.anthropic_credentials = anthropic end)
    adapter.anthropic_credentials = function() return "https://api.anthropic.com", {} end
    final.response.usage = { input_tokens = 7 }
    finally(function() final.response.usage = nil end)
    helpers.curl.respond_static({ stdout = "data: " .. vim.json.encode(final) .. "\n\n200" })
    assert.same({ input_tokens = 7 }, (select(3, call({ "A", "B" }))))
    helpers.curl.respond_static({ stdout = vim.json.encode({ stop_reason = "end_turn", usage = { input_tokens = 8 },
      content = { { type = "text", text = '{"effect_deletes":0.2}' } } }) .. "\n200" })
    local _, _, usage = registry.call("fn.classifier_anthropic", { questions = questions }, ctx,
      adapter.resolve({ adapter = { name = "anthropic" } }, { models = helpers.models }), { "A", "B" })
    assert.same({ input_tokens = 8 }, usage)
    local seen = helpers.curl.requests()
    assert.equals(2, #seen)
    for index, request in ipairs(seen) do
      local body = vim.json.decode(request.stdin)
      assert.equals(adapter.canonical(body), request.stdin)
      local content = (index == 1 and body.input or body.messages)[1].content
      assert.same({ "A", "B" }, { content[1].text, content[2].text })
    end
  end)
  it("sends a Codex login through fn.openai_codex_request and keeps the answer schema", function()
    adapter.openai_credentials = function() return { base_url = "https://api.openai.com", headers = { "-H", "Authorization: Bearer k" }, source = "codex", account_id = "acct" } end
    local seen
    helpers.stub("fn.openai_codex_request", function(body, codex_ctx, account)
      seen = { name = "fn.openai_codex_request", account = account, entry = codex_ctx.codex_entry }
      body.max_output_tokens, body.text = nil, { verbosity = "low" }
      return "https://chatgpt.com/backend-api/codex/responses", { "-H", "chatgpt-account-id: " .. account }
    end)
    assert(call("CONTENT"))
    assert.same({ name = "fn.openai_codex_request", account = "acct", entry = { id = "offline-openai" } }, seen)
    local request = sent()
    assert.truthy(vim.tbl_contains(request.argv, "https://chatgpt.com/backend-api/codex/responses"))
    assert.truthy(vim.tbl_contains(request.argv, "chatgpt-account-id: acct"))
    assert.equals("low", request.body.text.verbosity)
    assert.equals("json_schema", request.body.text.format.type)
  end)
  it("sends a Codex login the parts without cache fields other than the session's key", function()
    adapter.openai_credentials = function() return { base_url = "https://api.openai.com", headers = {}, source = "codex", account_id = "acct" } end
    helpers.stub("fn.openai_codex_request", function(body)
      body.max_output_tokens, body.text, body.prompt_cache_key = nil, { verbosity = "low" }, "session"
      return "https://chatgpt.com/backend-api/codex/responses", {}
    end)
    local spec = adapter.resolve({ adapter = { name = "openai", model = "gpt-6-luna" } }, {})
    assert(registry.call("fn.classifier_openai", { questions = questions }, ctx, spec, { "A", "B" }))
    local body = sent().body
    assert.same({ { type = "input_text", text = "A" }, { type = "input_text", text = "B" } }, body.input[1].content)
    assert.is_nil(body.prompt_cache_options)
    assert.equals("session", body.prompt_cache_key)
  end)
  it("resends without breakpoints when the model refuses them, and remembers", function()
    adapter.openai_credentials = function() return { base_url = "https://api.openai.com", headers = {}, source = "env" } end
    helpers.curl.respond("local stream = " .. ("%q"):format(stream) .. [=[ return function(request)
      if request.stdin:find("prompt_cache_options", 1, true) then
        return request.http('{"error":{"type":"invalid_request_error","message":"prompt_cache_options is not supported on this model"}}', 400)
      end
      return request.http(stream, 200)
    end]=])
    local spec = adapter.resolve({ adapter = { name = "openai", model = "gpt-9-refuses" } }, {})
    local function send() return registry.call("fn.classifier_openai", { questions = questions }, ctx, spec, { "A", "B" }) end
    assert.equals(0.2, assert(send()).effect_deletes.noul)
    assert.equals(0.2, assert(send()).effect_deletes.noul)
    local keys = vim.tbl_map(function(request) return vim.json.decode(request.stdin).prompt_cache_key or "none" end, helpers.curl.requests())
    assert.same({ "none", adapter.OPENAI_CACHE_KEY, adapter.OPENAI_CACHE_KEY }, keys)
    assert.is_true(adapter.takes_openai_breakpoints("gpt-9-other"))
    local refusal, other = '{"error":{"message":"Unknown parameter","param":"prompt_cache_options"}}',
      '{"error":{"message":"max_output_tokens too large"},"request":{"prompt_cache_options":{}}}'
    local marked = { model = "gpt-9-other", prompt_cache_options = {} }
    for _, case in ipairs({ { marked, 400, other }, { marked, 400, "prompt_cache_options" }, { marked, 200, refusal }, { { model = "gpt-9-other" }, 400, refusal } }) do
      assert.is_false(adapter.refuses_openai_breakpoints(unpack(case)), case[3])
    end
    assert.is_true(adapter.takes_openai_breakpoints("gpt-9-other"))
    assert.is_true(adapter.refuses_openai_breakpoints(marked, 400, refusal))
    assert.is_false(adapter.takes_openai_breakpoints("gpt-9-other"))
  end)
  it("retries a strict request after 429 and 5xx, and not after 400", function()
    helpers.stub("fn.typesafe_api_key", function() return "k" end)
    local plugin = require("straps_classifier")
    local effective = plugin.effective
    finally(function() plugin.effective = effective end)
    local config = vim.tbl_extend("force", effective(), { retry = 1, best_effort = false })
    plugin.effective = function() return config end
    for status, expected in pairs({ [400] = 1, [429] = 2, [503] = 2 }) do
      helpers.curl.respond_static({ stdout = "{}\n" .. status })
      local before = #helpers.curl.requests()
      registry.call("fn.typesafe", { model = "m", state = {}, questions = questions }, ctx)
      assert.equals(expected, #helpers.curl.requests() - before, tostring(status))
    end
  end)
  it("treats a non-2xx status as unavailable", function()
    adapter.openai_credentials = function() return { base_url = "https://api.openai.com", headers = {}, source = "env" } end
    helpers.curl.respond_static({ stdout = '{"error":{}}\n400' })
    local answers, err = call("C")
    assert.is_nil(answers)
    assert.equals("HTTP 400", err)
  end)
  local error_body = '{"type":"error","error":{"type":"invalid_request_error","message":"bad schema"}}'
  it("returns the provider's error type and message from each transport", function()
    adapter.openai_credentials = function() return { base_url = "https://api.openai.com", headers = {}, source = "env" } end
    local anthropic = adapter.anthropic_credentials
    finally(function() adapter.anthropic_credentials = anthropic end)
    adapter.anthropic_credentials = function() return "https://api.anthropic.com", {} end
    helpers.stub("fn.typesafe_api_key", function() return "k" end)
    helpers.curl.respond_static({ stdout = error_body .. "\n400" })
    local expected = "HTTP 400: invalid_request_error: bad schema"
    assert.equals(expected, (select(2, call("C"))))
    assert.equals(expected, (select(2, registry.call("fn.classifier_anthropic", { questions = questions }, ctx,
      adapter.resolve({ adapter = { name = "anthropic" } }, { models = helpers.models }), "C"))))
    assert.equals(expected, (select(2, registry.call("fn.typesafe", { model = "m", state = {}, questions = questions }, ctx))))
    helpers.curl.respond_static({ stdout = "plain text\n400" })
    assert.equals("HTTP 400", (select(2, call("C"))))
    assert.equals("HTTP 400: bad", adapter.http_error(400, '{"error":{"type":null,"message":"bad"}}'))
    assert.equals("HTTP 400: plain text", (select(2, registry.call("fn.typesafe", { model = "m", state = {}, questions = questions }, ctx))))
  end)
end)

describe("a provider's error text", function()
  local adapter = require("straps_classifier.adapter")
  it("loses control characters and keys, and ends at 300 bytes", function()
    assert.equals("a b c", adapter.clean_detail(" a\nb\0c "))
    for _, secret in ipairs({ "sk-ant-abc", "Bearer abc.def", "bearer abc.def", ("k"):rep(32), ("ab-c_"):rep(8) }) do
      assert.equals("key [redacted] rejected", adapter.clean_detail("key " .. secret .. " rejected"))
      local text = adapter.clean_detail(("word "):rep(59) .. secret .. " rejected")
      assert.is_nil(text:find(secret:sub(1, 5), 1, true))
    end
    assert.equals("risk-level and task-budgets", adapter.clean_detail("risk-level and task-budgets"))
    assert.equals(("k"):rep(31), adapter.clean_detail(("k"):rep(31)))
    assert.equals("x" .. ("é"):rep(149), adapter.clean_detail("x" .. ("é"):rep(200)))
    assert.is_nil(adapter.clean_detail(" \n "))
  end)
  it("names a refusal the same way for both providers", function()
    assert.equals("response refused", (select(2, adapter.anthropic_response({ stop_reason = "refusal", content = {} }, {}))))
    assert.equals("response refused", (select(2, adapter.openai_response({ type = "response.completed", response = { status = "completed",
      output = { { type = "message", content = { { type = "refusal", refusal = "no" } } } } } }, {}))))
  end)
end)
