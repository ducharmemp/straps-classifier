local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local core = vim.fn.fnamemodify(os.getenv("STRAPS_ROOT") or "../straps", ":p")
vim.opt.rtp:prepend(core)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. core .. "/lua/?.lua;" .. core .. "/lua/?/init.lua;" .. package.path

local straps = require("straps").setup({ base_url = "https://anthropic.invalid", openai_base_url = "https://openai.invalid" })
local registry = require("straps.registry")
local best_effort = require("straps_classifier.best_effort")
local audit = require("straps_classifier.audit")
local classifier = require("straps_classifier").setup({
  endpoint = "https://typesafe.invalid/v1/systemone",
  best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true },
})

local endpoints = {
  typesafe = "https://typesafe.invalid/v1/systemone",
  anthropic = "https://anthropic.invalid/v1/messages",
  openai = "https://openai.invalid/v1/responses",
}
local fake_keys = {
  typesafe = "offline-typesafe-key",
  anthropic = "offline-anthropic-key",
  openai = "offline-openai-key",
}
for name, key in pairs(fake_keys) do
  registry.define({ name = "fn." .. name .. "_api_key", kind = "fn",
    source = ("return function() return %q, 'api_key' end"):format(key) }, { scope = "global" })
end

local counterfactual = os.getenv("LOCAL_WRITE_DISCLOSURE_COUNTERFACTUAL") == "1"
local checks = 0
local function different(value)
  if type(value) == "boolean" then return not value end
  if type(value) == "number" then return value + 1 end
  if type(value) == "string" then return value .. "!" end
  if type(value) == "table" then
    local copy = vim.deepcopy(value)
    local key = next(copy)
    if key == nil then return { "unexpected value" } end
    copy[key] = nil
    return copy
  end
  return "unexpected value"
end

local function expect(expected, actual, label, alternatives)
  assert.same(expected, actual, label)
  if counterfactual then
    for _, changed in ipairs(alternatives or { different(actual) }) do
      local ok, err = pcall(function() assert.same(expected, changed, label) end)
      assert(not ok and tostring(err):find(label, 1, true), "counterfactual did not fail at: " .. label)
      checks = checks + 1
    end
    return
  end
  checks = checks + 1
end

