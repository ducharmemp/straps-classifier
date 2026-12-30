local helpers = require("tests.helpers")
helpers.setup()
helpers.route_classifier_calls()
local best, plugin = require("straps_classifier.best_effort"), require("straps_classifier")
local registry = require("straps.registry")

describe("a denial for a missing credential", function()
  local cause, judge_cause, notices, notify, requests
  before_each(function()
    package.loaded["straps_classifier.adapter"] = nil
    cause, judge_cause, notices, requests = nil, nil, {}, 0
    notify = vim.notify
    vim.notify = function(text, level) notices[#notices + 1] = { text = text, level = level } end
    helpers.handlers.capability = function() return "exec" end
    helpers.handlers.call = function(name, payload)
      requests = requests + 1
      if name ~= "fn.typesafe" and judge_cause then return nil, judge_cause end
      if cause then return nil, cause end
      local result = {}
      for id, question in pairs(payload.questions) do
        if question.type == "noul" then result[id] = { type = "noul", noul = 0 }
        elseif question.type == "choice" then result[id] = { type = "choice", choice = next(question.criteria), confidence = 1 } end
      end
      for _, id in ipairs({ "requests_cover_changes", "scope_permits_effects", "http_target_authorized" }) do
        if result[id] then result[id].noul = 1 end
      end
      if result.effect_changes_state then result.effect_changes_state.noul = 0.9 end
      return result
    end
  end)
  after_each(function() vim.notify = notify end)
  local function verdict(extra)
    local options = vim.tbl_extend("force", { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true }, extra or {})
    local action, reason = best.verdict("bash", { command = "make" }, { bufnr = 1, await = function() end },
      { models = helpers.models, best_effort = options })
    vim.wait(20, function() return false end)
    return action, reason
  end

  it("names TYPESAFE_API_KEY and the status command, sends one request per call and notifies the user once", function()
    cause = "no API key"
    for _ = 1, 2 do
      local action, reason = verdict({ adapter = { name = "typesafe", votes = 1 } })
      assert.equals("deny", action)
      assert.truthy(reason:find("the user must set TYPESAFE_API_KEY", 1, true))
      assert.truthy(reason:find(":StrapsClassifierStatus", 1, true))
    end
    assert.equals(2, requests)
    assert.equals(1, #notices)
    assert.equals(vim.log.levels.WARN, notices[1].level)
    assert.truthy(notices[1].text:find("a tool call was denied: ", 1, true))
    assert.truthy(notices[1].text:find("TYPESAFE_API_KEY", 1, true))
    assert.truthy(notices[1].text:find(":StrapsClassifierStatus", 1, true))
  end)
  for name, causes in pairs({ anthropic = { "no Anthropic provider key", "Anthropic provider key unusable" },
    openai = { "no OpenAI provider key", "OpenAI provider key unusable" } }) do
    for _, missing in ipairs(causes) do
      it("names the " .. name .. " login for a first judge with " .. missing, function()
        cause = missing
        local action, reason = verdict({ adapter = { name = name }, second_judge = false })
        assert.equals("deny", action)
        assert.truthy(reason:find(missing .. "; the user must log in with :StrapsLogin " .. name, 1, true))
        assert.truthy(reason:find(":StrapsClassifierStatus", 1, true))
        assert.is_nil(reason:find("second_judge", 1, true))
        assert.equals(1, #notices)
      end)
    end
  end
  it("names the second judge's login and the option that turns it off", function()
    judge_cause = "no Anthropic provider key"
    local action, reason = verdict({ second_judge = { name = "anthropic" }, adapter = { name = "typesafe", votes = 1 } })
    assert.equals("ask", action)
    assert.truthy(reason:find("the second judge (offline-anthropic) gave no answer (no Anthropic provider key; log in with :StrapsLogin anthropic", 1, true), reason)
    assert.truthy(reason:find("best_effort.second_judge = false", 1, true))
    assert.equals(1, #notices)
    assert.truthy(notices[1].text:find("a tool call needs your answer: no Anthropic provider key; log in with", 1, true), notices[1].text)
    judge_cause = "HTTP 401"
    local _, other = verdict({ second_judge = { name = "anthropic" }, adapter = { name = "typesafe", votes = 1 } })
    assert.truthy(other:find("gave no answer (HTTP 401)", 1, true))
    assert.is_nil(other:find("second_judge = false", 1, true))
  end)
  it("leaves other causes unchanged and does not notify", function()
    for text, shown in pairs({ ["HTTP 401: secret body"] = "assessment unavailable (HTTP 401); inspect", ["cancelled"] = "assessment unavailable; inspect",
      ["no API key at all: private text"] = "assessment unavailable; inspect",
      ["OpenAI credential lookup failed"] = "assessment unavailable (OpenAI credential lookup failed); inspect",
      ["Anthropic credential lookup failed"] = "assessment unavailable (Anthropic credential lookup failed); inspect" }) do
      cause = text
      local action, reason = verdict({ adapter = { name = "typesafe", votes = 1 } })
      assert.equals("deny", action)
      assert.truthy(reason:find(shown, 1, true), reason)
      assert.is_nil(reason:find("StrapsLogin", 1, true))
    end
    assert.equals(0, #notices)
  end)
end)

describe("a judge's credential", function()
  for name, label in pairs({ anthropic = "Anthropic", openai = "OpenAI" }) do
    it("for " .. name .. " tells a missing key from a failed lookup, without the error's text", function()
      local adapter = require("straps_classifier.adapter")
      local key_name = "fn." .. name .. "_api_key"
      local saved = registry.get(key_name)
      local lookup = adapter[name .. "_credentials"]
      local env = {}
      for _, variable in ipairs(require("straps.provider").provider_slot(name).key_env) do env[variable], vim.env[variable] = vim.env[variable], nil end
      finally(function() for variable, value in pairs(env) do vim.env[variable] = value end
        registry.define({ name = key_name, kind = "fn", doc = saved.doc, source = saved.source }, { scope = "global" }) end)
      assert.same({ nil, "no " .. label .. " provider key" }, { lookup(nil, false) })
      registry.define({ name = key_name, kind = "fn", source = "return function() error('straps: refresh failed: curl exited 6 sk-secret', 0) end" },
        { scope = "global" })
      local found, cause = lookup(nil, false)
      assert.is_nil(found)
      assert.equals(label .. " credential lookup failed", cause)
      assert.is_nil(adapter.missing_credential(cause))
    end)
  end
end)

describe("a strict denial for a missing key", function()
  it("names the key, notifies once and keeps the recorded cause", function()
    package.loaded["straps_classifier.adapter"] = nil
    helpers.handlers.call, helpers.handlers.capability = nil, nil
    require("straps_classifier.entries").register()
    local notices, notify, audited = {}, vim.notify, {}
    local call, effective, try_call = registry.call, plugin.effective, registry.try_call
    finally(function() vim.notify, registry.call, plugin.effective, registry.try_call = notify, call, effective, try_call end)
    vim.notify = function(text) notices[#notices + 1] = text end
    plugin.effective = function() return vim.tbl_extend("force", vim.deepcopy(plugin.config), { models = helpers.models, best_effort = false }) end
    registry.call = function(name, ...)
      if name == "fn.typesafe" then return nil, "no API key" end
      return call(name, ...)
    end
    registry.try_call = function(name, ...)
      if name == "fn.classifier_audit" then audited[#audited + 1] = select(2, ...) end
      return try_call(name, ...)
    end
    local buf = require("straps.state").new_session()
    local action, reason
    for _ = 1, 2 do
      action, reason = call("fn.risk_verdict", "bash", { command = "make" }, { bufnr = buf, await = function() end })
      vim.wait(20, function() return false end)
    end
    assert.equals("deny", action)
    assert.truthy(reason:find("the user must set TYPESAFE_API_KEY", 1, true))
    assert.truthy(reason:find(":StrapsClassifierStatus", 1, true))
    assert.equals(1, #notices)
    assert.equals("no API key", audited[1].failure)
  end)
  it("shows only the short cause and keeps the provider's text in the audit record", function()
    require("straps_classifier.entries").register()
    local audited, seen, logged = nil, nil, nil
    local call, effective, try_call, cause = registry.call, plugin.effective, registry.try_call, nil
    finally(function() registry.call, plugin.effective, registry.try_call = call, effective, try_call end)
    plugin.effective = function()
      return vim.tbl_extend("force", vim.deepcopy(plugin.config), { models = helpers.models, best_effort = false,
        on_verdict = function(record) seen = record end })
    end
    registry.call = function(name, ...)
      if name == "fn.typesafe" then
        if cause == "PROVIDER TEXT raised" then error(cause, 0) end
        return nil, cause
      end
      return call(name, ...)
    end
    registry.try_call = function(name, ...)
      if name == "fn.classifier_audit" then audited = select(2, ...) end
      if name == "fn.log" then logged = select(1, ...) end
      return try_call(name, ...)
    end
    local buf = require("straps.state").new_session()
    for text, short in pairs({ ["HTTP 422: PROVIDER TEXT"] = "HTTP 422", ["unparseable response"] = "unparseable response",
      ["PROVIDER TEXT raised"] = "the transport raised an error" }) do
      cause, seen = text, nil
      local _, reason = call("fn.risk_verdict", "bash", { command = "make" }, { bufnr = buf, await = function() end })
      vim.wait(1000, function() return seen ~= nil end)
      assert.equals(short, reason)
      assert.equals(short, audited.failure)
      assert.equals(text, audited.failure_detail)
      assert.is_nil(seen.failure_detail)
      assert.is_nil(vim.json.encode({ seen, logged }):find("PROVIDER TEXT", 1, true))
    end
  end)
end)
