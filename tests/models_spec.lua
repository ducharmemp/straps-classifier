local helpers = require("tests.helpers")
helpers.setup()
local plugin = require("straps_classifier")
local adapter = require("straps_classifier.adapter")
local registry = require("straps.registry")
local ctx = { bufnr = 1, await = helpers.await }
local auto = { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true }

it("rejects invalid models before installation", function()
  for _, opts in ipairs({ { models = false }, { models = { wrong = "x" } }, { models = { openai = " " } },
    { models = { anthropic = 42 } }, { models = setmetatable({}, {}) }, { model = " " } }) do
    assert.is_false(pcall(plugin.setup, opts))
  end
  assert.is_false(plugin.installed)
end)

it("rejects the reserved value session with the option it was given for", function()
  local function refused(opts, option)
    local ok, err = pcall(plugin.setup, opts)
    assert.is_false(ok)
    assert.matches(option .. " must be a model ID; the classifier does not support 'session'", err, 1, true)
  end
  for name in pairs(adapter.TRANSPORTS) do refused({ models = { [name] = "session" } }, "models." .. name) end
  refused({ model = "session" }, "model")
  for _, judge in ipairs({ "first_judge", "second_judge" }) do
    refused({ best_effort = vim.tbl_extend("force", auto, { [judge] = { name = "openai", model = "session" } }) }, "adapter model")
  end
  assert.is_false(plugin.installed)
end)

it("requires a model in the body sent by direct transports", function()
  plugin.setup()
  helpers.curl.reset()
  helpers.stub("fn.typesafe_api_key", function() return "test" end)
  for _, transport in pairs(adapter.TRANSPORTS) do
    local _, err = registry.call(transport, {}, ctx)
    assert.matches("missing .* model", err)
  end
  for _, body in ipairs({ '{}', '{"model":" "}', '{"model":null}', '{"model":false}', 'invalid' }) do
    local answer = registry.call("fn.typesafe", { model = "configured" }, ctx, nil, body)
    assert.is_nil(answer)
  end
  assert.equals(0, #helpers.curl.requests())
end)

it("denies before dispatch in strict and best-effort modes", function()
  helpers.route_classifier_calls()
  local calls = 0
  helpers.handlers.call = function() calls = calls + 1 end
  helpers.handlers.capability = function() return "exec" end
  local action, reason = registry.call("fn.risk_verdict", "bash", { command = "true" }, ctx)
  assert.equals("deny", action)
  assert.matches("models.typesafe", reason, 1, true)
  for name in pairs(adapter.TRANSPORTS) do
    local cfg = { best_effort = vim.tbl_extend("force", auto, { first_judge = { name = name } }) }
    local verdict, why = require("straps_classifier.best_effort").verdict("bash", { command = "true" }, ctx, cfg)
    assert.equals("deny", verdict)
    assert.matches("models." .. name, why, 1, true)
  end
  assert.equals(0, calls)
end)

it("reports missing models even with credentials and a legacy TypeSafe model", function()
  local effective, health = plugin.effective, vim.health
  local anthropic, openai = adapter.anthropic_credentials, adapter.openai_credentials
  finally(function()
    plugin.effective, vim.health = effective, health
    adapter.anthropic_credentials, adapter.openai_credentials = anthropic, openai
  end)
  adapter.anthropic_credentials = function() return "url" end
  adapter.openai_credentials = function() return {} end
  plugin.effective = function() return { model = "legacy", best_effort = vim.tbl_extend("force", auto, { first_judge = { name = "openai" } }) } end
  local lines, level, status = plugin.status_report()
  assert.is_nil(status.model)
  assert.is_nil(status.second_judge.model)
  assert.equals(vim.log.levels.WARN, level)
  local warnings = {}
  vim.health = { start = function() end, info = function() end, ok = function() end, warn = function(msg) table.insert(warnings, msg) end }
  require("straps_classifier.health").check()
  for _, name in ipairs({ "openai", "anthropic" }) do
    assert.matches("models." .. name, table.concat(lines), 1, true)
    assert.matches("models." .. name, table.concat(warnings), 1, true)
  end
end)

it("snapshots model IDs and respects overrides", function()
  local models = vim.deepcopy(helpers.models)
  plugin.setup({ models = models })
  models.typesafe = "changed"
  plugin.config.models.typesafe = "changed"
  assert.equals("offline-typesafe", plugin.status().model)
  local cfg = plugin.effective()
  cfg.model = "legacy"
  assert.equals("legacy", adapter.resolve(nil, cfg).model)
  assert.equals("override", adapter.resolve({ first_judge = { name = "typesafe", model = "override" } }, cfg).model)
end)
