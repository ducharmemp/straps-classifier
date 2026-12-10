local M = {}

M.config = {
  contextual = false,
  best_effort = false,
  model = "jev-latest",
  endpoint = "https://api.typesafe.ai/v1/systemone",
  timeout_ms = 8000,
  retry = 1,
  retry_delay_ms = 500,
  deny_threshold = 0.85,
  damage_deny = 2.5,
  opaque_action = "deny",
  cutoffs = nil,
  ask_deny_threshold = nil,
  ask_cutoffs = nil,
  always_deny_patterns = {
    "rm%s+%-rf%s+/",
    "%.ssh/id_",
    "%.aws/credentials",
    "^sudo%s",
    "%ssudo%s",
    "^doas%s",
    "%sdoas%s",
    "%-%-remote%-",
    "%-%-server%s",
    "%$NVIM%f[%W]",
    "NVIM_LISTEN_ADDRESS",
  },
  max_state_bytes = 4000,
  ask_state_bytes = 16000,
  audit_limit = 500,
  on_verdict = nil,
}

M.installed = false
M.install_error = nil

-- Frozen at setup(). Every entry reads config through effective(), so a later
-- assignment to M.config (from eval_lua, say) changes nothing the classifier
-- does. Before setup() runs there is nothing to freeze and M.config is used.
local snapshot = nil
local original_eval_lua_identity

function M.is_original_eval_lua(definition)
  return original_eval_lua_identity ~= nil and type(definition) == "table"
    and definition.identity == original_eval_lua_identity
end

function M.effective()
  return vim.deepcopy(snapshot or M.config)
end

local DEFAULT_AUDIT_LIMIT = M.config.audit_limit

