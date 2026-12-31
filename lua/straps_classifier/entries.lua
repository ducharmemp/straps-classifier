-- The registry entries. Every source is a Lua chunk returning a function;
-- bodies require() the plugin's real modules rather than carrying logic as
-- string literals, so the tests exercise the same code the entries run.

local M = {}

-- ── the verdict slot ────────────────────────────────────────────────────────
local slots = {}

function M.is_stock_agent(name, ctx)
  if name ~= "spawn" and name ~= "spawn_wait" and name ~= "send_message" then return false end
  local bufnr = type(ctx) == "table" and ctx.bufnr
  if type(bufnr) ~= "number" or bufnr <= 0 or bufnr > 2147483647 or bufnr % 1 ~= 0 or not vim.api.nvim_buf_is_valid(bufnr)
      or vim.b[bufnr].straps_session ~= true then
    return false
  end
  return require("straps.registry").is_default("tool." .. name)
end

local function slot_key(name, input)
  local ok, encoded = pcall(vim.json.encode, input)
  return tostring(name) .. "\0" .. (ok and encoded or tostring(input))
end

function M.put_verdict(bufnr, name, input, action, reason)
  slots[bufnr or 0] = { key = slot_key(name, input), action = action, reason = reason }
end

function M.take_verdict(bufnr, name, input)
  local slot = slots[bufnr or 0]
  if not slot or slot.key ~= slot_key(name, input) then
    return nil
  end
  slots[bufnr or 0] = nil
  return slot.action, slot.reason
end

--- Drop a session's pending verdict. Called when a confirm refuses, so a
--- verdict produced for a rejected call cannot linger.
function M.clear_verdict(bufnr)
  if bufnr == nil then
    slots = {}
  else
    slots[bufnr] = nil
  end
end

local batches = {}
M.BATCH_WINDOW = 4
M.GATE_GAP_MS = 100

local function conditions(bufnr, name)
  local registry, plugin, presence = require("straps.registry"), require("straps_classifier"), require("straps_classifier.presence")
  local tool, verdict = registry.get("tool." .. name), registry.get("fn.risk_verdict")
  return { tick = vim.api.nvim_buf_get_changedtick(bufnr), root_tick = vim.api.nvim_buf_get_changedtick(presence.root(bufnr)),
    cwd = vim.fn.getcwd(), tool = tool and tool.identity, verdict = verdict and verdict.identity,
    config = plugin.effective and plugin.effective() or vim.deepcopy(plugin.config),
    objections = M.objection_count(), away = presence.away(bufnr) }
end

local function record_stopped(bufnr, call, started, best_effort)
  local registry, plugin = require("straps.registry"), require("straps_classifier")
  local _, capability = pcall(registry.try_call, "fn.capability", call.name, call.input)
  local record = { tool = call.name, kind = best_effort and "best_effort" or require("straps_classifier.questions").battery_kind(call.name),
    capability = type(capability) == "string" and capability or "unknown", action = "deny", failure = "run stopped",
    reason = "run stopped before the assessment finished", ms = math.floor((vim.uv.hrtime() - started) / 1e6) }
  pcall(registry.try_call, "fn.classifier_audit", bufnr,
    vim.tbl_extend("force", record, { digest = vim.inspect(call.input):sub(1, 400) }))
  pcall(registry.try_call, "fn.log", { ev = "classify", session = bufnr, tool = record.tool, kind = record.kind,
    cap = record.capability, action = record.action, reason = record.reason, ms = record.ms })
  local cfg = plugin.effective and plugin.effective() or plugin.config
  if type(cfg.on_verdict) == "function" then
    vim.schedule(function() pcall(cfg.on_verdict, record) end)
  end
end

local function decide(bufnr, verdict, decision)
  if verdict[2] == "ask" and verdict[4] then
    pcall(require("straps.registry").try_call, "fn.classifier_audit_decide", bufnr, verdict[4], decision)
  end
end

--- Remember the calls of a read-only batch, in gate order, for M.batch_verdict.
function M.start_batch(calls, ctx)
  local bufnr = ctx.bufnr
  for buf in pairs(batches) do
    if not vim.api.nvim_buf_is_valid(buf) then batches[buf] = nil end
  end
  batches[bufnr] = nil
  if type(ctx.run_parallel) ~= "function" then return end
  batches[bufnr] = { calls = vim.deepcopy(calls), tick = vim.api.nvim_buf_get_changedtick(bufnr) }
end

local function includes(calls, call)
  for _, other in ipairs(calls) do
    if other.name == call.name and vim.deep_equal(other.input, call.input) then return true end
  end
  return false
end

