local helpers = require("tests.helpers")
local responses = require("tests.contextual_responses")
local root, core = helpers.root, helpers.straps_root
local plugin, registry, standing_file
local function options()
  return { contextual = { enabled = true, route = { provider_config = { provider = "openai", openai_model = "chosen" },
    max_output_tokens = 1000, max_response_bytes = 65536, timeout_ms = 1000 },
    limits = { max_bytes = 131072, max_depth = 40, max_items = 10000 }, defect_threshold = 0.8,
    thresholds = { positive_threshold = 0.9, conflict_threshold = 0.8 },
    disclosure = { approved = true, provider_id = "openai", revision = "adopted",
      allowed_classes = { public = true, project = true, unknown = true }, inspect = function() return "clear" end } } }
end
local function sent()
  local result = {}
  for _, request in ipairs(helpers.curl.requests()) do
    local ok, body = pcall(vim.json.decode, request.stdin or "")
    local decoded, payload = false, nil
    if ok and type(body) == "table" and type(body.input) == "table" and body.input[1] then decoded, payload = pcall(vim.json.decode, body.input[1].content) end
    if decoded and type(payload) == "table" and payload.operation then result[#result + 1] = { model = body.model, payload = payload } end
  end
  return result
end
local function requests()
  local result = {}
  for _, request in ipairs(sent()) do result[#result + 1] = request.payload end
  return result
end
local function reset_straps()
  for name in pairs(package.loaded) do
    if name == "straps" or name:match("^straps%.") or name:match("^straps_classifier") then package.loaded[name] = nil end
  end
end
local function boot(opts)
  return plugin.setup(opts or options())
end
local function adoption_prompt()
  assert(vim.wait(3000, function() return type(vim.fn.maparg("y", "n", false, true).callback) == "function" end, 5))
end
local function flow(opts, previous, synthesized)
  local run = {}
  require("straps.contextual_human").attach("plugin", function(value) run.callbacks = value end)
  boot(opts)
  _G.contextual_flow_gate = function(ctx)
    run.result = { registry.gate_tool("path_info", { paths = { root } }, ctx, { confirm = function() return true end }) }
  end
  registry.define({ name = "hook.on_run_start", kind = "hook", source = "return function(ctx) _G.contextual_flow_gate(ctx) end" })
  run.buf = run.callbacks.construct()
  if previous then
    run.callbacks.steer(run.buf, previous, function() end)
    adoption_prompt()
    vim.fn.maparg("y", "n", false, true).callback()
    assert(vim.wait(3000, function()
      local value = require("straps.authorization").snapshot(run.buf)
      return value and #value.adopted > 0
    end, 5), "first adoption must finish")
    run.previous = vim.deepcopy(require("straps.authorization").snapshot(run.buf).events)
    run.callbacks.reset(run.buf)
  end
  run.callbacks.steer(run.buf, "Inspect the local project", function() end)
  assert(vim.wait(3000, function() return type(vim.fn.maparg("y", "n", false, true).callback) == "function" end, 5))
  vim.fn.maparg("y", "n", false, true).callback()
  assert(vim.wait(3000, function()
    local value = require("straps.authorization").snapshot(run.buf)
    return value and #value.adopted > 0
  end, 5), "adoption must finish")
  if synthesized then
    assert(vim.wait(3000, function() return require("straps.authorization").snapshot(run.buf).status == "active" end, 5), "synthesis must finish")
  end
  run.snapshot = require("straps.authorization").snapshot(run.buf)
  require("straps.state").seed_user(run.buf, "Inspect the local project")
  require("straps.loop").start(run.buf)
  assert(vim.wait(5000, function() return run.result ~= nil and not require("straps.loop").running(run.buf) end, 5), "gate must run")
  run.callbacks.authorization(run.buf, 1, false)
  run.description = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
  _G.contextual_flow_gate = nil
  return run
end
before_each(function()
  reset_straps()
  vim.cmd("only")
  vim.env.OPENAI_API_KEY = "sandbox-openai-key"
  helpers.curl.reset()
  helpers.curl.respond(responses.responder(root))
  standing_file = vim.fn.tempname()
  vim.fn.writefile({ "project rules" }, standing_file)
  helpers.setup({ layers = { editor = false }, instructions_files = { standing_file } })
  registry = require("straps.registry")
  plugin = require("straps_classifier")
  local mutation = vim.env.BOOTSTRAP_MUTATION
  if mutation and mutation ~= "" then
    local substitutions = {
      assessment_original = { 'payload = { sources = payload, spec = labeled(snapshot.spec, "project")', 'payload = { sources = {}, spec = labeled(snapshot.spec, "project")' },
      revision = { 'instruction_revision = snapshot.epoch', 'instruction_revision = snapshot.epoch + 1' },
      discovery = { 'discover = require("straps.instructions").discover,', '' },
      limits = { 'limits = copy(held.limits), disclosure = copy(held.disclosure)', 'limits = nil, disclosure = copy(held.disclosure)' },
    }
    local change = assert(substitutions[mutation])
    local text = table.concat(vim.fn.readfile(root .. "/lua/straps_classifier/bootstrap.lua"), "\n")
    local first, last = assert(text:find(change[1], 1, true))
    package.loaded["straps_classifier.bootstrap"] = assert(loadstring(text:sub(1, first - 1) .. change[2] .. text:sub(last + 1)))()
  end
end)
after_each(function()
  _G.contextual_flow_gate, _G.contextual_key_read = nil, nil
  _G.bootstrap_actor, _G.bootstrap_gate = nil, nil
  _G.bootstrap_override_actor, _G.bootstrap_override_confirm, _G.bootstrap_override_before = nil, nil, nil
  _G.bootstrap_override_result, _G.bootstrap_override_guard = nil, nil
  vim.cmd("silent! only")
  vim.cmd("enew!")
  local current = vim.api.nvim_get_current_buf()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if buf ~= current then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
  end
  vim.env.OPENAI_API_KEY = nil
  vim.fn.delete(standing_file)
end)
it("defaults to legacy and rejects mode switching", function()
  local entries = require("straps_classifier.entries")
  local register, calls = entries.register, 0
  entries.register = function(...) calls = calls + 1; return register(...) end
  plugin.setup()
  entries.register = register
  assert.equals(false, plugin.effective().contextual)
  assert.equals(1, calls)
  local ok, err = pcall(plugin.setup, options())
  assert.is_false(ok)
  assert.is_truthy(tostring(err):find("contextual mode switching requires restart", 1, true))
end)
it("installs the contextual lifecycle without replacing ordinary confirmation or another guard", function()
  registry.define({ name = "hook.confirm", kind = "hook", source = "return function() return false, 'ordinary confirmation' end" })
  registry.define({ name = "hook.guard.other", kind = "hook", source = "return function() return false, 'other guard' end" })
  local confirm, guard = registry.get("hook.confirm"), registry.get("hook.guard.other")
  boot()
  assert.same(confirm, registry.get("hook.confirm"))
  assert.same(guard, registry.get("hook.guard.other"))
  assert.is_nil(registry.get("hook.guard.classifier"))
  assert.is_nil(registry.get("fn.typesafe"))
  assert.same({ installed = true, dependencies_ready = true, disclosure_approved = true, missing = {} }, plugin.status().contextual)
  assert.has_error(function() plugin.setup({ contextual = false }) end)
  assert.equals(plugin, plugin.setup({ contextual = vim.deepcopy(plugin.effective().contextual) }))
end)
it("refuses late installation before recording setup", function()
  registry.define({ name = "tool.sample", kind = "tool", source = "return function() end" })
  registry.freeze_guards()
  local ok, err = pcall(plugin.setup, options())
  assert.is_false(ok)
  assert.is_truthy(tostring(err):find("contextual setup must precede sessions and guard freeze", 1, true))
  assert.is_false(plugin.status().setup_ran)
  assert.is_false(plugin.effective().contextual)
end)
it("reports status without reading TypeSafe credentials", function()
  boot()
  local reads = 0
  _G.contextual_key_read = function() reads = reads + 1 end
  registry.define({ name = "fn.typesafe_api_key", kind = "fn", source = "return function() _G.contextual_key_read() return 'key' end" })
  assert.is_table(plugin.status().contextual)
  assert.equals(0, reads)
  assert.equals(0, #helpers.curl.requests())
end)
for _, case in ipairs({
  { "provider", { provider_id = "other" } },
}) do
  it("sends nothing to the provider when the disclosure " .. case[1] .. " does not match the route", function()
    local opts = options()
    opts.contextual.disclosure = vim.tbl_extend("force", opts.contextual.disclosure, case[2])
    local run = flow(opts)
    assert.equals("pending", run.snapshot.status)
    assert.is_false(run.result[1])
    assert.equals(0, #helpers.curl.requests())
  end)
end
it("synthesizes from the adopted task and standing instructions, then denies the call unassessed for unapproved sensitivity", function()
  local run = flow(nil, nil, true)
  assert.equals("active", run.snapshot.status)
  local payloads = requests()
  assert.same({ "extract_task", "check_synthesis" }, { payloads[1].operation, payloads[2].operation })
  assert.equals("chosen", sent()[1].model)
  local expected = {}
  for _, id in ipairs(run.snapshot.adopted) do expected[id] = true end
  for _, source in ipairs(run.snapshot.standing.sources) do expected[source.id] = true end
  local cited, standing_text = {}, nil
  for id, source in pairs(payloads[1].evidence.sources) do
    cited[id] = true
    if source.text and source.text:find("project rules", 1, true) then standing_text = source.text end
  end
  assert.same(expected, cited)
  assert.is_truthy(standing_text)
  assert.equals(payloads[1].schema.task_id, run.snapshot.task_id)
  assert.equals(payloads[1].schema.instruction_revision, run.snapshot.instruction_revision)
  assert.is_false(run.result[1])
  assert.is_truthy(run.description:find('detail = "unapproved sensitivity', 1, true))
  assert.equals(2, #sent())
end)
local function production_override_fixture()
  reset_straps()
  helpers.setup({ layers = { editor = false }, permission_review = "modal" })
  registry = require("straps.registry")
  plugin = require("straps_classifier")
  vim.g.loaded_straps = nil
  vim.cmd("source " .. vim.fn.fnameescape(core .. "/plugin/straps.lua"))
  local opts = options()
  opts.contextual.disclosure = nil
  plugin.setup(opts)
  assert.is_true(plugin.status().contextual.dependencies_ready)
  local fixture = { actor_calls = 0, bodies = 0, confirms = 0, results = {}, notifications = {} }
  local loop, state = require("straps.loop"), require("straps.state")
  fixture.loop, fixture.state = loop, state
  function fixture.refresh_results()
    fixture.results = {}
    for _, block in ipairs(state.list_blocks(fixture.buf)) do
      if block.kind == "tool_result" then
        fixture.results[#fixture.results + 1] = table.concat(vim.api.nvim_buf_get_lines(fixture.buf, block.first_lnum - 1, block.last_lnum, false), "\n")
      end
    end
    return #fixture.results
  end
  _G.bootstrap_override_actor = function(_, ctx)
    fixture.actor_calls = fixture.actor_calls + 1
    if fixture.busy then return ctx.await(function(resolve) fixture.release = resolve end) end
    if fixture.actor_calls == 1 then
      return { content = { { type = "tool_use", id = "denied-path-info", name = "path_info",
        input = { paths = { core } } } }, stop_reason = "tool_use", complete = true }
    end
    ctx.emit({ type = "text_delta", text = "done" })
    return { content = { { type = "text", text = "done" } }, stop_reason = "end_turn", complete = true }
  end
  _G.bootstrap_override_confirm = function() fixture.confirms = fixture.confirms + 1; return not fixture.confirm_refusal, "ordinary confirmation refused" end
  _G.bootstrap_override_before = function() fixture.bodies = fixture.bodies + 1 end
  _G.bootstrap_override_result = function(_, _, result) fixture.results[#fixture.results + 1] = result end
  _G.bootstrap_override_guard = function() return not fixture.guard_refusal, "independent guard refused" end
  registry.define({ name = "fn.provider", kind = "fn", source = "return function(...) return _G.bootstrap_override_actor(...) end" })
  registry.define({ name = "hook.confirm", kind = "hook", source = "return function(...) return _G.bootstrap_override_confirm(...) end" })
  registry.define({ name = "hook.before_tool", kind = "hook", source = "return function(...) return _G.bootstrap_override_before(...) end" })
  registry.define({ name = "hook.after_tool", kind = "hook", source = "return function(...) return _G.bootstrap_override_result(...) end" })
  registry.define({ name = "hook.guard.workflow", kind = "hook", source = "return function(...) return _G.bootstrap_override_guard(...) end" })
  vim.cmd("Straps")
  fixture.buf = vim.api.nvim_get_current_buf()
  vim.cmd("StrapsSteer Inspect the local project")
  assert.is_true(vim.wait(3000, function() return type(vim.fn.maparg("y", "n", false, true).callback) == "function" end, 5))
  vim.fn.maparg("y", "n", false, true).callback()
  assert.is_true(vim.wait(3000, function()
    local value = require("straps.authorization").snapshot(fixture.buf)
    return value and #value.adopted > 0
  end, 5))
  if state.last_user_text(fixture.buf) ~= "Inspect the local project" then state.seed_user(fixture.buf, "Inspect the local project") end
  loop.start(fixture.buf)
  assert.is_true(vim.wait(3000, function() return fixture.refresh_results() == 1 and not loop.running(fixture.buf) end, 5),
    "initial denial must finish: " .. vim.inspect(fixture.results))
  assert.equals(0, fixture.bodies)
  assert.equals(0, fixture.confirms)
  assert.is_truthy(fixture.results[1]:find(":StrapsAuthorization 1", 1, true))
  return fixture
end

local function request_override(fixture)
  require("straps.ui").show_session(fixture.buf, "none")
  vim.cmd("StrapsAuthorization! 1")
end

local function accept_override(fixture)
  assert.is_true(vim.wait(3000, function()
    local lines = vim.api.nvim_buf_get_lines(0, 0, 1, false)
    return lines[1] == "Consent: inspect the complete request before choosing."
      and type(vim.fn.maparg("y", "n", false, true).callback) == "function"
  end, 5), "exact consent display must appear")
  vim.fn.maparg("y", "n", false, true).callback()
  assert.is_true(vim.wait(3000, function() return fixture.refresh_results() == 2 end, 5), "fresh replay must finish")
end

it("replays a shipped denial through command bang and actual consent while authority remains pending", function()
  local fixture = production_override_fixture()
  request_override(fixture)
  accept_override(fixture)
  assert.equals(1, fixture.bodies)
  assert.equals(1, fixture.confirms)
  local snapshot = require("straps.authorization").snapshot(fixture.buf)
  assert.equals("pending", snapshot.status)
  assert.is_nil(snapshot.spec)
  assert.is_truthy(fixture.results[2]:find(core, 1, true))
  assert.equals(2, fixture.actor_calls)
end)

for _, refusal in ipairs({ "guard", "confirm" }) do
  it("retains the independent " .. refusal .. " refusal on the actual command replay", function()
    local fixture = production_override_fixture()
    fixture[refusal .. "_refusal"] = true
    request_override(fixture)
    if refusal == "confirm" then
      accept_override(fixture)
    else
      assert.is_true(vim.wait(3000, function()
        if fixture.refresh_results() == 2 then return true end
        local lines = vim.api.nvim_buf_get_lines(0, 0, 1, false)
        if lines[1] == "Consent: inspect the complete request before choosing." then
          vim.fn.maparg("y", "n", false, true).callback()
        end
        return fixture.refresh_results() == 2
      end, 5))
    end
    assert.equals(0, fixture.bodies)
    assert.equals(refusal == "confirm" and 1 or 0, fixture.confirms)
    assert.is_truthy(fixture.results[2]:find(refusal == "confirm" and "ordinary confirmation refused" or "independent guard refused", 1, true))
  end)
end


it("reports busy replay refusal and permits the same decision after the actor becomes idle", function()
  local fixture = production_override_fixture()
  fixture.busy = true
  fixture.state.append(fixture.buf, "user", nil, "Continue inspection")
  fixture.loop.start(fixture.buf)
  assert.is_true(vim.wait(3000, function() return type(fixture.release) == "function" end, 5))
  local notify = vim.notify
  finally(function() vim.notify = notify end)
  vim.notify = function(message) fixture.notifications[#fixture.notifications + 1] = message end
  request_override(fixture)
  vim.notify = notify
  local reported = false
  for _, message in ipairs(fixture.notifications) do if message:find("replay requires an idle actor", 1, true) then reported = true end end
  fixture.busy = false
  fixture.release({ content = { { type = "text", text = "done" } }, stop_reason = "end_turn", complete = true })
  assert.is_true(vim.wait(3000, function() return not fixture.loop.running(fixture.buf) end, 5))
  request_override(fixture)
  accept_override(fixture)
  assert.equals(1, fixture.bodies)
  assert.is_true(reported, "command bang must report an idle-actor refusal")
end)

it("denies a trusted adopted production family for unapproved disclosure without a provider request", function()
  reset_straps()
  helpers.setup({ layers = { editor = false } })
  registry = require("straps.registry")
  plugin = require("straps_classifier")
  local callbacks
  require("straps.contextual_human").attach("plugin", function(value) callbacks = value end)
  local actor_calls, result = 0
  local opts = options()
  opts.contextual.disclosure = nil
  plugin.setup(opts)
  assert.is_true(plugin.status().contextual.dependencies_ready)
  _G.bootstrap_actor = function(_, ctx)
    actor_calls = actor_calls + 1
    require("straps.loop").stop(ctx.bufnr)
    return { blocks = {}, stop_reason = "end_turn", complete = true }
  end
  registry.define({ name = "fn.provider", kind = "fn", source = "return function(...) return _G.bootstrap_actor(...) end" })
  registry.define({ name = "hook.confirm", kind = "hook", source = "return function() return true end" })
  registry.define({ name = "tool.sample", kind = "tool", source = "return function() error('body executed') end" })
  local loop = require("straps.loop")
  _G.bootstrap_gate = function(ctx)
    result = { registry.gate_tool("sample", {}, ctx, { confirm = function() return registry.call("hook.confirm") end }) }
  end
  registry.define({ name = "hook.on_run_start", kind = "hook", source = "return function(ctx) _G.bootstrap_gate(ctx) end" })
  local buf = callbacks.construct()
  callbacks.steer(buf, "Inspect the local project", function() end)
  assert.is_true(vim.wait(3000, function()
    return type(vim.fn.maparg("y", "n", false, true).callback) == "function"
  end, 5))
  vim.fn.maparg("y", "n", false, true).callback()
  assert.is_true(vim.wait(3000, function()
    local value = require("straps.authorization").snapshot(buf)
    return value and #value.adopted > 0
  end, 5))
  assert.is_true(registry.call("hook.confirm"))
  require("straps.state").seed_user(buf, "Inspect the local project")
  loop.start(buf)
  assert.is_true(vim.wait(3000, function() return result ~= nil and not loop.running(buf) end, 5))
  assert.is_false(result[1])
  assert.equals("contextual authorization denied; inspect with :StrapsAuthorization 1", result[2])
  callbacks.authorization(buf, 1, false)
  local description = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
  assert.is_truthy(description:find('failure = "provider disclosure unapproved"', 1, true))
  assert.equals(0, #helpers.curl.requests())
  assert.equals(1, actor_calls)
  _G.bootstrap_actor, _G.bootstrap_gate = nil, nil
end)
it("adopts configured extra instructions with the production prompt discovery snapshot", function()
  local extra = vim.fn.tempname()
  local text = "Configured extra instruction from disk"
  vim.fn.writefile({ text }, extra)
  local disk_text = text .. "\n"
  local unsaved = vim.fn.bufadd(extra)
  vim.fn.bufload(unsaved)
  vim.api.nvim_buf_set_lines(unsaved, 0, -1, false, { "Unsaved instruction must not become authority" })
  local buf
  local ok, failure = xpcall(function()
    reset_straps()
    helpers.setup({ layers = { editor = false }, instructions_files = { extra } })
    registry = require("straps.registry")
    plugin = require("straps_classifier")
    local callbacks
    require("straps.contextual_human").attach("plugin", function(value) callbacks = value end)
    local opts = options()
    opts.contextual.disclosure = nil
    plugin.setup(opts)
    assert.is_true(plugin.status().contextual.dependencies_ready)
    buf = callbacks.construct()
    assert.is_truthy(require("straps.state").parse(buf).system:find(text, 1, true))
    local expected = require("straps.instructions").discover()
    local source = expected.sources[#expected.sources]
    assert.equals(extra, source.path)
    assert.equals(disk_text, source.text)
    callbacks.steer(buf, "Inspect the configured project rules", function() end)
    assert.is_true(vim.wait(3000, function()
      return type(vim.fn.maparg("y", "n", false, true).callback) == "function"
    end, 5))
    local displayed = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), "\n")
    assert.is_truthy(displayed:find(extra, 1, true))
    assert.is_truthy(displayed:find(text, 1, true))
    assert.is_nil(displayed:find("Unsaved instruction must not become authority", 1, true))
    vim.fn.maparg("y", "n", false, true).callback()
    assert.is_true(vim.wait(3000, function()
      local value = require("straps.authorization").snapshot(buf)
      return value and #value.adopted == 1
    end, 5), "production adoption must accept the same configured instructions as the prompt")
    local adopted = require("straps.authorization").snapshot(buf)
    assert.same(expected, adopted.standing)
    assert.equals("pending", adopted.status)
    assert.is_nil(adopted.spec)
    assert.is_true(require("straps.provider").contextual_validate_prompt(buf, adopted.standing))
  end, debug.traceback)
  if buf and vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
  vim.bo[unsaved].modified = false
  vim.fn.delete(extra)
  assert.is_true(ok, failure)
end)
it("sends no event from a reset task to synthesis", function()
  local run = flow(nil, "Publish the release draft", true)
  local previous = {}
  for _, event in ipairs(run.previous) do previous[event.id] = true end
  assert.is_true(next(previous) ~= nil)
  for _, id in ipairs(run.snapshot.adopted) do assert.is_nil(previous[id], id) end
  local extracts = vim.tbl_filter(function(p) return p.operation == "extract_task" end, requests())
  assert.equals(2, #extracts)
  local cited = extracts[2].evidence.sources
  for id in pairs(previous) do assert.is_nil(cited[id], id) end
  for id, source in pairs(cited) do
    assert.is_nil(vim.json.encode(source):find("Publish the release draft", 1, true), id)
  end
end)