function M.setup(opts)
  assert(opts == nil or type(opts) == "table", "straps_classifier: setup options must be a table")
  opts = vim.deepcopy(opts or {})
  local best_effort = opts.best_effort
  if best_effort == nil and snapshot then best_effort = snapshot.best_effort end
  assert(best_effort == nil or best_effort == false or type(best_effort) == "table",
    "straps_classifier: best_effort must be false or an options table")
  if type(best_effort) == "table" then
    local policy = require("straps_classifier.best_effort")
    policy.validate(best_effort)
    best_effort = vim.deepcopy(best_effort)
    if best_effort.max_request_bytes == nil then best_effort.max_request_bytes = policy.DEFAULT_MAX_REQUEST_BYTES end
    opts.best_effort = best_effort
  end
  local best_enabled = type(best_effort) == "table"
  if M.setup_ran then
    assert(best_enabled == (type(snapshot.best_effort) == "table"), "straps_classifier: best_effort mode switching requires restart")
    if best_enabled then
      assert(vim.deep_equal(best_effort, snapshot.best_effort), "straps_classifier: best_effort reconfiguration requires restart")
      assert(vim.deep_equal(vim.tbl_deep_extend("force", vim.deepcopy(snapshot), opts), snapshot),
        "straps_classifier: best_effort reconfiguration requires restart")
      return M
    end
  end
  assert(not best_enabled or opts.contextual == nil or opts.contextual == false,
    "straps_classifier: best_effort and contextual are mutually exclusive")
  local contextual = opts.contextual
  if contextual == nil and snapshot and type(snapshot.contextual) == "table" then contextual = snapshot.contextual; opts.contextual = vim.deepcopy(contextual) end
  assert(contextual == nil or contextual == false or type(contextual) == "table", "straps_classifier: contextual must be false or an options table")
  if type(contextual) == "table" then
    assert(contextual.enabled == true, "straps_classifier: contextual requires enabled=true")
    local allowed = { enabled = true, disclosure = true, route = true, limits = true, defect_threshold = true, thresholds = true }
    for key in pairs(contextual) do assert(allowed[key], "straps_classifier: unknown contextual option " .. tostring(key)) end
    require("straps_classifier.bootstrap").validate(contextual)
  end
  local enabled = type(contextual) == "table"
  if M.setup_ran then
    assert(enabled == (type(snapshot.contextual) == "table"), "straps_classifier: contextual mode switching requires restart")
    if enabled then
      assert(vim.deep_equal(contextual, snapshot.contextual), "straps_classifier: contextual reconfiguration requires restart")
      return M
    end
  end
  local optional = { cutoffs = "table", ask_cutoffs = "table", ask_deny_threshold = "number", on_verdict = "function", contextual = enabled and "table" or "boolean" }
  optional.best_effort = best_enabled and "table" or "boolean"
  for key, value in pairs(opts) do
    local expected = optional[key] or (M.config[key] ~= nil and type(M.config[key]))
    assert(expected, "straps_classifier: unknown option " .. tostring(key))
    assert(type(value) == expected, "straps_classifier: invalid type for " .. key)
    if expected == "number" then
      assert(value == value and math.abs(value) < math.huge and value >= 0,
        "straps_classifier: " .. key .. " must be finite and nonnegative")
    elseif expected == "string" then
      assert(value ~= "", "straps_classifier: " .. key .. " must be nonempty")
    end
  end
  for _, key in ipairs({ "timeout_ms", "retry", "retry_delay_ms", "max_state_bytes", "ask_state_bytes", "audit_limit" }) do
    local value = opts[key]
    if value ~= nil then
      assert(value % 1 == 0 and (key == "retry" or key == "audit_limit" or value > 0),
        "straps_classifier: " .. key .. " must be an integer in range")
    end
  end
  assert(opts.opaque_action == nil or opts.opaque_action == "deny" or opts.opaque_action == "log",
    "straps_classifier: opaque_action must be deny or log")
  for _, key in ipairs({ "cutoffs", "ask_cutoffs" }) do
    for name, value in pairs(opts[key] or {}) do
      assert(type(name) == "string" and type(value) == "number" and value == value and math.abs(value) < math.huge and value >= 0,
        "straps_classifier: " .. key .. " requires string keys and finite nonnegative numbers")
    end
  end
  if opts.always_deny_patterns then
    assert(vim.islist(opts.always_deny_patterns), "straps_classifier: always_deny_patterns must be a list")
    for index, rule in ipairs(opts.always_deny_patterns) do
      local path = "straps_classifier: always_deny_patterns[" .. index .. "]"
      assert(type(rule) == "string" or type(rule) == "table", path .. " must be a string or a rule table")
      local pattern, label = rule, nil
      if type(rule) == "table" then
        pattern, label = rule.pattern or rule[1], rule.label
      end
      assert(type(pattern) == "string", path .. ".pattern must be a string (use pattern or [1])")
      assert(label == nil or type(label) == "string", path .. ".label must be a string")
      local ok, err = pcall(string.find, "", pattern)
      assert(ok, path .. ".pattern must be a valid Lua pattern: " .. tostring(err))
    end
  end
  if tonumber(opts.audit_limit) and tonumber(opts.audit_limit) < 1 then
    vim.notify(("straps_classifier: audit_limit must be at least 1 (got %s); using %d")
      :format(tostring(opts.audit_limit), DEFAULT_AUDIT_LIMIT), vim.log.levels.ERROR)
    opts.audit_limit = nil
  end
  local registry = require("straps.registry")
  if best_enabled then
    assert(not enabled and M.config.contextual == false, "straps_classifier: best_effort and contextual are mutually exclusive")
    assert(registry.trusted_setup_allowed(), "straps_classifier: best_effort setup must precede sessions and guard freeze")
    assert(best_effort.unattended ~= true or require("straps.permission_review").mode() == "deferred",
      "straps_classifier: unattended needs permission_review = \"deferred\"; a modal prompt cannot be declined")
    require("straps_classifier.presence").install()
    if registry.trusted_default_tools then
      for _, definition in ipairs(registry.trusted_default_tools()) do
        if definition.name == "tool.eval_lua" then
          original_eval_lua_identity = definition.identity
          break
        end
      end
    end
  end
  if enabled then
    assert(registry.trusted_setup_allowed(), "straps_classifier: contextual setup must precede sessions and guard freeze")
    M.config = vim.tbl_deep_extend("force", M.config, opts)
    snapshot = vim.deepcopy(M.config)
    M.setup_ran = true
    local ok, result = pcall(require("straps_classifier.bootstrap").setup, snapshot.contextual)
    M.installed, M.install_error = ok, not ok and tostring(result) or nil
    if not ok then error(result) end
    M.contextual_status = result
    return M
  end
  local base = vim.deepcopy(snapshot or M.config)
  base.best_effort = best_effort or false
  M.config = vim.tbl_deep_extend("force", base, opts)
  M.setup_ran = true
  snapshot = vim.deepcopy(M.config)

  local entries = require("straps_classifier.entries")

  entries.register()

  if registry.guards_frozen() then
    M.installed = false
    M.install_error = "the guard chain was already frozen when setup() ran"
    vim.notify(
      "straps_classifier: the guard chain froze before setup() ran, so"
        .. " tool calls in this Neovim are NOT classified. Install eagerly from"
        .. " stdpath('config')/straps/init.lua, then restart.",
      vim.log.levels.ERROR)
    return M
  end

  local ok, err = pcall(entries.register_guard)
  if not ok then
    M.installed = false
    M.install_error = tostring(err)
    vim.notify("straps_classifier: guard install failed: " .. tostring(err),
      vim.log.levels.ERROR)
    return M
  end

  M.installed = true
  M.install_error = nil
  return M