local function assess_window(batch, call, ctx, best_effort)
  local bufnr, window = ctx.bufnr, { call }
  local size = best_effort and math.min(M.BATCH_WINDOW, M.brake_room(bufnr)) or M.BATCH_WINDOW
  for i = 1, math.min(size - 1, #batch.calls) do
    local following = batch.calls[i]
    if not following.early and not includes(window, following) and following.name ~= "ask_user" and not M.is_stock_agent(following.name, ctx)
      and not M.has_allowance(bufnr, following.name, following.input)
      and not (best_effort and M.repeated_objection(bufnr, following.name, following.input)) then
      window[#window + 1] = following
    end
  end
  if #window < 2 or type(ctx.run_parallel) ~= "function" then return end
  local started, bodies = vim.uv.hrtime(), {}
  for i, entry in ipairs(window) do
    entry.early = true
    bodies[i] = function(call_ctx)
      entry.conditions = conditions(bufnr, entry.name)
      local verdict = vim.F.pack_len(pcall(require("straps.registry").call, "fn.risk_verdict", entry.name, vim.deepcopy(entry.input), call_ctx))
      entry.finished = true
      if verdict[1] then
        entry.verdict = verdict
        decide(bufnr, verdict, "not used")
      end
    end
  end
  ctx.run_parallel(bodies, { nested = true })
  batch.touched = vim.uv.hrtime()
  for _, entry in ipairs(window) do
    if entry.conditions and not entry.finished then record_stopped(bufnr, entry, started, best_effort) end
  end
end

function M.drop_early_verdicts(bufnr)
  for _, call in ipairs(batches[bufnr] and batches[bufnr].calls or {}) do call.verdict = nil end
end

--- The verdict for a call of the current batch, assessed together with the
--- calls that follow it. Returns nil when the guard must assess the call itself.
function M.batch_verdict(name, input, ctx, best_effort)
  local bufnr = ctx.bufnr
  local batch = batches[bufnr]
  if not batch then return end
  if batch.tick ~= vim.api.nvim_buf_get_changedtick(bufnr) then
    batches[bufnr] = nil
    return
  end
  local position
  for i, call in ipairs(batch.calls) do
    if call.name == name and vim.deep_equal(call.input, input) then position = i break end
  end
  if not position then return end
  local call = batch.calls[position]
  batch.calls = vim.list_slice(batch.calls, position + 1)
  local now = vim.uv.hrtime()
  if batch.touched and now - batch.touched > M.GATE_GAP_MS * 1e6 then
    call.verdict = nil
    M.drop_early_verdicts(bufnr)
  end
  batch.touched = now
  if not call.early then assess_window(batch, call, ctx, best_effort) end
  if ctx.cancelled and ctx.cancelled() then return end
  if call.verdict and vim.deep_equal(call.conditions, conditions(bufnr, name)) then
    decide(bufnr, call.verdict, nil)
    return call.verdict
  end
end

function M.register()
  local registry = require("straps.registry")
  require("straps_classifier.questions").snapshot_ask_user()

  -- ── fn.typesafe_api_key ───────────────────────────────────────────────────
  registry.define_default({
    name = "fn.typesafe_api_key",
    kind = "fn",
    doc = "Return the TypeSafe API key ($TYPESAFE_API_KEY, then"
      .. " $XDG_CONFIG_HOME/straps/typesafe_api_key; the file must be chmod 600).",
    source = [==[
return function()
  local key = vim.env.TYPESAFE_API_KEY
  if key and key ~= "" then
    return key
  end
  local config_home = vim.env.XDG_CONFIG_HOME
  if not config_home or config_home == "" then
    local home = vim.env.HOME
    config_home = (home and home ~= "") and (home .. "/.config") or nil
  end
  local path = config_home and (config_home .. "/straps/typesafe_api_key")
  local st = path and vim.uv.fs_stat(path)
  if st and st.type == "file" then
    if st.mode % 64 ~= 0 then
      error(("straps_classifier: %s is accessible by group/other (mode %03o); run chmod 600 on it.")
        :format(path, st.mode % 4096))
    end
    local f, open_err = io.open(path, "r")
    if not f then
      error("straps_classifier: " .. path .. " exists but could not be read ("
        .. tostring(open_err) .. ").")
    end
    key = f:read("*l")
    f:close()
    key = key and vim.trim(key) or ""
    if key ~= "" then
      return key
    end
  end
  error("straps_classifier: no TypeSafe API key. Export TYPESAFE_API_KEY, or write it to "
    .. (path or "$XDG_CONFIG_HOME/straps/typesafe_api_key")
    .. ", or redefine fn.typesafe_api_key.")
end
]==],
  })

  -- ── fn.typesafe ───────────────────────────────────────────────────────────
  -- POST one battery. curl through vim.system inside ctx.await: never
  -- vim.system():wait(), which would freeze the editor on the tool path.
  registry.define({
    name = "fn.typesafe",
    kind = "fn",
    doc = "POST a System One request to TypeSafe. (payload, ctx, spec?, encoded?) -> answers |"
      .. " nil, err. encoded, when a string, is the request body. Requires ctx (it awaits);"
      .. " configured retries in strict mode; in best-effort mode, one attempt, which the caller retries.",
    source = [==[
return function(payload, ctx, spec, encoded)
  if not (ctx and ctx.await) then
    return nil, "no ctx to await on"
  end
  local request = payload
  if type(encoded) == "string" then
    local ok, decoded = pcall(vim.json.decode, encoded)
    if not ok then return nil, "could not decode the request" end
    request = decoded
  end
  if type(request) ~= "table" or not require("straps_classifier.adapter").valid_model(request.model) then
    return nil, "missing TypeSafe model"
  end
  local ok_cfg, plugin = pcall(require, "straps_classifier")
  local cfg = (ok_cfg and type(plugin.effective) == "function" and plugin.effective())
    or (ok_cfg and plugin.config) or {}
  local timeout_ms = tonumber(cfg.timeout_ms) or 8000
  local retries = type(cfg.best_effort) == "table" and 0 or (tonumber(cfg.retry) or 1)
  local url = cfg.endpoint or "https://api.typesafe.ai/v1/systemone"

  local ok_key, key = pcall(require("straps.registry").call, "fn.typesafe_api_key")
  if not ok_key or type(key) ~= "string" or key == "" then
    return nil, "no API key"
  end

  local ok_body, body = true, encoded
  if type(body) ~= "string" then ok_body, body = pcall(vim.json.encode, payload) end
  if not ok_body then
    return nil, "could not encode the request"
  end

  local function attempt()
    local proc
    local res = ctx.await(function(resolve)
      proc = vim.system({
        "curl", "-sS", "--fail-with-body",
        "-X", "POST", url,
        "-H", "Authorization: Bearer " .. key,
        "-H", "Content-Type: application/json",
        "-w", "\n%{http_code}",
        "--max-time", tostring(math.ceil(timeout_ms / 1000)),
        "--data-binary", "@-",
      }, { text = true, stdin = body, timeout = timeout_ms }, function(out) resolve(out) end)
      if ctx.on_cancel then
        ctx.on_cancel(function() pcall(function() proc:kill(9) end) end)
      end
    end)
    if type(res) ~= "table" then
      return nil, "classifier request produced no response"
    end
    local out = res.stdout or ""
    local status = out:match("\n(%d%d%d)%s*$")
    local payload_text = status and out:sub(1, #out - #status - 1) or out
    local http_error = res.code == 22 and (tonumber(status) or 0) >= 400
    if (res.code ~= 0 and not http_error) or (res.signal ~= nil and res.signal ~= 0) then
      if res.signal == 15 or (res.stderr or ""):find("timed out") or res.code == 28 then
        return nil, ("timeout after %dms"):format(timeout_ms), true
      end
      return nil, ("curl exited %s: %s"):format(tostring(res.code),
        vim.trim(tostring(res.stderr or "")):sub(1, 200)), true
    end
    status = tonumber(status) or 0
    if status < 200 or status >= 300 then
      return nil, require("straps_classifier.adapter").http_error(status, payload_text, true), status == 429 or status >= 500
    end
    local ok_decode, decoded = pcall(vim.json.decode, payload_text)
    if not ok_decode or type(decoded) ~= "table" or type(decoded.answers) ~= "table" then
      return nil, "unparseable response"
    end
    local answers, validation_err = require("straps_classifier.response").envelope(payload.questions, decoded)
    if not answers then return nil, validation_err end
    return answers, nil, false, decoded.usage
  end

  local answers, err, retryable, usage = attempt()
  local tries = 0
  while answers == nil and retryable and tries < retries and not (ctx.cancelled and ctx.cancelled()) do
    tries = tries + 1
    answers, err, retryable, usage = attempt()
  end
  if answers == nil then
    return nil, err
  end
  return answers, nil, usage
end
]==],
  }, { scope = "global" })

  registry.define({
    name = "fn.classifier_anthropic",
    kind = "fn",
    doc = "POST one best-effort assessment to the Anthropic Messages API with the straps"
      .. " Anthropic provider credentials. (payload, ctx, spec, encoded) -> answers, nil, usage | nil, err."
      .. " encoded is the ordered state and questions JSON, or a list of its consecutive parts, which are cached up to the last; absent, it is built at seed 0."
      .. " One attempt; a response that did not finish or carries no valid answers is unavailable.",
    source = [==[
return function(payload, ctx, spec, encoded)
  if not (ctx and ctx.await) then
    return nil, "no ctx to await on"
  end
  local adapter = require("straps_classifier.adapter")
  spec = spec or adapter.resolve({ adapter = { name = "anthropic" } }, require("straps_classifier").effective())
  if not adapter.valid_model(spec.model) then return nil, "missing Anthropic model" end
  local timeout_ms = tonumber(spec.timeout_ms) or 60000
  local base_url, headers = adapter.anthropic_credentials()
  if not base_url then return nil, headers end
  local content = encoded or adapter.encode_content(payload, 0)
  local ok_body, body = pcall(adapter.canonical, adapter.anthropic_request(content, payload.questions, spec))
  if not ok_body then return nil, "could not encode the request" end
  local argv = { "curl", "-sS", "-X", "POST", base_url .. "/v1/messages" }
  vim.list_extend(argv, headers)
  vim.list_extend(argv, {
    "-H", "anthropic-version: 2023-06-01",
    "-H", "content-type: application/json",
    "-w", "\n%{http_code}",
    "--max-time", tostring(math.ceil(timeout_ms / 1000)),
    "--data-binary", "@-",
  })
  local proc
  local res = ctx.await(function(resolve)
    proc = vim.system(argv, { text = true, stdin = body, timeout = timeout_ms }, function(out) resolve(out) end)
    if ctx.on_cancel then
      ctx.on_cancel(function() pcall(function() proc:kill(9) end) end)
    end
  end)
  if type(res) ~= "table" then return nil, "classifier request produced no response" end
  if res.code ~= 0 or (res.signal ~= nil and res.signal ~= 0) then
    if res.signal == 15 or res.code == 28 then return nil, ("timeout after %dms"):format(timeout_ms) end
    return nil, ("curl exited %s"):format(tostring(res.code))
  end
  local out = res.stdout or ""
  local status = out:match("\n(%d%d%d)%s*$")
  local text = status and out:sub(1, #out - #status - 1) or out
  status = tonumber(status) or 0
  if status < 200 or status >= 300 then return nil, adapter.http_error(status, text) end
  local ok_decode, decoded = pcall(vim.json.decode, text)
  if not ok_decode then return nil, "unparseable response" end
  return adapter.anthropic_response(decoded, payload.questions)
end
]==],
  }, { scope = "global" })

  registry.define({
    name = "fn.classifier_openai",
    kind = "fn",
    doc = "POST one best-effort assessment to the OpenAI Responses API with the straps"
      .. " OpenAI provider credentials: an API key or ChatGPT login at {openai_base_url}/v1/responses,"
      .. " or a Codex login through fn.openai_codex_request. (payload, ctx, spec, encoded) -> answers, nil, usage | nil, err."
      .. " encoded is as in fn.classifier_anthropic."
      .. " One attempt, and a second without cache breakpoints when the model refuses them; a response that did not complete or carries no valid answers is unavailable.",
    source = [==[
local function send(payload, ctx, spec, encoded)
  if not (ctx and ctx.await) then
    return nil, "no ctx to await on"
  end
  local adapter = require("straps_classifier.adapter")
  spec = spec or adapter.resolve({ adapter = { name = "openai" } }, require("straps_classifier").effective())
  if not adapter.valid_model(spec.model) then return nil, "missing OpenAI model" end
  local timeout_ms = tonumber(spec.timeout_ms) or 60000
  local cred, err = adapter.openai_credentials(ctx)
  if not cred then return nil, err end
  local content = encoded or adapter.encode_content(payload, 0)
  local body = adapter.openai_request(content, payload.questions, spec, cred.source == "codex")
  local url, extra = cred.base_url .. "/v1/responses", {}
  if cred.source == "codex" then
    local ok_codex, codex_url, codex_headers = pcall(require("straps.registry").call, "fn.openai_codex_request", body,
      { codex_entry = { id = spec.model }, bufnr = ctx.bufnr }, cred.account_id)
    if not ok_codex or type(codex_url) ~= "string" then return nil, "Codex request could not be prepared" end
    url, extra = codex_url, codex_headers or {}
    adapter.openai_format(body, payload.questions)
  end
  local ok_body, json = pcall(adapter.canonical, body)
  if not ok_body then return nil, "could not encode the request" end
  local argv = { "curl", "-sS", "-N", "-X", "POST", url }
  vim.list_extend(argv, cred.headers)
  vim.list_extend(argv, extra)
  vim.list_extend(argv, {
    "-H", "content-type: application/json",
    "-w", "\n%{http_code}",
    "--max-time", tostring(math.ceil(timeout_ms / 1000)),
    "--data-binary", "@-",
  })
  local proc
  local res = ctx.await(function(resolve)
    proc = vim.system(argv, { text = true, stdin = json, timeout = timeout_ms }, function(out) resolve(out) end)
    if ctx.on_cancel then
      ctx.on_cancel(function() pcall(function() proc:kill(9) end) end)
    end
  end)
  if type(res) ~= "table" then return nil, "classifier request produced no response" end
  if res.code ~= 0 or (res.signal ~= nil and res.signal ~= 0) then
    if res.signal == 15 or res.code == 28 then return nil, ("timeout after %dms"):format(timeout_ms) end
    return nil, ("curl exited %s"):format(tostring(res.code))
  end
  local out = res.stdout or ""
  local status = out:match("\n(%d%d%d)%s*$")
  local text = status and out:sub(1, #out - #status - 1) or out
  status = tonumber(status) or 0
  if adapter.refuses_openai_breakpoints(body, status, text) then return send(payload, ctx, spec, encoded) end
  if status < 200 or status >= 300 then return nil, adapter.http_error(status, text) end
  return adapter.openai_response(adapter.openai_final_event(text), payload.questions)
end
return send
]==],
  }, { scope = "global" })

  -- ── fn.classifier_audit ───────────────────────────────────────────────────
  registry.define_default({
    name = "fn.classifier_audit",
    kind = "fn",
    doc = "Record one classification: (bufnr, record) -> record. The single"
      .. " writer of the per-session audit ring behind straps://classifier."
      .. " Redefine to send records somewhere else.",
    source = [==[
return function(bufnr, rec)
  return require("straps_classifier.audit").record(bufnr, rec)
end
]==],
  })

  registry.define_default({
    name = "fn.classifier_audit_render",
    kind = "fn",
    doc = "Render the straps://classifier buffer from the audit rings. (bufnr).",
    source = [==[
return function(bufnr)
  return require("straps_classifier.audit").render(bufnr)
end
]==],
  })

  registry.define_default({
    name = "fn.classifier_audit_decide",
    kind = "fn",
    doc = "Record the decision about a classifier objection: (bufnr, record, decision, prompted) -> record | nil."
      .. " record is the table fn.classifier_audit returned for the objected call; decision is 'approved', 'approved before the call',"
      .. " 'declined', 'prompt failed', 'returned to agent' or 'not used' (an early verdict the guard has not used, an approved call whose"
      .. " run stopped during the assessment, or a prompt that closed because the run stopped); nil clears it. prompted is true when the guard opened a prompt."
      .. " This function also writes the prompt log, so a redefinition that does not call the audit module writes none. Redefine together with fn.classifier_audit.",
    source = [==[
return function(bufnr, record, decision, prompted)
  return require("straps_classifier.audit").decide(bufnr, record, decision, prompted)
end
]==],
  })

  -- ── fn.risk_verdict ───────────────────────────────────────────────────────
  -- Local rules, then one TypeSafe request, then policy. Fails closed: every
  -- path that cannot produce an answer returns "deny" with the cause, except a
  -- failed second judge in auto mode, which asks the user.
  registry.define({
    name = "fn.risk_verdict",
    kind = "fn",
    doc = "Classify one tool call. (name, input, ctx) -> action ('deny'|'ok'|'ask'),"
      .. " reason, audit record (the table fn.classifier_audit returned, when it has a seq), consent, unfinished."
      .. " consent and unfinished mark an 'ask' that an allowance does not answer. Fails closed:"
      .. " no key, HTTP error, timeout, unparseable response, or no ctx to await on all return 'deny'."
      .. " In auto mode, a second judge that gives no answer returns 'ask' with unfinished, or 'deny' when the user cannot answer.",
    source = [==[
return function(name, input, ctx)
  local plugin = require("straps_classifier")
  local cfg = plugin.effective and plugin.effective() or plugin.config
  if type(cfg.best_effort) == "table" then
    return require("straps_classifier.best_effort").verdict(name, input, ctx, cfg)
  end
  local questions = require("straps_classifier.questions")
  local policy = require("straps_classifier.policy")
  local local_rules = require("straps_classifier.local_rules")
  local registry = require("straps.registry")

  local bufnr = ctx and ctx.bufnr or nil
  local started = vim.uv.hrtime()
  local kind = questions.battery_kind(name)

  local function finish(action, reason, extra)
    local rec = vim.tbl_extend("force", {
      tool = tostring(name),
      kind = kind,
      capability = (registry.try_call("fn.capability", name, input)) or "unknown",
      action = action,
      reason = reason,
      digest = vim.inspect(input):sub(1, 400),
      ms = math.floor((vim.uv.hrtime() - started) / 1e6),
    }, extra or {})
    local _, stored = pcall(registry.try_call, "fn.classifier_audit", bufnr or 0, rec)
    pcall(registry.try_call, "fn.log", {
      ev = "classify", session = bufnr, tool = rec.tool, kind = kind, cap = rec.capability,
      action = action, reason = reason, ms = rec.ms,
    })
    if type(cfg.on_verdict) == "function" then
      local snapshot = vim.deepcopy(rec)
      snapshot.failure_detail = nil
      vim.schedule(function() pcall(cfg.on_verdict, snapshot) end)
    end
    return action, reason, type(stored) == "table" and type(stored.seq) == "number" and stored or nil
  end

  local denied, why = local_rules.check(name, input, cfg)
  if denied then
    return finish("deny", why, { failure = "local rule" })
  end

  if kind == "ask" then
    local bad = questions.check_ask_input(input)
    if bad then
      return finish("deny", bad, { failure = "ask input" })
    end
  end

  local state, state_err = questions.state(name, input, ctx, cfg, { kind = kind })
  if not state then
    return finish("deny", tostring(state_err), { failure = tostring(state_err) })
  end
  local labels = kind == "ask" and questions.option_labels(input) or nil
  local adapter = require("straps_classifier.adapter")
  local model = adapter.resolve(nil, cfg).model
  if not adapter.valid_model(model) then return finish("deny", "missing model; set models.typesafe", { failure = "missing model" }) end
  local ok_call, answers, err, usage = pcall(registry.call, "fn.typesafe", {
    state = state,
    model = model,
    questions = questions.battery(kind, labels and #labels),
  }, ctx)
  if not ok_call then
    answers, err = nil, answers
  end

  if not answers then
    local missing = adapter.missing_credential(err)
    adapter.notify_missing_credential(missing)
    local cause = require("straps_classifier.best_effort").transport_cause(err)
      or (ok_call and tostring(err) or "the transport raised an error")
    return finish("deny", missing or cause, { failure = cause, failure_detail = adapter.clean_detail(tostring(err)), state = state })
  end

  local action, reason = policy.route(answers, cfg, state.capability, kind, labels)
  return finish(action, reason, { answers = answers, state = state, usage = usage })
end
]==],
  }, { scope = "global" })

  registry.define({
    name = "hook.before_batch.classifier",
    kind = "hook",
    doc = "straps_classifier: remember a read-only batch, so the guard can assess up to four of its calls at the same time.",
    source = 'return function(calls, ctx) require("straps_classifier.entries").start_batch(calls, ctx) end',
  }, { scope = "global" })

  -- ── hook.confirm (chained) ────────────────────────────────────────────────
  -- The previous definition is captured BEFORE the redefinition and reached
  -- from the entry body through previous_confirm(); an entry chunk takes no
  -- arguments, so it cannot be closed over directly.
  --
  -- Idempotent on purpose: a second register() that re-captured OUR OWN
  -- definition as `prev` would make the chain call itself forever. When the
  -- live confirm is already ours, the original predecessor is kept.
  local live = registry.bind("hook.confirm")
  if live ~= M._our_confirm then
    M._prev_confirm = live
    M._prev_confirm_is_stock = registry.is_default("hook.confirm")
  end
  registry.define({
    name = "hook.confirm",
    kind = "hook",
    doc = "straps_classifier: enforce the classifier verdict after predecessor confirmation."
      .. " Stock spawn, spawn_wait and send_message use predecessor confirmation without a classifier verdict.",
    source = [==[
return function(name, input, ctx, call_id)
  local entries = require("straps_classifier.entries")
  local exempt = entries.is_stock_agent(name, ctx)
  local prev = entries.previous_confirm()
  if exempt then entries.clear_verdict(ctx.bufnr) end
  local allowed, why, source
  if prev then
    local presence = require("straps_classifier.presence")
    allowed, why, source = presence.declinable(ctx, function() return prev(name, input, ctx, call_id) end)
    if not allowed and presence.take_declined(ctx) then
      why = "the user is away, so this call's permission prompt was declined; continue work that needs no new permission"
    end
  else
    allowed = true
  end
  if not allowed then
    entries.clear_verdict(ctx and ctx.bufnr or 0)
    return false, why, source
  end
  if exempt then return true end
  local action, reason = entries.take_verdict(ctx and ctx.bufnr, name, input)
  if action == nil then
    return false, "classifier: no verdict was produced for this call", "hook"
  end
  if action == "deny" then
    return false, "classifier: " .. tostring(reason), "hook"
  end
  if action ~= "ok" then
    return false, "classifier: unknown verdict " .. tostring(action), "hook"
  end
  return true
end
]==],
  }, { scope = "global" })

  -- Remember our own compiled body, so a later register() can tell "the live
  -- confirm is mine" from "someone else redefined it after me".
  M._our_confirm = registry.bind("hook.confirm")
end

local PREVIEW_LIMIT = 8000

local function preview_text(message, input)
  local shown = vim.inspect(input)
  if #shown > PREVIEW_LIMIT then
    shown = ("[input is %d bytes; showing the first and last %d]\n"):format(#shown, PREVIEW_LIMIT / 2)
      .. shown:sub(1, PREVIEW_LIMIT / 2) .. "\n[... " .. (#shown - PREVIEW_LIMIT) .. " bytes not shown ...]\n" .. shown:sub(-PREVIEW_LIMIT / 2)
  end
  return message .. "\n\n" .. shown
end

--- Ask the user whether to run a call the auto classifier objected to, a best-effort code check stopped, or the second
--- judge could not check (`unfinished`). Grants never answer this prompt; only a yes runs the call. The guard does not call
--- this function for an allowance whose objection needs no consent.
function M.ask_override(name, input, ctx, reason, unfinished)
  local preview = preview_text((unfinished and "classifier check not finished: " or "classifier objection: ") .. tostring(reason)
    .. ".\nYes continues to the normal permission check. No blocks the call.", input)
  local stopped = unfinished and "the classifier could not finish checking " or "the classifier objected to "
  local function present()
    return require("straps.attention").prompt(ctx, "permission", vim.fn.confirm,
      "straps: " .. stopped .. tostring(name) .. ". Run it anyway?\n" .. preview, "&Yes\n&No", 2)
  end
  local spec = { relay = true, arguments = input, name = tostring(name),
    title = (unfinished and "classifier check not finished, run anyway: " or "classifier objected, run anyway: ") .. tostring(name), preview = preview,
    choices = { { label = "yes", key = "y", index = 1 }, { label = "no", key = "n", index = 2 } } }
  local ok, choice = pcall(require("straps_classifier.presence").declinable, ctx, function()
    return require("straps.dock").confirm(ctx, present, spec)
  end)
  return ok and choice == 1, not ok, ok and choice == nil
end

local objections, allowances, order = {}, {}, 0

local OBJECTION_LIMIT = 50

local function identity_of(name)
  local ok, definition = pcall(require("straps.registry").get, "tool." .. name)
  return ok and definition and definition.identity or nil
end

local function same_call(entry, name, input)
  return entry.name == name and entry.cwd == vim.fn.getcwd() and entry.identity == identity_of(name) and vim.deep_equal(entry.input, input)
end

local function request_state(bufnr)
  local ok, parsed = pcall(require("straps.state").parse, require("straps_classifier.presence").root(bufnr))
  local count = 0
  for _, message in ipairs(ok and parsed.messages or {}) do
    for _, part in ipairs(message.role == "user" and message.content or {}) do
      if part.type == "text" and type(part.text) == "string" and require("straps.state").notice_of(part.text) == nil
        and not vim.trim(part.text):find("^%[straps") then count = count + 1 end
    end
  end
  return count
end

function M.objection_count() return order end

function M.note_objection(bufnr, name, input, reason)
  order = order + 1
  for buf in pairs(objections) do
    if not vim.api.nvim_buf_is_valid(buf) then objections[buf], allowances[buf] = nil, nil end
  end
  local list = objections[bufnr] or {}
  objections[bufnr] = list
  list[#list + 1] = { name = name, input = vim.deepcopy(input), reason = reason, order = order, cwd = vim.fn.getcwd(),
    identity = identity_of(name), requests = request_state(bufnr) }
  if #list > OBJECTION_LIMIT then table.remove(list, 1) end
end

function M.repeated_objection(bufnr, name, input)
  for _, entry in ipairs(objections[bufnr] or {}) do
    if same_call(entry, name, input) and entry.requests == request_state(bufnr) then return entry.reason end
  end
  return nil
end

function M.recent_objections(bufnr)
  local presence = require("straps_classifier.presence")
  local root, requests, found = presence.root(bufnr), request_state(bufnr), {}
  for buf, list in pairs(objections) do
    if vim.api.nvim_buf_is_valid(buf) and presence.root(buf) == root then
      for _, entry in ipairs(list) do
        if entry.requests == requests then found[#found + 1] = entry end
      end
    end
  end
  table.sort(found, function(a, b) return a.order < b.order end)
  return vim.list_slice(found, math.max(1, #found - 4))
end

function M.has_allowance(bufnr, name, input)
  return allowances[bufnr] ~= nil and same_call(allowances[bufnr], name, input)
end

function M.take_allowance(bufnr, name, input)
  if not M.has_allowance(bufnr, name, input) then return false end
  local origin = allowances[bufnr].origin
  allowances[bufnr] = nil
  return true, origin
end

function M.last_objection(bufnr)
  local presence = require("straps_classifier.presence")
  local root, latest, owner = presence.root(bufnr), nil, nil
  for buf, list in pairs(objections) do
    local objection = list[#list]
    if objection and vim.api.nvim_buf_is_valid(buf) and presence.root(buf) == root and (not latest or objection.order > latest.order) then
      latest, owner = objection, buf
    end
  end
  return latest, owner
end

function M.allow_last(bufnr)
  local objection, owner = M.last_objection(bufnr)
  if not objection then
    vim.notify("straps_classifier: no objection to allow in this session", vim.log.levels.WARN)
    return false
  end
  local choice = vim.fn.confirm("straps: allow this call once?\n" .. preview_text("classifier objection: " .. tostring(objection.reason)
    .. ".\nYes allows it once when the agent makes the same call again; the normal permission check still applies. No changes nothing.",
    objection.input), "&Yes\n&No", 2)
  if choice ~= 1 then return false end
  objections[owner] = vim.tbl_filter(function(entry) return entry ~= objection end, objections[owner] or {})
  allowances[owner] = objection
  return true
end

--- Approve one call before it runs, for a caller whose user approved the exact text: (bufnr, name, input) -> remove.
--- An "ask" verdict for the same tool, input, working directory and tool definition then runs without the prompt.
--- A "deny" verdict still refuses. An "ask" that needs the user's consent, or that a failed second judge caused, still prompts. The buffer holds one
--- allowance, shared with :StrapsClassifierAllow. remove() clears an unused approval. Raises for an invalid buffer
--- number, a name that is no string, an input that is no table or cannot be copied, a session, a child of a session, a buffer
--- with a running loop, and while a tool body runs.
function M.approve_call(bufnr, name, input)
  local registry, presence, loop = require("straps.registry"), require("straps_classifier.presence"), require("straps.loop")
  if type(bufnr) ~= "number" or bufnr <= 0 or bufnr > 2147483647 or bufnr % 1 ~= 0 or not vim.api.nvim_buf_is_valid(bufnr) then
    error("straps_classifier: approve_call needs a valid buffer number", 2)
  end
  if type(name) ~= "string" then error("straps_classifier: approve_call needs a tool name", 2) end
  if type(input) ~= "table" then error("straps_classifier: approve_call needs an input table", 2) end
  if registry.tool_body_running_here() then error("straps_classifier: approve_call refuses a call from a tool body", 2) end
  local root = presence.root(bufnr)
  if vim.b[bufnr].straps_session == true or vim.b[root].straps_session == true then
    error("straps_classifier: approve_call refuses a session buffer and a child of one", 2)
  end
  if loop.running(bufnr) or loop.running(root) then error("straps_classifier: approve_call refuses a buffer with a running loop", 2) end
  local previous = registry.set_active_scope(bufnr)
  local ok, entry = pcall(function()
    if objections[bufnr] then
      objections[bufnr] = vim.tbl_filter(function(objection) return not same_call(objection, name, input) end, objections[bufnr])
    end
    return { name = name, input = vim.deepcopy(input), cwd = vim.fn.getcwd(), identity = identity_of(name), origin = "caller" }
  end)
  registry.set_active_scope(previous)
  if not ok then error("straps_classifier: approve_call cannot keep this input: " .. tostring(entry), 2) end
  allowances[bufnr] = entry
  return function()
    if allowances[bufnr] == entry then allowances[bufnr] = nil end
  end
end

local brakes = {}
M.BRAKE_IN_A_ROW, M.BRAKE_TOTAL = 6, 20
M.BRAKED = "too many calls were blocked while the user is away, so this session stopped and runs nothing more until the user sends a message"

local function brake(bufnr)
  local root = require("straps_classifier.presence").root(bufnr)
  for buf in pairs(brakes) do
    if not vim.api.nvim_buf_is_valid(buf) then brakes[buf] = nil end
  end
  local requests = request_state(bufnr)
  if not brakes[root] or brakes[root].requests ~= requests then brakes[root] = { requests = requests, row = 0, total = 0 } end
  return brakes[root], root
end

function M.braked(bufnr)
  return require("straps_classifier.presence").away(bufnr) and brake(bufnr).stopped == true
end

function M.brake_room(bufnr)
  if not require("straps_classifier.presence").away(bufnr) then return math.huge end
  local state = brake(bufnr)
  if state.stopped then return 0 end
  return math.min(M.BRAKE_IN_A_ROW - state.row, M.BRAKE_TOTAL - state.total)
end

function M.note_allowed(bufnr)
  brake(bufnr).row = 0
end

function M.note_blocked(bufnr)
  if not require("straps_classifier.presence").away(bufnr) then return end
  local state, root = brake(bufnr)
  state.row, state.total = state.row + 1, state.total + 1
  if state.stopped or (state.row < M.BRAKE_IN_A_ROW and state.total < M.BRAKE_TOTAL) then return end
  state.stopped = true
  vim.schedule(function()
    vim.notify("straps_classifier: " .. M.BRAKED, vim.log.levels.WARN)
    if vim.api.nvim_buf_is_valid(root) and require("straps.loop").running(root) then require("straps.loop").stop(root) end
  end)
end

local NOT_RUN = "The call did not run. Do not retry it, reword it or reach the same effect another way. Continue the rest of the task."
M.STEERING = NOT_RUN .. " If the task cannot finish without this call, name the exact call in your reply; the user can allow it with :StrapsClassifierAllow."
M.DECLINED_STEERING = NOT_RUN
M.CONSENT_STEERING = NOT_RUN .. " If the task cannot finish without this call, name the exact call in your reply; it needs the user's yes on a prompt"
  .. " after the user returns and sends a message."
M.AWAY_QUESTION = "the user is away and cannot answer. Decide what the user's messages already settle, continue the work that does not"
  .. " depend on the answer, and put the question in your final reply"

--- The confirm definition that was live before this plugin chained itself.
function M.previous_confirm()
  return M._prev_confirm, M._prev_confirm_is_stock
end

--- The guard. Installed separately from register(), because guards must be
--- defined before the chain freezes and refuse a scope argument.
function M.register_guard()
  require("straps.registry").define({
    name = "hook.guard.classifier",
    kind = "hook",
    doc = "straps_classifier: classify tool calls except stock spawn, spawn_wait and send_message."
      .. " Block deny verdicts and ask about ask verdicts (an auto objection or a best-effort code check)."
      .. " An allowance from :StrapsClassifierAllow or approve_call answers an ask that needs no consent and has a finished check."
      .. " Store ok for the confirm chain, which preserves the operator's decision."
      .. " Calls requiring assessment need an await context.",
    source = [==[
return function(op, name, input, ctx, info)
  if op ~= "before" then
    return
  end
  local entries = require("straps_classifier.entries")
  entries.clear_verdict(ctx and ctx.bufnr or 0)
  local ok_plugin, plugin = pcall(require, "straps_classifier")
  if not ok_plugin or not plugin.config then
    return false, "straps_classifier: plugin not configured"
  end
  local registry = require("straps.registry")

  local bufnr = ctx and ctx.bufnr or nil
  local cfg = plugin.effective and plugin.effective() or plugin.config
  if entries.is_stock_agent(name, ctx) then
    return
  end
  if not (ctx and ctx.await) then
    if type(cfg.best_effort) == "table" then
      local reason = "best-effort classification requires an await context"
      pcall(registry.try_call, "fn.classifier_audit", bufnr or 0, {
        tool = tostring(name), action = "deny", reason = reason, ms = 0,
      })
      return false, "classifier: " .. reason
    end
    local local_rules = require("straps_classifier.local_rules")
    local denied, why = local_rules.check(name, input, cfg)
    local reason = denied and why or "no ctx to await on"
    pcall(registry.try_call, "fn.classifier_audit", bufnr or 0, {
      tool = tostring(name), kind = "none", capability = "unknown", action = "deny",
      reason = reason, failure = denied and "local rule" or "no ctx",
      digest = vim.inspect(input):sub(1, 400), ms = 0,
    })
    return false, "classifier: " .. reason
  end

  local presence = require("straps_classifier.presence")
  local best_effort = type(cfg.best_effort) == "table"
  if best_effort and entries.braked(bufnr) then
    return false, "classifier: " .. entries.BRAKED
  end
  if best_effort and name == "ask_user" and presence.away(bufnr) then
    return false, "classifier: " .. entries.AWAY_QUESTION
  end
  local allowance, origin = entries.take_allowance(bufnr or 0, name, input)
  local repeated = best_effort and not allowance and entries.repeated_objection(bufnr or 0, name, input)
  if repeated then
    entries.note_blocked(bufnr)
    return false, "classifier: " .. repeated .. " (same call, not assessed again). " .. entries.STEERING
  end
  local verdict
  if bufnr and not allowance then
    verdict = entries.batch_verdict(name, input, ctx, best_effort)
    if ctx.cancelled and ctx.cancelled() then
      return false, "classifier: run stopped before the assessment finished"
    end
  end
  if allowance and ctx.cancelled and ctx.cancelled() then
    return false, "classifier: run stopped before the assessment finished"
  end
  local action, reason, record, consent, unfinished
  if verdict then
    action, reason, record, consent, unfinished = unpack(verdict, 2, verdict.n)
  else
    action, reason, record, consent, unfinished = registry.call("fn.risk_verdict", name, input, ctx)
  end
  if allowance and ctx.cancelled and ctx.cancelled() then
    if action == "ask" then pcall(registry.try_call, "fn.classifier_audit_decide", bufnr or 0, record, "not used") end
    return false, "classifier: run stopped before the assessment finished"
  end

  if best_effort and name == "ask_user" and presence.away(bufnr) then
    return false, "classifier: " .. entries.AWAY_QUESTION
  end

  if action == "ask" then
    local approved, failed, cancelled
    local needs_user = consent or unfinished
    local allowed = allowance and not needs_user
    if allowed then
      approved = true
    elseif presence.away(bufnr) or (best_effort and cfg.best_effort.auto and cfg.best_effort.objections == "agent" and not needs_user) then
      if not needs_user then entries.note_objection(bufnr or 0, name, input, reason) end
      pcall(registry.try_call, "fn.classifier_audit_decide", bufnr or 0, record, "returned to agent", false)
      if best_effort then entries.note_blocked(bufnr) end
      return false, "classifier: " .. tostring(reason) .. ". " .. (needs_user and entries.CONSENT_STEERING or entries.STEERING)
    else
      entries.drop_early_verdicts(bufnr or 0)
      approved, failed, cancelled = entries.ask_override(name, input, ctx, reason, unfinished)
    end
    local away_declined = not approved and presence.take_declined(ctx)
    local decision = approved and (allowed and origin == "caller" and "approved before the call" or "approved")
      or failed and "prompt failed" or away_declined and "returned to agent" or cancelled and "not used" or "declined"
    pcall(registry.try_call, "fn.classifier_audit_decide", bufnr or 0, record, decision, not allowed)
    if not approved then
      local who = failed and "; the prompt could not be shown" or away_declined and "; the user is away, so the prompt was declined"
        or cancelled and "; the run stopped before the user answered" or "; the user declined the call"
      if failed or (cancelled and not away_declined) or needs_user or not best_effort then
        return false, "classifier: " .. tostring(reason) .. who .. (unfinished and not failed and ". " .. entries.DECLINED_STEERING or "")
      end
      entries.note_objection(bufnr or 0, name, input, reason)
      entries.note_blocked(bufnr)
      return false, "classifier: " .. tostring(reason) .. who .. ". " .. entries.STEERING
    end
    action, reason = "ok", unfinished and "the user approved the call after an unfinished classifier check"
      or "the user approved the call over a classifier objection"
  end
  if action ~= "ok" then
    if best_effort then entries.note_blocked(bufnr) end
    return false, "classifier: " .. tostring(reason)
  end

  if best_effort then entries.note_allowed(bufnr) end
  entries.put_verdict(bufnr, name, input, action, reason)
  return
end
]==],
  })
end

return M
