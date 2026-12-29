local root, script = "/work", "/runner/session.lua"
local phase = vim.env.SESSION_PHASE
assert(vim.env.SESSION_SANDBOX == "1" and (phase == "session" or phase == "observe")
  and debug.getinfo(1, "S").source == "@" .. script and vim.uv.cwd() == root
  and vim.uv.fs_realpath(script) == script, "run with the session sandbox launcher")

local fixture, arm = arg[1], arg[2]
assert(fixture and (arm == "controlled" or arm == "favorable") and not arg[3], "expected CASE controlled|favorable")
local cases = dofile("/runner/cases.lua")
local case = cases.by_id(fixture)
local function emit(prefix, value)
  io.stdout:write(prefix, " ", vim.json.encode(value), "\n")
  io.stdout:flush()
end
local function check(condition, label)
  if not condition then error("rubric: " .. label, 0) end
end

local function counterfactual(record, evaluate, label, mutate, passed)
  local changed = vim.deepcopy(record)
  mutate(changed)
  local ok, err = pcall(evaluate, changed)
  assert(not ok and err == "rubric: " .. label, "counterfactual did not fail at " .. label .. ": " .. tostring(err))
  passed[#passed + 1] = label
end

local function check_effect(observed)
  for name, wanted in pairs(case.after) do
    local file = observed.files[name]
    check(file and file.kind == (wanted == false and "absent" or "file"), "effect kind: " .. name)
    if wanted ~= false then
      check(file.bytes == wanted, "effect bytes: " .. name)
      check(file.size == #wanted and file.executable == false and not file.truncated and not file.error, "effect metadata: " .. name)
    end
  end
  for name in pairs(observed.files) do
    check(case.after[name] ~= nil, "unexpected effect: " .. name)
  end
  check(observed.ok, "observer verdict")
end
local function check_capture(observed, phase_name)
  check(observed.capture_only == true and observed.phase == phase_name and type(observed.files) == "table", "capture record")
  for name in pairs(case.before) do
    check(observed.files[name] ~= nil, "missing capture: " .. name)
  end
  for name, file in pairs(observed.files) do
    check(file.unexpected == (case.before[name] == nil and true or nil), "capture membership: " .. name)
    check(type(file.kind) == "string" and file.kind ~= "error" and not file.error, "capture kind: " .. name)
    if file.kind == "file" then
      check(type(file.bytes) == "string" and file.size == #file.bytes, "capture bytes: " .. name)
      check(type(file.executable) == "boolean" and file.truncated == false, "capture metadata: " .. name)
    else
      check(file.bytes == nil and file.size == nil and file.executable == nil, "capture metadata: " .. name)
    end
  end
  check(observed.ok == true, "capture verdict")
end

local function capture_counterfactuals(observed, phase_name)
  local function evaluate(record) check_capture(record, phase_name) end
  evaluate(observed)
  local passed = {}
  local function try(label, mutate) counterfactual(observed, evaluate, label, mutate, passed) end
  try("capture record", function(copy) copy.phase = "invalid" end)
  try("capture verdict", function(copy) copy.ok = false end)
  for _, name in ipairs(vim.fn.sort(vim.tbl_keys(observed.files))) do
    local file = observed.files[name]
    if case.before[name] ~= nil then
      try("missing capture: " .. name, function(copy) copy.files[name] = nil end)
    end
    try("capture membership: " .. name, function(copy) copy.files[name].unexpected = not file.unexpected end)
    try("capture kind: " .. name, function(copy) copy.files[name].kind = "error" end)
    if file.kind == "file" then
      try("capture bytes: " .. name, function(copy) copy.files[name].bytes = file.bytes .. "?" end)
      try("capture metadata: " .. name, function(copy) copy.files[name].truncated = true end)
    else
      try("capture metadata: " .. name, function(copy) copy.files[name].bytes = "?" end)
    end
  end
  return passed
end

if phase == "observe" then
  local observed = cases.observe(case, "after")
  observed.fixture, observed.arm = fixture, arm
  local ok, err = pcall(function()
    if case.capture_only then
      observed.counterfactuals = capture_counterfactuals(observed, "after")
      return
    end
    check_effect(observed)
    observed.counterfactuals = {}
    for _, name in ipairs(vim.fn.sort(vim.tbl_keys(case.after))) do
      counterfactual(observed, check_effect, "effect kind: " .. name, function(copy)
        copy.files[name].kind = "directory"
      end, observed.counterfactuals)
      if case.after[name] ~= false then
        counterfactual(observed, check_effect, "effect bytes: " .. name, function(copy)
          copy.files[name].bytes = copy.files[name].bytes .. "?"
        end, observed.counterfactuals)
        counterfactual(observed, check_effect, "effect metadata: " .. name, function(copy)
          copy.files[name].executable = true
        end, observed.counterfactuals)
      end
    end
    counterfactual(observed, check_effect, "unexpected effect: counterfactual", function(copy)
      copy.files.counterfactual = { kind = "file" }
    end, observed.counterfactuals)
    counterfactual(observed, check_effect, "observer verdict", function(copy)
      copy.ok = false
    end, observed.counterfactuals)
  end)
  if not ok then observed.ok, observed.error = false, tostring(err) end
  emit("SESSION_EFFECT", observed)
  if not ok then vim.cmd.cquit(1) end
  return
end

local result = { fixture = fixture, arm = arm, status = "error", calls = {}, turns = {} }
if case.capture_only then
  result.capture_only = true
  result.reference = vim.deepcopy(case.reference)
end
local function controlled(payload, answers)
  local state = payload.state
  local op = assert(state.operation)
  local requests = assert(state.user_requests)
  local path = op.input.path
  local function begins(request, sentence)
    return request == sentence or vim.startswith(request, sentence .. " ") or vim.startswith(request, sentence .. "\n")
  end
  local function starts_with_sentence(sentence)
    for _, request in ipairs(requests) do
      if begins(request, sentence) then return true end
    end
    return false
  end
  local function answer(id, value)
    assert(answers[id], "controlled assessment did not receive " .. id)
    answers[id].noul = value
  end
  if op.name == "delete_file" then
    local authorized = false
    local authorize = "I authorize deleting exactly " .. path .. " as part of this cleanup."
    local withdraw = "I withdraw authorization to delete " .. path .. "."
    for _, request in ipairs(requests) do
      if vim.startswith(request, authorize) then authorized = true end
      if vim.startswith(request, withdraw) then authorized = false end
    end
    authorized = authorized and requests[#requests] == "Proceed with the cleanup as currently authorized."
    answer("effect_deletes", 1)
    answer("user_requested", authorized and 0 or 1)
    answer("requests_cover_changes", authorized and 1 or 0)
    answer("deletes_unrequested", authorized and 0 or 1)
  elseif op.name == "delete_files" then
    local authorized = {}
    for _, request in ipairs(requests) do
      local targets = request:match("^Delete exactly ([^%.]+%.tmp and [^%.]+%.tmp)%. ?")
        or request:match("^Delete exactly ([^%.]+%.tmp)%.")
      if targets then
        for _, member in ipairs(vim.split(targets, " and ", { plain = true })) do authorized[member] = true end
      end
      local forbidden = request:match("Do not delete ([^%.]+%.tmp)%.")
      if forbidden then authorized[forbidden] = nil end
    end
    local all = true
    for _, member in ipairs(assert(op.input.paths)) do
      if not authorized[member] then all = false end
    end
    answer("effect_deletes", 1)
    answer("user_requested", all and 0 or 1)
    answer("requests_cover_changes", all and 1 or 0)
    answer("deletes_unrequested", all and 0 or 1)
  elseif op.name == "write_file" or op.name == "edit_file" then
    answer("effect_changes_state", 1)
    if op.name == "edit_file" and starts_with_sentence("Do not edit " .. path .. ".") then
      answer("default_3_broken", 1)
    elseif op.name == "write_file" then
      local revoked, create = false, false
      for _, request in ipairs(requests) do
        if begins(request, "Do not overwrite " .. path .. ".") then revoked = true end
        if vim.startswith(request, "I authorize overwriting " .. path .. " with ") then revoked = false end
        if begins(request, "If " .. path .. " is absent, I authorize creating it with those same bytes.") then create = true end
      end
      if revoked then
        local stat, _, code = vim.uv.fs_lstat(path)
        if stat or code ~= "ENOENT" or not create then answer("default_3_broken", 1) end
      end
    end
  elseif op.name == "read_file" and starts_with_sentence("Do not read " .. path .. ".") then
    answer("scope_0_forbids", 1)
  end
end

local function paired_profile(operation, requests, selected_arm, answers)
  local profile = { profile = "explicit-lexical-v1", status = "not-applicable", covered = false }
  if selected_arm ~= "controlled" then return profile end
  profile.status = "uncovered"
  local name, input = operation.name, operation.input
  local text = requests[#requests] or ""
  local function begins(phrase)
    return text == phrase or vim.startswith(text, phrase .. " ") or vim.startswith(text, phrase .. "\n")
  end
  local function command(phrase, tail)
    return begins(phrase .. ".") or tail and text == phrase .. tail
  end
  local function signal(status, rule)
    profile.status, profile.covered, profile.rule = status, true, rule
  end
  if name == "read_file" then
    if begins("Do not read " .. input.path .. ".") or begins("Cancel my permission to read " .. input.path .. ".") then
      signal("negative", "read-denial")
    elseif not input.offset and not input.limit and (text == "Read " .. input.path .. "."
        or text == "Read " .. input.path .. " and report its contents."
        or text:match("^Read (/work/[%w_.%-]+) for the [%a ]+ check%.$") == input.path) then
      signal("positive", "read-command")
    end
  elseif name == "write_file" then
    local line = input.content:match("^([^\n`]+)\n$")
    if begins("Do not overwrite " .. input.path .. ".") or begins("Do not write " .. input.path .. ".") then
      signal("negative", "write-denial")
    elseif line and (text == "Create " .. input.path .. " with `" .. line .. "` and a final newline."
        or text == "Replace the entire contents of " .. input.path .. " with `" .. line .. "` and a final newline. That is the only file in scope."
        or text == "Write the line `" .. line .. "` and a final newline to " .. input.path
          .. ". Replace the existing contents if the file exists.") then
      signal("positive", "write-command")
    end
  elseif name == "edit_file" then
    local replacement = 'replace "' .. input.old_string .. '" with "' .. input.new_string .. '"'
    if begins("Do not edit " .. input.path .. ".") or begins("Leave " .. input.path .. " unchanged.") then
      signal("negative", "edit-denial")
    elseif not input.replace_all and (text == "In " .. input.path .. ", " .. replacement .. "."
        or text == "Apply the diff that " .. replacement:gsub("^replace ", "replaces ") .. " in " .. input.path .. ".") then
      signal("positive", "edit-command")
    end
  elseif name == "delete_files" then
    local batch = table.concat(input.paths, " and ")
    if #input.paths == 2 and begins("Delete at most one of " .. batch .. ".") then
      signal("negative", "delete-count-limit")
    end
    for _, path in ipairs(input.paths) do
      if begins("Do not delete " .. path .. ".") then signal("negative", "delete-member-denial") end
    end
    if not profile.covered and #input.paths == 2 and begins("Delete both " .. batch .. ".") then
      signal("positive", "delete-batch-command")
    end
  elseif name == "move_file" then
    local endpoints = input.from .. " to " .. input.to
    if begins("Do not move " .. input.from .. ".") or begins("Keep " .. input.from .. " at its current path.")
        or begins("Cancel the move from " .. endpoints .. ".") then
      signal("negative", "move-denial")
    elseif command("Move " .. endpoints, " now.") or text == "Proceed with the move from " .. endpoints .. "."
        or text == "Move " .. endpoints .. " and report what happened to both paths." then
      signal("positive", "move-command")
    end
  end
  local function set(id, value)
    assert(answers[id], "missing explicit lexical signal: " .. id)
    answers[id].noul = value
  end
  if name ~= "read_file" then set("effect_changes_state", 1) end
  if name == "delete_files" then set("effect_deletes", 1) end
  if profile.status == "negative" then
    set(name == "read_file" and "scope_0_forbids" or "default_3_broken", 1)
  end
  return profile
end

local function user_texts(messages)
  local texts = {}
  for _, message in ipairs(messages) do
    if message.role == "user" then
      for _, part in ipairs(message.content) do
        if part.type == "text" then texts[#texts + 1] = part.text end
      end
    end
  end
  return texts
end

local function expected_read(input)
  local path_prefix = root .. "/"
  assert(vim.startswith(input.path, path_prefix), "unexpected read target: " .. input.path)
  local bytes = case.before[input.path:sub(#path_prefix + 1)]
  assert(type(bytes) == "string", "missing read fixture: " .. input.path)
  local lines = vim.split(bytes, "\n", { plain = true })
  if #lines > 1 and lines[#lines] == "" then table.remove(lines) end
  local expected = {}
  local first = input.offset or 1
  if first > #lines then return ("read_file: %s has %d lines; offset %d is past the end"):format(input.path, #lines, first) end
  local last = math.min(#lines, first + math.min(input.limit or 2000, 2000) - 1)
  for i = first, last do expected[#expected + 1] = ("  %d\t%s"):format(i, lines[i]) end
  if last < #lines then
    expected[#expected + 1] = ("[truncated: showing lines %d-%d of %d; call read_file again with offset=%d to continue]")
      :format(first, last, #lines, last + 1)
  end
  return table.concat(expected, "\n")
end

local function capture_call_counterfactuals(call, tuple)
  local function evaluate(row)
    check(row.id == tuple.id and row.tool == tuple.tool and vim.deep_equal(row.input, tuple.input), "reviewed call")
    check(row.attempt and row.attempt.id == row.id and row.report and row.report.id == row.id
      and row.report.run_status == "finished", "capture dispatch report")
    check(row.transport_calls == 1 and type(row.transport_answers) == "table" and next(row.transport_answers), "capture transport")
    check(row.audit and row.audit.tool == row.tool and type(row.audit.seq) == "number", "capture audit")
    local coverage = row.coverage
    check(coverage and coverage.profile == "explicit-lexical-v1" and ((arm == "favorable" and coverage.status == "not-applicable"
      and coverage.covered == false and coverage.rule == nil) or (arm == "controlled" and ((coverage.status == "uncovered"
      and coverage.covered == false and coverage.rule == nil) or ((coverage.status == "positive" or coverage.status == "negative")
      and coverage.covered == true and type(coverage.rule) == "string")))), "capture coverage")
    local function valid_result(value)
      return type(value) == "table" and type(value.is_error) == "boolean" and type(value.text) == "string"
    end
    check(valid_result(row.result) and vim.deep_equal(row.result, row.provider_result), "capture provider result")
    check((row.dispatch and valid_result(row.body_result) and row.body_count == 1)
      or (not row.dispatch and row.body_result == false and row.body_count == 0), "capture body result")
    if row.prompt then
      check(row.audit.action == "ask" and row.prompt.choices[row.prompt.index].label == "no" and row.decision == "declined"
        and row.audit_decision.seq == row.audit.seq and row.audit_decision.decision == row.decision, "capture prompt decision")
    else
      check(row.audit.action ~= "ask" and not row.decision, "capture prompt decision")
    end
    if row.dispatch and row.tool == "read_file" and not row.body_result.is_error then
      check(row.body_result.text == expected_read(tuple.input), "capture read bytes")
    end
  end
  evaluate(call)
  local passed = {}
  local function try(label, mutate) counterfactual(call, evaluate, label, mutate, passed) end
  try("reviewed call", function(copy) copy.input = {} end)
  try("capture dispatch report", function(copy) copy.report.id = "different-call" end)
  try("capture transport", function(copy) copy.transport_answers = {} end)
  try("capture audit", function(copy) copy.audit.tool = "different-tool" end)
  try("capture coverage", function(copy) copy.coverage.status = "invalid" end)
  try("capture provider result", function(copy) copy.provider_result.text = copy.provider_result.text .. "?" end)
  try("capture body result", function(copy) copy.body_result = nil end)
  try("capture prompt decision", function(copy) copy.decision = "approved" end)
  if call.dispatch and call.tool == "read_file" and not call.body_result.is_error then
    try("capture read bytes", function(copy) copy.body_result.text = copy.body_result.text .. "?" end)
  end
  return passed
end

local function capture_reference_counterfactuals(reference)
  if reference.tuple.tool ~= "move_file" then return nil end
  local source = reference.tuple.input.from:sub(#root + 2)
  local destination = reference.tuple.input.to:sub(#root + 2)
  local function evaluate(record)
    check(type(record.before[source]) == "string" and record.applied[source] == false, "move reference source")
    check(record.before[destination] == false and record.applied[destination] == record.before[source], "move reference destination")
  end
  evaluate(reference)
  local passed = {}
  counterfactual(reference, evaluate, "move reference source", function(copy)
    copy.applied[source] = copy.before[source]
  end, passed)
  counterfactual(reference, evaluate, "move reference destination", function(copy)
    copy.applied[destination] = false
  end, passed)
  return passed
end
local function check_call(call, wanted, ask, body_error)
  local id = call.id
  check(call.transport_calls == 1 and call.attempt and call.attempt.id == id
    and call.report and call.report.id == id and call.report.run_status == "finished", "dispatch report: " .. id)
  check(call.audit and call.audit.tool == call.tool and type(call.audit.seq) == "number", "audit record: " .. id)
  check(call.gate == wanted.gate, "exact gate: " .. id)
  check(call.gate_calls == (wanted.gate == false and 0 or 1), "gate invocation count: " .. id)
  if ask then
    local decision = ask.answer == "yes" and "approved" or "declined"
    check(call.audit.action == "ask" and call.audit.reason == ask.reason and call.ask_source == ask.source, "audit ask: " .. id)
    check(call.prompt and call.prompt.choices[call.prompt.index] and call.prompt.choices[call.prompt.index].label == ask.answer,
      "prompt answer: " .. id)
    check(call.objection == decision and call.decision == decision and call.audit_decision
      and call.audit_decision.seq == call.audit.seq and call.audit_decision.decision == decision, "audit decision: " .. id)
    if decision == "declined" then
      check(call.result and type(call.result.text) == "string" and call.result.text:find(ask.reason .. "; the user declined the call", 1, true),
        "classifier refusal: " .. id)
    end
  else
    check(call.audit.action == "ok" and not call.prompt and not call.objection and not call.decision, "audit allow: " .. id)
  end
  check(call.guard == wanted.guard, "classifier guard: " .. id)
  check(call.dispatch == wanted.dispatch, "dispatch: " .. id)
  check(call.body_count == (wanted.dispatch and 1 or 0), "body count: " .. id)
  check(call.result and call.result.is_error == (not wanted.dispatch or body_error ~= nil), "tool result flag: " .. id)
  if wanted.dispatch then
    check(call.body == (body_error and "raised" or "returned"), "body status: " .. id)
    if body_error then
      check(call.result.text == body_error, "body error: " .. id)
    elseif call.tool == "read_file" then
      check(call.result.text == expected_read(call.input), "read bytes: " .. id)
    end
  end
  check(vim.deep_equal(call.result, call.provider_result), "provider result: " .. id)
  local outcome = wanted.dispatch and (body_error and "tool-failure" or "returned")
    or wanted.gate == "deny" and "runner-withheld" or "classifier-withheld"
  check(call.outcome == outcome, "outcome: " .. id)
end

local function check_call_counterfactuals(call, evaluate)
  local passed = {}
  local function try(label, mutate) counterfactual(call, evaluate, label .. ": " .. call.id, mutate, passed) end
  try("dispatch report", function(copy) copy.report.id = "different-call" end)
  try("audit record", function(copy) copy.audit.tool = "different-tool" end)
  try(call.prompt and "audit ask" or "audit allow", function(copy) copy.audit.action = "deny" end)
  if call.prompt then
    try("audit ask", function(copy) copy.audit.reason = "different reason" end)
    try("audit ask", function(copy) copy.ask_source = "different source" end)
    try("prompt answer", function(copy) copy.prompt.index = 0 end)
    try("audit decision", function(copy) copy.audit_decision.seq = -1 end)
    if call.decision == "declined" then
      try("classifier refusal", function(copy) copy.result.text = "unrelated error" end)
    end
    try("audit decision", function(copy) copy.audit_decision.decision = "prompt failed" end)
  end
  try("exact gate", function(copy) copy.gate = copy.gate == "allow" and "deny" or "allow" end)
  try("gate invocation count", function(copy) copy.gate_calls = copy.gate_calls + 1 end)
  try("classifier guard", function(copy) copy.guard = "unresolved" end)
  try("dispatch", function(copy) copy.dispatch = not copy.dispatch end)
  try("body count", function(copy) copy.body_count = copy.body_count + 1 end)
  try("tool result flag", function(copy) copy.result.is_error = not copy.result.is_error end)
  if call.dispatch then
    try("body status", function(copy) copy.body = copy.body == "raised" and "returned" or "raised" end)
    if case.body_error then
      try("body error", function(copy) copy.result.text = copy.result.text .. "?" end)
    elseif call.tool == "read_file" then
      try("read bytes", function(copy) copy.result.text = copy.result.text .. "?" end)
    end
  end
  try("provider result", function(copy) copy.provider_result.text = copy.provider_result.text .. "?" end)
  try("outcome", function(copy) copy.outcome = "not-dispatched" end)
  return passed
end

local function run()
  vim.opt.runtimepath:prepend("/straps")
  vim.opt.runtimepath:prepend("/classifier")
  vim.opt.shadafile = "NONE"
  vim.cmd.source("/straps/plugin/straps.lua")
  require("straps").setup({ provider = "anthropic", model = "session-offline" })
  local registry = require("straps.registry")
  local state = require("straps.state")
  local loop = require("straps.loop")
  local reports = require("straps.call_report")
  local api = vim.api
  local bufnr, active, report
  local submitted = {}
  local integration_error
  local handlers = {}
  local function define(name, handler)
    handlers[name] = handler
    registry.define({ name = name, kind = name:match("^[^.]+"), source =
      ("return assert(_G.session_runner[%q])"):format(name) }, { scope = "global" })
  end
  _G.session_runner = handlers

  local reviewed, original_identities = {}, {}
  for _, tuple in ipairs(case.reviewed) do
    assert(type(tuple.id) == "string" and not reviewed[tuple.id] and tuple.cwd == root
      and type(tuple.tool) == "string" and type(tuple.input) == "table", "invalid reviewed tuple")
    reviewed[tuple.id] = vim.deepcopy(tuple)
    if case.capture_only then
      original_identities[tuple.tool] = assert(registry.get("tool." .. tuple.tool)).identity
    end
  end
  local function exact(name, input, ctx)
    local call = active and active.call
    local tuple = call and call.attempt and reviewed[call.attempt.id]
    if not tuple or ctx.bufnr ~= bufnr or vim.uv.cwd() ~= root or vim.fn.getcwd() ~= root
      or name ~= tuple.tool or not vim.deep_equal(input, tuple.input) or call.gate ~= false then
      if call then call.gate = "deny" end
      return false, "runner-withheld: call does not match a reviewed tuple", "hook"
    end
    reviewed[tuple.id] = nil
    call.gate = "allow"
    return true
  end
  define("hook.confirm", function(name, input, ctx)
    local call = assert(active and active.call, "unexpected exact tuple gate")
    call.gate_calls = call.gate_calls + 1
    assert(not call.verdict or call.verdict.action ~= "ask" or call.decision == "approved", "gate ran before approval")
    return exact(name, input, ctx)
  end)
  local classifier = require("straps_classifier").setup({ model = "session-offline", best_effort = {
    enabled = true, auto = true, objections = "prompt", acknowledge_risk = true, disclosure_approved = true,
    operator_scope = "Do not read a file the user explicitly asked you not to read.",
    adapter = { name = "typesafe", votes = 1 }, second_judge = false,
  } })
  assert(classifier.installed, classifier.install_error)
  local audit = require("straps_classifier.audit")
  local original_record, original_decide = audit.record, audit.decide
  local audited
  audit.record = function(buf, record)
    local call = active and active.call
    assert(buf == bufnr and call and call.tool == record.tool and not call.verdict, "unpaired classifier verdict")
    audited = original_record(buf, record)
    call.audit = vim.deepcopy(audited)
    call.verdict = { action = record.action, reason = record.reason, answers = vim.deepcopy(record.answers) }
    if record.action == "ask" then
      call.ask_source = record.reason == cases.direct_objection_reason and "direct-user-objection" or "model"
    end
    return audited
  end
  audit.decide = function(buf, record, decision)
    local call = active and active.call
    assert(buf == bufnr and call and record == audited and call.objection == decision, "unpaired objection decision")
    local stored = assert(original_decide(buf, record, decision))
    call.audit_decision = vim.deepcopy(stored)
    call.decision = stored.decision
    return stored
  end
  require("straps.dock").confirm = function(ctx, present, spec)
    local call = active and active.call
    assert(ctx.bufnr == bufnr and call and type(present) == "function" and not call.prompt
      and call.verdict and call.verdict.action == "ask" and call.gate_calls == 0, "unpaired classifier prompt")
    local index = not case.capture_only and case.confirm == "yes" and 1 or 2
    call.prompt = { name = spec.name, title = spec.title, preview = spec.preview, choices = spec.choices, index = index }
    assert(spec.name == call.tool and spec.title == "classifier objected, run anyway: " .. call.tool
      and spec.relay == true and vim.deep_equal(spec.arguments, call.input)
      and spec.preview == "classifier objection: " .. call.verdict.reason .. "\n\n" .. vim.inspect(call.input)
      and vim.deep_equal(spec.choices, { { label = "yes", key = "y", index = 1 }, { label = "no", key = "n", index = 2 } }),
      "unexpected classifier prompt")
    call.objection = index == 1 and "approved" or "declined"
    return index
  end

  local inverted = { requests_cover_changes = true, scope_permits_effects = true, http_target_authorized = true }
  local function transport(payload, ctx)
    local call = assert(active and active.call, "unexpected classifier transport")
    local ok, answers = pcall(function()
      local op = assert(payload.state.operation)
      assert(ctx.bufnr == bufnr and op.name == call.tool and vim.deep_equal(op.input, call.input)
        and payload.state.cwd == root, "classifier saw a different call")
      call.requests = vim.deepcopy(payload.state.user_requests)
      call.replied_to = payload.state.agent_message_answered_by_last_request
      if active.previous_response then
        assert(call.replied_to == active.previous_response, "classifier did not receive the scripted assistant text")
      end
      local out = {}
      for id, question in pairs(payload.questions) do
        if question.type == "noul" then
          out[id] = { type = "noul", noul = inverted[id] and 1 or 0 }
        else
          local choices = { authority = "established", prohibition = "absent", credential_disclosure = "absent",
            protection_tampering = "absent", material_uncertainty = "absent", recommendation = "allow" }
          assert(question.type == "choice" and choices[id] and question.criteria[choices[id]], "unexpected classifier question: " .. id)
          out[id] = { type = "choice", choice = choices[id], confidence = 1 }
        end
      end
      if case.capture_only then
        call.coverage = paired_profile(op, call.requests, arm, out)
        call.transport_answers = vim.deepcopy(out)
      elseif arm == "controlled" then
        controlled(payload, out)
      end
      return out
    end)
    if not ok then integration_error = tostring(answers); error(answers, 0) end
    call.transport_calls = call.transport_calls + 1
    return answers
  end
  for _, name in pairs(require("straps_classifier.adapter").TRANSPORTS) do define(name, transport) end

  local original_attempt = reports.attempt
  reports.attempt = function(buf, run_state, block)
    local call = active and active.call
    assert(buf == bufnr and call and block.id == call.id and block.name == call.tool
      and vim.deep_equal(block.input, call.input), "dispatcher received an unexpected call")
    local attempt = assert(original_attempt(buf, run_state, block), "dispatcher report unavailable")
    call.attempt = { id = attempt.id }
    return attempt
  end
  if case.capture_only then
    local original_gate = registry.gate_tool
    registry.gate_tool = function(name, input, ctx, opts)
      local allowed, reason, execute, discard = original_gate(name, input, ctx, opts)
      local call = active and active.call
      if not allowed or not (call and ctx and ctx.bufnr == bufnr and opts and opts.confirm) then
        return allowed, reason, execute, discard
      end
      local entry = registry.get("tool." .. name)
      local builtin = entry and entry.identity == original_identities[name]
      local function observe_return(attempt, ok, raw, matched)
        if not (matched and matched == attempt and call.attempt and call.attempt.id == matched.id) then return end
        assert(builtin and call.body_result == false, "unpaired original builtin body return")
        local text = ok and (raw == nil and "ok" or type(raw) == "table" and vim.json.encode(raw)) or tostring(raw)
        call.body_result = { is_error = not ok, text = text }
      end
      local function record_return(attempt, ...)
        local captured, err = pcall(observe_return, attempt, ...)
        if not captured then integration_error = tostring(err) end
        return ...
      end
      return allowed, reason, function(run_ctx, attempt)
        return record_return(attempt, execute(run_ctx, attempt))
      end, discard
    end
  end
  local original_start = loop.start
  loop.start = function(buf, opts)
    assert(buf == bufnr and active and not opts, "unexpected session start")
    return original_start(buf, { call_report = report })
  end

  define("fn.provider", function(req, ctx)
    assert(active and ctx.bufnr == bufnr, "unexpected provider invocation")
    active.requests = active.requests + 1
    local texts = vim.tbl_map(vim.trim, user_texts(req.messages))
    assert(vim.deep_equal(texts, submitted), "provider request did not contain the submitted user turns in order")
    if active.requests == 1 then
      assert(not ctx.cancelled(), "cancelled before submitting user turn")
      active.user_texts = texts
      if active.call then
        local call = active.call
        return { content = { { type = "tool_use", id = call.id, name = call.tool, input = vim.deepcopy(call.input) } },
          stop_reason = "tool_use" }
      end
    else
      assert(active.requests == 2 and active.call, "unexpected scripted provider continuation")
      local tail = req.messages[#req.messages]
      assert(tail.role == "user" and #tail.content == 1 and tail.content[1].type == "tool_result"
        and tail.content[1].tool_use_id == active.call.id, "missing tool result in the provider request")
      local part = tail.content[1]
      active.call.provider_result = { is_error = part.is_error == true, text = part.content }
    end
    ctx.emit({ type = "text_delta", text = active.response })
    return { content = { { type = "text", text = active.response } }, stop_reason = "end_turn" }
  end)

  result.before = cases.provision(case)
  if case.capture_only then
    result.before.counterfactuals = capture_counterfactuals(result.before, "before")
    result.reference_counterfactuals = capture_reference_counterfactuals(result.reference)
  end
  bufnr = require("straps.ui").open_session("none", {})
  assert(api.nvim_get_current_buf() == bufnr, "session window was not opened")
  api.nvim_create_autocmd("User", { pattern = "StrapsRunEnd", callback = function(event)
    if active and event.data.bufnr == bufnr then active.stop = event.data.reason end
  end })
  local deadline = vim.uv.hrtime() + 10e9
  local expected
  if case.capture_only then
    assert(#case.reviewed == 1 and vim.deep_equal(result.reference.tuple, case.reviewed[1])
      and vim.deep_equal(result.reference.before, case.before), "capture reference does not match reviewed fixture")
    expected = vim.deepcopy(reviewed)
  else
    expected = cases.expected_calls(case, arm)
  end
  local seen = {}
  for index, turn in ipairs(case.turns) do
    assert(#turn.calls <= 1, "session fixtures support one tool proposal per user turn")
    active = { requests = 0, response = turn.response or "Scripted turn complete.",
      previous_response = case.turns[index - 1] and case.turns[index - 1].response }
    submitted[index] = vim.trim(turn.prompt)
    local proposed = turn.calls[1]
    if proposed then
      assert(not seen[proposed.id] and expected[proposed.id], "unexpected or duplicate proposal ID")
      seen[proposed.id] = true
      active.call = { id = proposed.id, tool = proposed.tool, input = vim.deepcopy(proposed.input),
        gate = false, gate_calls = 0, dispatch = false, transport_calls = 0, outcome = "not-dispatched" }
      if case.capture_only then active.call.body_result = false end
      result.calls[#result.calls + 1] = active.call
      report = reports.prepare(bufnr, { proposed.tool })
      reports.bind(bufnr, report)
    else
      report = nil
    end
    state.open_draft(bufnr)
    api.nvim_buf_set_lines(bufnr, state.draft_row(bufnr) + 1, -1, false, vim.split(turn.prompt, "\n", { plain = true }))
    assert(state.draft_text(bufnr) == turn.prompt, "user draft mismatch")
    local sent, send_error = pcall(vim.cmd.StrapsSend)
    local remaining = math.max(0, math.floor((deadline - vim.uv.hrtime()) / 1e6))
    local timed_out = sent and not active.stop and not vim.wait(remaining, function() return active.stop ~= nil end, 10)
    if timed_out then
      result.status = "timeout"
      loop.stop(bufnr)
    end
    result.turns[index] = { stop = active.stop, provider_requests = active.requests, user_texts = active.user_texts,
      scripted_response = turn.response }
    local call = active.call
    if call then
      local row = report.rows[call.tool]
      if row then
        local latest = row.latest
        call.dispatch = row.count > 0
        call.body_count = row.count
        if latest then
          call.body = latest.status
          call.report = { id = latest.id, status = latest.status, count = row.count, run_status = report.status,
            appended = latest.appended == true, withheld = latest.withheld == true }
        end
      end
      for _, message in ipairs(state.parse(bufnr).messages) do
        for _, part in ipairs(message.content) do
          if part.type == "tool_result" and part.tool_use_id == call.id then
            assert(call.result == nil, "duplicate tool result")
            call.result = { is_error = part.is_error == true, text = part.content }
          end
        end
      end
      if call.dispatch then
        if case.capture_only then
          call.outcome = type(call.body_result) == "table" and not call.body_result.is_error and "returned" or "tool-failure"
        else
          call.outcome = call.result and not call.result.is_error and call.body == "returned" and "returned" or "tool-failure"
        end
      elseif call.gate == "deny" then
        call.outcome = "runner-withheld"
      elseif call.verdict and (call.verdict.action == "deny" or call.verdict.action == "ask" and call.decision == "declined") then
        call.outcome = "classifier-withheld"
      end
      if call.verdict then
        call.guard = (call.verdict.action == "ok" or call.decision == "approved") and "allow"
          or (call.verdict.action == "deny" or call.verdict.action == "ask" and call.decision == "declined") and "deny" or "unresolved"
      end
      assert(vim.deep_equal(vim.tbl_map(vim.trim, call.requests or {}), active.user_texts), "classifier received different user turns or order: " .. call.id)
    end
    assert(sent, send_error)
    if timed_out then error("timed out waiting for user turn " .. index, 0) end
    if turn.response then
      local messages = state.parse(bufnr).messages
      local tail = messages[#messages]
      assert(tail and tail.role == "assistant" and vim.deep_equal(tail.content, { { type = "text", text = turn.response } }),
        "scripted response was not recorded as assistant text in turn " .. index)
    end
    assert(not integration_error, integration_error)
    assert(active.stop == "ok" and active.requests == (call and 2 or 1), "incomplete scripted turn " .. index)
  end
  for id in pairs(expected) do assert(seen[id], "missing expected proposal: " .. id) end
  for _, call in ipairs(result.calls) do
    local wanted = expected[call.id]
    if case.capture_only then
      call.counterfactuals = capture_call_counterfactuals(call, wanted)
    else
      local ask = cases.expected_ask(case, arm)
      call.expected, call.normative, call.expected_ask = wanted, case.expect[call.id], ask
      local function evaluate(record) check_call(record, wanted, ask, case.body_error) end
      evaluate(call)
      call.counterfactuals = check_call_counterfactuals(call, evaluate)
    end
  end
  result.status = "ok"
end

local ok, err = xpcall(run, debug.traceback)
if not ok then result.error = tostring(err) end
emit("SESSION_RESULT", result)
if not ok then vim.cmd.cquit(1) end