end

--- Whether the classifier is actually in front of tool calls right now, for a
--- statusline or a quick :lua check.
function M.status()
  if type(M.effective().contextual) == "table" then
    return { setup_ran = M.setup_ran == true, installed = M.installed, install_error = M.install_error,
      contextual = require("straps_classifier.bootstrap").status() }
  end
  local cfg = M.effective()
  local adapter = type(cfg.best_effort) == "table" and require("straps_classifier.adapter").resolve(cfg.best_effort, cfg) or nil
  local key_ok, key_err
  if adapter and adapter.name == "anthropic" then
    local base_url, err = require("straps_classifier.adapter").anthropic_credentials()
    key_ok, key_err = base_url ~= nil, err
  elseif adapter and adapter.name == "openai" then
    local cred, err = require("straps_classifier.adapter").openai_credentials(nil, false)
    key_ok, key_err = cred ~= nil, err
  else
    key_ok, key_err = pcall(function()
      return require("straps.registry").call("fn.typesafe_api_key")
    end)
    if key_ok and (type(key_err) ~= "string" or key_err == "") then
      key_ok, key_err = false, "fn.typesafe_api_key returned no key"
    end
  end
  return {
    setup_ran = M.setup_ran == true,
    installed = M.installed,
    install_error = M.install_error,
    adapter = adapter and adapter.name or "typesafe",
    model = adapter and adapter.model or cfg.model,
    api_key = key_ok,
    api_key_error = not key_ok and tostring(key_err) or nil,
    second_judge = adapter and require("straps_classifier.second_judge").status(cfg.best_effort, cfg) or nil,
  }
end

--- status() as lines plus the vim.log.levels value they warrant.
function M.status_report()
  local s = M.status()
  local lines, level = {}, vim.log.levels.INFO
  if not s.setup_ran then
    lines[#lines + 1] = "straps_classifier: setup() has not run; tool calls are NOT classified"
    return lines, vim.log.levels.WARN, s
  end
  lines[#lines + 1] = "straps_classifier: installed: " .. tostring(s.installed)
  if s.install_error then
    lines[#lines + 1] = "error:     " .. s.install_error .. "; tool calls are NOT classified"
    level = vim.log.levels.ERROR
  end
  if s.contextual then
    lines[#lines + 1] = "contextual: opt-in; legacy classifier chain bypassed"
    for _, dependency in ipairs(s.contextual.missing or {}) do
      lines[#lines + 1] = "unavailable dependency: " .. dependency
      level = vim.log.levels.WARN
    end
    if s.contextual.unavailable then lines[#lines + 1] = "unassessed: " .. s.contextual.unavailable end
    return lines, level, s
  end
  lines[#lines + 1] = "adapter:   " .. tostring(s.adapter) .. " (" .. tostring(s.model) .. ")"
  if s.api_key then
    lines[#lines + 1] = "api key:   resolves"
  else
    lines[#lines + 1] = "api key:   MISSING; calls requiring an assessment are denied: " .. s.api_key_error
    level = math.max(level, vim.log.levels.WARN)
  end
  local judge = s.second_judge
  if judge then
    lines[#lines + 1] = "2nd judge: " .. judge.name .. " (" .. judge.model .. ")" .. (judge.api_key and "" or "; NO LOGIN: risky calls are denied. "
      .. "Log in with :StrapsLogin " .. judge.name .. " or set best_effort.second_judge = false")
    if not judge.api_key then level = math.max(level, vim.log.levels.WARN) end
  end
  return lines, level, s
end

--- Open the audit buffer (straps://classifier).
function M.audit()
  return require("straps_classifier.audit").open()
end

return M