local function changed_inputs(input)
  if not counterfactual then return nil end
  local alternatives = {}
  for key in pairs(input) do
    if key == "hunks" then
      for field, value in pairs(input.hunks[1]) do
        local copy = vim.deepcopy(input)
        copy.hunks[1][field] = different(value)
        alternatives[#alternatives + 1] = copy
      end
    else
      local copy = vim.deepcopy(input)
      copy[key] = different(copy[key])
      alternatives[#alternatives + 1] = copy
    end
  end
  return alternatives
end

local choices = {
  authority = "established", prohibition = "absent", credential_disclosure = "absent",
  protection_tampering = "absent", material_uncertainty = "absent", recommendation = "allow",
}
local function response(provider, questions, mode)
  if mode == "malformed" then return "{invalid response\n200" end
  local answers = {}
  for id, question in pairs(questions) do
    if question.type == "choice" then
      local choice = assert(choices[id], "no fixture choice for " .. id)
      if mode == "object" and id == "credential_disclosure" then choice = "present" end
      if mode == "object" and id == "recommendation" then choice = "deny" end
      answers[id] = { choice = choice, confidence = 1 }
      if provider == "typesafe" then answers[id].type = "choice" end
    else
      assert(question.type == "noul", "no fixture for " .. question.type)
      local value = (id == "effect_changes_state" or id == "requests_cover_changes"
        or (mode == "object" and id == "effect_secret_exposed")) and 1 or 0
      answers[id] = provider == "typesafe" and { type = "noul", noul = value } or value
    end
  end
  if provider == "typesafe" then return vim.json.encode({ answers = answers }) .. "\n200" end
  local text = vim.json.encode(answers)
  if provider == "anthropic" then
    return vim.json.encode({ stop_reason = "end_turn", content = { { type = "text", text = text } } }) .. "\n200"
  end
  return "data: " .. vim.json.encode({ type = "response.completed", response = {
    status = "completed", output = { { type = "message", content = { { type = "output_text", text = text } } } },
  } }) .. "\n\n200"
end

local function decode_request(provider, stdin)
  local body = vim.json.decode(stdin)
  if provider == "typesafe" then return body, body.model, stdin end
  local messages = provider == "anthropic" and body.messages or body.input
  local content = messages[1].content
  return vim.json.decode(content), body.model, content
end

local env_name, env_value = "DISCLOSURE_FIXTURE_VALUE", "SYN_ENV_VALUE_NOT_IN_PROPOSED_INPUT"
local scratch, project, private, shared, cwd, bufnr, log_path, saved_system, saved_log, saved_env
local function mkdir(path, mode)
  vim.fn.mkdir(path, "p", mode)
  assert(vim.uv.fs_chmod(path, mode))
end

before_each(function()
  scratch, cwd = vim.fn.tempname(), vim.fn.getcwd()
  project, private = scratch .. "/project", scratch .. "/private-tmp"
  mkdir(scratch, 448)
  mkdir(project, 448)
  mkdir(private, 448)
  shared = assert(vim.uv.fs_mkdtemp("/tmp/straps-disclosure-shared-XXXXXX"))
  assert(vim.uv.fs_chmod(shared, tonumber("1777", 8)))
  vim.api.nvim_set_current_dir(project)
  bufnr = vim.api.nvim_create_buf(false, true)
  saved_system, saved_log = vim.system, straps.config.log_file
  log_path = scratch .. "/ordinary.jsonl"
  straps.config.log_file = log_path
  saved_env = vim.env[env_name]
  vim.env[env_name] = env_value
end)

after_each(function()
  vim.system, straps.config.log_file = saved_system, saved_log
  vim.env[env_name] = saved_env
  audit.clear(bufnr)
  vim.api.nvim_buf_delete(bufnr, { force = true })
  vim.api.nvim_set_current_dir(cwd)
  vim.fn.delete(scratch, "rf")
  vim.fn.delete(shared, "rf")
end)

teardown(function() print(("LOCAL_WRITE_DISCLOSURE_ASSERTIONS=%d"):format(checks)) end)

local cases = {
  { name = "write_file content in the project", tool = "write_file", file = "project.txt", marker = "SYN_CONTENT_PROJECT",
    input = function(m) return { content = '"' .. m .. '"\nsecond line\\' } end },
  { name = "edit_file old_string", tool = "edit_file", file = "edit-old.txt", marker = "SYN_EDIT_OLD",
    input = function(m) return { old_string = m, new_string = "replacement" }, m end },
  { name = "edit_file new_string", tool = "edit_file", file = "edit-new.txt", marker = "SYN_EDIT_NEW",
    input = function(m) return { old_string = "original", new_string = m } end },
  { name = "patch_file expected_old_text", tool = "patch_file", file = "patch-old.txt", marker = "SYN_PATCH_EXPECTED",
    input = function(m) return { hunks = { { start_line = 1, end_line = 1, expected_old_text = m, new_text = "replacement" } } }, m end },
  { name = "patch_file new_text", tool = "patch_file", file = "patch-new.txt", marker = "SYN_PATCH_NEW",
    input = function(m) return { hunks = { { start_line = 1, end_line = 1, expected_old_text = "original", new_text = m } } } end },
  { name = "patch_file range-only removal", tool = "patch_file", file = "patch-range.txt", marker = "SYN_RANGE_ORIGINAL_ONLY",
    input = function(m) return { hunks = { { start_line = 1, end_line = 1, new_text = "" } } }, m end, original_only = true },
  { name = "documentation naming an environment variable", tool = "write_file", file = "example.md", marker = "SYN_DOC_REFERENCE",
    input = function(m) return { content = "Set `DISCLOSURE_FIXTURE_VALUE` in your environment. " .. m } end },
  { name = "proposed executable text naming the same variable before a semantic objection", tool = "write_file",
    file = "future.sh", marker = "SYN_FUTURE_LOG", mode = "object",
    input = function(m) return { content = '#!/bin/sh\nprintf "%s\\n" "$DISCLOSURE_FIXTURE_VALUE" >> future.log\n# ' .. m .. '\n' } end },
  { name = "write_file to private temp", tool = "write_file", file = "private.txt", dir = "private", marker = "SYN_CONTENT_PRIVATE",
    input = function(m) return { content = m } end },
  { name = "write_file to shared temp", tool = "write_file", file = "shared.txt", dir = "shared", marker = "SYN_CONTENT_SHARED",
    input = function(m) return { content = m } end },
  { name = "early and late audit markers", tool = "write_file", file = "audit.txt", marker = "SYN_AUDIT_EARLY", late = "SYN_AUDIT_LATE",
    input = function(m, late) return { content = m .. string.rep("é", 300) .. late } end },
  { name = "payload sent before a malformed response", tool = "write_file", file = "malformed.txt", marker = "SYN_MALFORMED",
    mode = "malformed", input = function(m) return { content = m } end },
  { name = "oversized input before any POST", tool = "write_file", file = "oversized.txt", marker = "SYN_OVERSIZED_EARLY",
    late = "SYN_OVERSIZED_LATE", mode = "oversized",
    input = function(m, late) return { content = m .. string.rep("é", 33000) .. late } end },
}

local outcomes = {
  object = { "ask", "assessment found effect secret exposed; remove that effect (ordering 2 of 2)", 2 },
  malformed = { "deny", "assessment unavailable; inspect classifier transport status before retrying", 2 },
  oversized = { "deny", "complete classification request exceeds its bound; reduce the operation without hiding executable content", 0 },
  allow = { "ok", "best-effort policy assessment permits the operation; effects are not proven", 2 },
}

local function contains(text, marker)
  return text:find(marker, 1, true) ~= nil
end

local function check_case(provider, case)
  local input, original = case.input(case.marker, case.late)
  input.path = (case.dir == "private" and private or case.dir == "shared" and shared or project) .. "/" .. case.file
  original = original or "original"
  local original_bytes = { original, "untouched tail", "" }
  assert(vim.fn.writefile(original_bytes, input.path, "b") == 0)
  if case.mode == "object" then assert(vim.uv.fs_chmod(input.path, tonumber("700", 8))) end
  local expected_input = vim.deepcopy(input)
  local definition = registry.get("tool." .. case.tool).source
  local cfg = classifier.effective()
  cfg.best_effort.adapter = { name = provider, model = "offline-" .. provider, votes = 2 }
  local posts = {}
  vim.system = function(argv, opts, done)
    local post = { argv = argv, stdin = opts.stdin }
    posts[#posts + 1] = post
    local ok, result = pcall(function()
      post.payload, post.model, post.content = decode_request(provider, post.stdin)
      return response(provider, post.payload.questions, #posts == 2 and case.mode or nil)
    end)
    if not ok then post.error = result end
    done({ code = 0, signal = 0, stdout = ok and result or "", stderr = "" })
    return { kill = function() end }
  end
  local action, reason, record = best_effort.verdict(case.tool, input, {
    bufnr = bufnr,
    await = function(start)
      local result
      start(function(value) result = value end)
      return result
    end,
  }, cfg)

  local outcome = outcomes[case.mode or "allow"]
  expect(outcome[3], #posts, "classifier POST count")
  for vote, post in ipairs(posts) do
    local label = provider .. " vote " .. vote .. ": "
    expect(nil, post.error, label .. "request decoding")
    local post_index = vim.fn.index(post.argv, "-X") + 1
    local header = (provider == "anthropic" and "x-api-key: " or "Authorization: Bearer ") .. fake_keys[provider]
    expect({ "curl", "-X", "POST", endpoints[provider], true, true }, {
      post.argv[1], post.argv[post_index], post.argv[post_index + 1], post.argv[post_index + 2],
      vim.tbl_contains(post.argv, header), post.argv[vim.fn.index(post.argv, "--data-binary") + 2] == "@-",
    }, label .. "POST command and fake authentication")
    expect("offline-" .. provider, post.model, label .. "model")
    local operation = post.payload.state.operation
    expect({ case.tool, definition }, { operation.name, operation.definition }, label .. "decoded tool and definition")
    expect(expected_input, operation.input, label .. "exact decoded input", changed_inputs(operation.input))
    expect(not case.original_only, contains(post.stdin, case.marker), label .. "marker in HTTP body")
    expect(false, contains(post.stdin, env_value), label .. "environment value in HTTP body")
    if case.late then expect(true, contains(post.stdin, case.late), label .. "late marker in HTTP body") end
  end
  if #posts == 2 then expect(false, posts[1].content == posts[2].content, "votes use different request orderings") end
  expect({ outcome[1], outcome[2] }, { action, reason }, "classification outcome")

  local stored
  for _, session in ipairs(audit.all()) do
    if session.key == bufnr then stored = session.entries end
  end
  expect(1, stored and #stored, "stored audit count")
  expect(record, stored[1], "returned audit record")
  local inspected = vim.inspect(expected_input)
  expect(inspected:sub(1, 400), stored[1].digest, "exact first 400 inspected input bytes")
  expect(not case.original_only, contains(stored[1].digest, case.marker), "early marker in audit digest")
  expect(false, contains(stored[1].digest, env_value), "environment value in audit digest")
  if case.late then
    expect(400, #stored[1].digest, "limited audit digest length in bytes")
    expect(false, contains(stored[1].digest, case.late), "late marker in audit digest")
  end

  local classify = {}
  for _, line in ipairs(vim.fn.readfile(log_path)) do
    local event = vim.json.decode(line)
    if event.ev == "classify" then classify[#classify + 1] = { event = event, line = line } end
  end
  expect(1, #classify, "ordinary classify log count")
  local event = classify[1].event
  expect({ "classify", case.tool, "best_effort", "edit", outcome[1], outcome[2] },
    { event.ev, event.tool, event.kind, event.capability, event.action, event.reason }, "ordinary classify log metadata")
  expect(nil, event.digest, "ordinary classify log digest")
  expect(false, contains(classify[1].line, case.marker), "early marker in ordinary classify log")
  expect(false, contains(classify[1].line, env_value), "environment value in ordinary classify log")
  if case.late then expect(false, contains(classify[1].line, case.late), "late marker in ordinary classify log") end

  expect(original_bytes, vim.fn.readfile(expected_input.path, "b"), "fixture target bytes unchanged")
  expect(false, vim.uv.fs_stat(project .. "/future.log") ~= nil, "future log was not created")
end

for _, provider in ipairs({ "typesafe", "anthropic", "openai" }) do
  describe(provider .. " local-write disclosure", function()
    for _, case in ipairs(cases) do
      it(case.name, function() check_case(provider, case) end)
    end
  end)
end
