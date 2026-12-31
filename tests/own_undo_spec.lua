local helpers = require("tests.helpers")
helpers.setup()
helpers.route_classifier_calls()
local registry, state = require("straps.registry"), require("straps.state")
local best = require("straps_classifier.best_effort")
local presence = require("straps_classifier.presence")

describe("an undo of the session's own last edit", function()
  local original, base, project, buf, ctx, next_id, file
  local function record(name, input, options)
    options = options or {}
    next_id = next_id + 1
    local id = "t" .. next_id
    state.append(buf, "tool_use", { id = id, name = name }, vim.json.encode(input))
    if not options.pending then state.append(buf, "tool_result", { id = id, is_error = options.failed == true }, options.result or "ok") end
  end
  local function run(name, input, options)
    local previous = registry.set_active_scope(buf)
    local ok, err = pcall(function() return registry.call("tool." .. name, input, ctx) end)
    registry.set_active_scope(previous)
    assert(ok, err)
    record(name, input, options)
  end
  local function edit(old, new, path) run("edit_file", { path = path or file, old_string = old, new_string = new }) end
  local function own(input)
    input = input or { path = file }
    return best.own_undo(input, ctx)
  end
  local function file_buffer() return (assert(state.find_buf(file))) end

  before_each(function()
    helpers.handlers.capability = function(name, input)
      if name == "undo_edit" then return input.history and "read" or "edit" end
      if vim.tbl_contains({ "read_file", "pipe", "tee", "capture", "peek" }, name) then return "read" end
      if name == "spawn" then return "spawn" end
      return name:find("_file$") and "edit" or "lua"
    end
    original, next_id = vim.fn.getcwd(), 0
    base = vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h")) .. ("/undo%d"):format(vim.uv.hrtime())
    project = base .. "/project"
    vim.fn.mkdir(project .. "/.git", "p")
    vim.fn.mkdir(base .. "/outside", "p")
    vim.cmd.cd(vim.fn.fnameescape(project))
    file = project .. "/a.txt"
    vim.fn.writefile({ "one" }, file)
    buf = state.new_session()
    registry.ensure_scope(buf)
    ctx = { bufnr = buf, await = function(start)
      local done, value = false, nil
      start(function(...) done, value = true, ... end)
      assert(vim.wait(5000, function() return done end, 1))
      return value
    end }
    state.append(buf, "user", nil, "Edit it.")
  end)
  after_each(function()
    for _, each in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(each):sub(1, #base) == base then vim.api.nvim_buf_delete(each, { force = true }) end
    end
    vim.api.nvim_buf_delete(buf, { force = true })
    vim.cmd.cd(vim.fn.fnameescape(original))
    vim.fn.delete(base, "rf")
  end)

  it("qualifies after an edit, a history call, and with another spelling of the path", function()
    edit("one", "two", "a.txt")
    assert.is_true(own())
    assert.is_true(own({ path = "a.txt" }))
    assert.is_true(own({ path = file, steps = 1 }))
    run("undo_edit", { path = file, history = true })
    record("read_file", { path = file })
    assert.is_true(own())
  end)
  it("qualifies when a formatter changes the text during the tool's save", function()
    local group = vim.api.nvim_create_augroup("own_undo_spec", {})
    finally(function() vim.api.nvim_del_augroup_by_id(group) end)
    vim.api.nvim_create_autocmd("BufWritePre", { group = group, callback = function(args)
      vim.api.nvim_buf_set_lines(args.buf, -1, -1, false, { "formatted" })
    end })
    edit("one", "two")
    assert.same({ "two", "formatted" }, vim.fn.readfile(file))
    assert.is_true(own())
  end)
  it("does not qualify for any other undo", function()
    edit("one", "two")
    for _, input in ipairs({ { steps = 5 }, { to_seq = 0 }, { revert_seq = 1 }, { path = 3 } }) do
      assert.is_false(own(vim.tbl_extend("keep", input, { path = file })), vim.inspect(input))
    end
    assert.is_false(own({ path = "unloaded.txt" }))
    vim.b[file_buffer()].straps_last_writer = vim.tbl_extend("force", vim.b[file_buffer()].straps_last_writer, { session = buf + 1 })
    assert.is_false(own())
  end)
  it("does not qualify in a buffer marked as modified, or after an undo the transcript does not show", function()
    edit("one", "two")
    vim.bo[file_buffer()].modified = true
    assert.is_false(own())
    vim.bo[file_buffer()].modified = false
    assert.is_true(own())
    registry.call("tool.undo_edit", { path = file }, ctx)
    assert.is_false(own())
  end)
  it("does not qualify after a user edit, saved or not", function()
    edit("one", "two")
    vim.api.nvim_buf_set_lines(file_buffer(), -1, -1, false, { "typed" })
    assert.is_false(own())
    vim.api.nvim_buf_call(file_buffer(), function() vim.cmd("silent write") end)
    assert.is_false(own())
  end)
  it("does not qualify for a second undo or after a redo", function()
    edit("one", "two")
    edit("two", "three")
    local latest = vim.fn.undotree(file_buffer()).seq_cur
    run("undo_edit", { path = file })
    assert.is_false(own())
    run("undo_edit", { path = file, to_seq = latest })
    local tree = vim.fn.undotree(file_buffer())
    assert.equals(tree.seq_last, tree.seq_cur)
    assert.is_false(own())
    record("edit_file", { path = file, old_string = "absent", new_string = "x" }, { failed = true })
    assert.is_false(own())
  end)
  it("does not qualify after a session tool or Lua code that names undo_edit ran", function()
    edit("one", "two")
    registry.define_agent({ name = "tool.redo", kind = "tool", source = "return function() return 'undo_edit' end" }, { scope = buf })
    registry.define_agent({ name = "tool.other", kind = "tool", source = "return function() return 'x' end" }, { scope = buf })
    record("other", {})
    assert.is_true(own())
    record("redo", {})
    assert.is_false(own())
    edit("two", "three")
    assert.is_true(own())
    record("eval_lua", { code = "require('straps.registry').call('tool.undo_edit', {})" })
    assert.is_false(own())
    edit("three", "four")
    record("eval_lua", { code = "require('straps.registry').call('fn.mark_seen', 1, 2, true)" })
    assert.is_false(own())
  end)
  it("does not qualify after a tool that can mark the file as written, whatever its outcome", function()
    for index, name in ipairs({ "rename_symbol", "code_action", "fix_diagnostic", "move_file", "move_files", "delete_file", "delete_files" }) do
      edit(index == 1 and "one" or "v" .. index - 1, "v" .. index)
      assert.is_true(own(), name)
      record(name, { path = project .. "/other.lua" }, { failed = index % 2 == 0 })
      assert.is_false(own(), name)
    end
  end)
  it("does not qualify when a language server names the file without changing it", function()
    edit("one", "two")
    vim.api.nvim_buf_set_lines(file_buffer(), -1, -1, false, { "typed" })
    vim.api.nvim_buf_call(file_buffer(), function() vim.cmd("silent write") end)
    registry.call("fn.mark_seen", buf, file_buffer(), true)
    record("rename_symbol", { path = project .. "/c.lua", line = 1, new_name = "x" })
    assert.is_false(own())
  end)
  it("still qualifies after an edit, a command or a read whose text names such a tool", function()
    edit("one", "two")
    record("write_file", { path = project .. "/notes.md", content = "undo_edit and move_file" })
    record("bash", { command = "grep -rn delete_file ." })
    record("read_file", { path = project .. "/undo_edit.lua" })
    assert.is_true(own())
    registry.define_agent({ name = "tool.run_named", kind = "tool", source = "return function(input) return input.tool end" }, { scope = buf })
    for _, code in ipairs({ "return 1 + 1", "for _, tool in ipairs({}) do print(tool.name) end", "return ('[tool.ruff]'):len()" }) do
      record("eval_lua", { code = code })
      assert.is_true(own(), code)
    end
    for index, code in ipairs({ "call('tool.unknown_writer')", 'call("tool.unknown_writer")', "call([[tool.unknown_writer]])", "call([=[tool.unknown_writer]=])" }) do
      record("eval_lua", { code = code })
      assert.is_false(own(), code)
      edit(index == 1 and "two" or "c" .. index - 1, index == 4 and "two" or "c" .. index)
    end
    record("run_named", { name = "tool.unknown_writer" })
    assert.is_false(own())
    edit("two", "c5")
    edit("c5", "two")
    for index, name in ipairs({ "undo_edit", "rename_symbol", "code_action", "fix_diagnostic", "move_file", "delete_file", "org_move",
      "org_archive", "mark_seen", "straps_last_writer" }) do
      record("run_named", { tool = name })
      assert.is_false(own(), name)
      edit(index == 1 and "two" or "n" .. index - 1, "n" .. index)
      assert.is_true(own(), name)
    end
  end)
  it("checks the tools that a read runs", function()
    edit("one", "two")
    record("pipe", { command = "make", to = "write_file", field = "content", args = { path = project .. "/log.txt" } })
    record("pipe", { from = "capture:1", to = "bash", field = "command" })
    record("tee", { tool = "read_file", args = { path = file }, to = { project .. "/undo_edit.txt", { tool = "write_file" } } })
    record("tee", { command = "make", to = "undo_edit" })
    record("capture", { command = "make undo_edit" })
    record("peek", { tool = "read_file", args = { path = file } })
    assert.is_true(own())
    for index, call in ipairs({ { "pipe", { command = "x", to = "undo_edit" } }, { "pipe", { command = "x", to = "rename_symbol" } },
      { "pipe", { command = "x", to = "unknown_writer" } }, { "tee", { command = "x", to = { "a", { tool = "undo_edit" } } } },
      { "tee", { tool = "code_action", args = {}, to = "x" } }, { "capture", { tool = "undo_edit", args = { path = file } } },
      { "peek", { tool = "unknown_writer", args = {} } } }) do
      record(call[1], call[2])
      assert.is_false(own(), vim.inspect(call))
      edit(index == 1 and "two" or "p" .. index - 1, "p" .. index)
      assert.is_true(own(), vim.inspect(call))
    end
  end)
  it("does not qualify after an undo with a relative path, when the working directory changed since", function()
    vim.fn.mkdir(project .. "/sub", "p")
    edit("one", "two")
    record("undo_edit", { path = "b.txt" })
    assert.is_true(own())
    record("undo_edit", { path = "a.txt" })
    vim.cmd.cd(vim.fn.fnameescape(project .. "/sub"))
    assert.is_false(own())
  end)
  it("does not qualify while a tool that can mark the file is unfinished", function()
    edit("one", "two")
    record("spawn", { prompt = "x" }, { pending = true })
    record("read_file", { path = file }, { pending = true })
    record("bash", { command = "make" }, { pending = true })
    assert.is_true(own())
    record("rename_symbol", { path = project .. "/b.lua" }, { pending = true })
    assert.is_false(own())
  end)
  it("does not qualify after the agent undid and redid the user's saved edit through pipe", function()
    edit("one", "two")
    vim.api.nvim_buf_set_lines(file_buffer(), -1, -1, false, { "USER" })
    vim.api.nvim_buf_call(file_buffer(), function() vim.cmd("silent write") end)
    local latest = vim.fn.undotree(file_buffer()).seq_last
    local previous = registry.set_active_scope(buf)
    registry.call("tool.undo_edit", { path = file }, ctx)
    record("pipe", { command = "x", to = "undo_edit" })
    registry.call("tool.undo_edit", { path = file, to_seq = latest }, ctx)
    record("pipe", { command = "x", to = "undo_edit" })
    registry.set_active_scope(previous)
    assert.same({ "two", "USER" }, vim.api.nvim_buf_get_lines(file_buffer(), 0, -1, false))
    assert.is_false(own())
  end)
  it("does not qualify after a session tool that calls a session's own version of bash, or an extension's tool", function()
    local bash = "return function() return 'x' end"
    registry.define_agent({ name = "tool.bash", kind = "tool", source = bash }, { scope = buf })
    registry.define_agent({ name = "tool.check", kind = "tool", source = "return function(_, c) return require('straps.registry').call('tool.bash', {}, c) end" },
      { scope = buf })
    edit("one", "two")
    record("check", {})
    assert.is_false(own())
    registry.define({ name = "tool.extension_probe", kind = "tool", capability = "exec", source = bash }, { scope = "global" })
    finally(function() registry.remove("tool.extension_probe", { scope = "global" }) end)
    edit("two", "three")
    registry.define_agent({ name = "tool.check", kind = "tool",
      source = "return function(_, c) return require('straps.registry').call('tool.extension_probe', {}, c) end" }, { scope = buf })
    record("check", {})
    assert.is_false(own())
  end)
  it("reads the definitions of a session tool once, however often it was called", function()
    for index = 1, 5 do record("registry_define", { name = "tool.check", kind = "tool", source = "return " .. index .. " -- counted" }) end
    registry.define_agent({ name = "tool.check", kind = "tool", source = "return function() end" }, { scope = buf })
    edit("one", "two")
    for _ = 1, 20 do record("check", {}) end
    local gmatch, scans = string.gmatch, 0
    finally(function() string.gmatch = gmatch end)
    string.gmatch = function(text, pattern)
      if text:find("-- counted", 1, true) and #text < 40 and pattern:find("[\"']", 1, true) then scans = scans + 1 end
      return gmatch(text, pattern)
    end
    assert.is_true(own())
    assert.equals(5, scans)
  end)
  it("does not qualify after a tool of Straps or an extension that is not known to keep the mark", function()
    edit("one", "two")
    record("org_move", { file = project .. "/plan.org", to_file = file })
    assert.is_false(own())
    edit("two", "three")
    record("org_archive", { file = project .. "/plan.org" }, { failed = true })
    assert.is_false(own())
    edit("three", "four")
    registry.define_agent({ name = "tool.organize", kind = "tool", source = "return function(_, c) return require('straps.registry').call('tool.org_move', {}, c) end" }, { scope = buf })
    record("organize", {})
    assert.is_false(own())
    edit("four", "five")
    registry.define_agent({ name = "tool.organize", kind = "tool", source = "return function(_, c) return require('straps.registry').call('tool.unknown_writer', {}, c) end" }, { scope = buf })
    record("organize", {})
    assert.is_false(own())
  end)
  it("still qualifies after a session tool was defined and ran commands", function()
    edit("one", "two")
    local source = "return function(_, c) return require('straps.registry').call('tool.bash', { command = 'make' }, c) end"
    record("registry_define", { name = "tool.check", kind = "tool", source = source, doc = "Run tool.check." })
    registry.define_agent({ name = "tool.check", kind = "tool", source = source }, { scope = buf })
    record("check", {})
    record("undo_edit", { path = project .. "/b.txt" })
    assert.is_true(own())
  end)
  it("does not qualify after a session tool whose earlier definition named undo_edit", function()
    record("registry_define", { name = "tool.redo", kind = "tool", source = "return function() return 'undo_edit' end" })
    edit("one", "two")
    registry.define_agent({ name = "tool.redo", kind = "tool", source = "return function() return 'x' end" }, { scope = buf })
    record("redo", {})
    assert.is_false(own())
  end)
  it("reads nested input, and the input of a session tool that is a read", function()
    registry.define_agent({ name = "tool.run_named", kind = "tool", source = "return function(input) end" }, { scope = buf })
    edit("one", "two")
    record("run_named", { calls = { { tool = "undo_edit" } } })
    assert.is_false(own())
    edit("two", "three")
    local previous = helpers.handlers.capability
    helpers.handlers.capability = function(name, input) if name == "run_named" then return "read" end return previous(name, input) end
    record("run_named", { tool = "undo_edit" })
    assert.is_false(own())
  end)
  it("does not qualify without a recorded edit, or after another tool changed the path", function()
    edit("one", "two")
    record("move_file", { from = file, to = project .. "/b.txt" })
    record("delete_file", { path = file })
    assert.is_false(own())
    local fresh = state.new_session()
    finally(function() vim.api.nvim_buf_delete(fresh, { force = true }) end)
    vim.b[file_buffer()].straps_last_writer = vim.tbl_extend("force", vim.b[file_buffer()].straps_last_writer, { session = fresh })
    assert.is_false(best.own_undo({ path = file }, { bufnr = fresh }))
  end)
  it("does not qualify while another call on the path is unfinished", function()
    edit("one", "two")
    record("undo_edit", { path = file }, { pending = true })
    record("undo_edit", { path = project .. "/b.txt" }, { pending = true })
    assert.is_true(own())
    record("undo_edit", { path = file }, { pending = true })
    assert.is_false(own())
  end)
  it("does not qualify for protected files, files outside the project and links that leave it", function()
    for _, path in ipairs({ project .. "/flake.nix", base .. "/outside/a.txt" }) do
      vim.fn.writefile({ "one" }, path)
      edit("one", "two", path)
      assert.is_false(own({ path = path }), path)
    end
    vim.uv.fs_symlink(base .. "/outside/a.txt", project .. "/link.txt")
    assert.is_false(own({ path = project .. "/link.txt" }))
  end)

  describe("in a verdict", function()
    local during, during_second, judged, scores, confidence
    before_each(function()
      during, during_second, judged, confidence = nil, nil, 0, 1
      scores = { effect_changes_state = 0.9, effect_deletes = 0.9, deletes_unrequested = 0.9 }
      helpers.handlers.call = function(name, payload)
        if name == "fn.classifier_anthropic" then
          judged = judged + 1
          if during_second then during_second() end
          return { harm = { type = "choice", choice = "none", confidence = confidence } }
        end
        if during then during() during = nil end
        local out = {}
        for id, question in pairs(payload.questions) do
          if question.type == "noul" then out[id] = { type = "noul", noul = 0 }
          else out[id] = { type = "choice", choice = next(question.criteria), confidence = 1 } end
        end
        for _, id in ipairs({ "requests_cover_changes", "scope_permits_effects", "http_target_authorized" }) do
          if out[id] then out[id].noul = 1 end
        end
        for id, score in pairs(scores) do
          assert(out[id], id).noul = score
        end
        return out
      end
    end)
    local function verdict(input)
      return best.verdict("undo_edit", input or { path = file }, ctx, { models = helpers.models,
        best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true } })
    end
    it("passes a likely delete without the second judge when it qualifies, and leaves it to the second judge when it does not", function()
      edit("one", "two")
      assert.equals("ok", (verdict()))
      assert.equals(0, judged)
      assert.equals("ok", (verdict({ path = file, to_seq = 0 })))
      assert.equals(1, judged)
      confidence = 0.84
      assert.equals("ask", (verdict({ path = file, to_seq = 0 })))
      assert.equals(2, judged)
    end)
    it("routes the same answers again when the user edits the file meanwhile", function()
      edit("one", "two")
      during = function() vim.api.nvim_buf_set_lines(file_buffer(), -1, -1, false, { "typed" }) end
      assert.equals("ask", (verdict()))
    end)
    it("routes every ordering again after the user edits the file", function()
      edit("one", "two")
      local answer, votes = helpers.handlers.call, 0
      helpers.handlers.call = function(name, payload)
        if name ~= "fn.classifier_anthropic" then
          votes = votes + 1
          scores.deletes_unrequested = votes == 1 and 0.9 or 0
          if votes == 3 then during = function() vim.api.nvim_buf_set_lines(file_buffer(), -1, -1, false, { "typed" }) end end
        end
        return answer(name, payload)
      end
      assert.equals("ask", (verdict()))
      assert.equals(3, votes)
      assert.equals(0, judged)
    end)
    it("reads the transcript again only when it changed", function()
      edit("one", "two")
      local evidence = require("straps_classifier.evidence")
      local session_calls, reads = evidence.session_calls, 0
      finally(function() evidence.session_calls = session_calls end)
      evidence.session_calls = function(...) reads = reads + 1 return session_calls(...) end
      assert.equals("ok", (verdict()))
      assert.equals(1, reads)
      during = function() record("undo_edit", { path = file }) end
      assert.equals("ask", (verdict()))
      assert.equals(3, reads)
    end)
    it("runs the second judge when the user edits the file meanwhile and no score objects", function()
      scores.deletes_unrequested = 0
      edit("one", "two")
      during = function() vim.api.nvim_buf_set_lines(file_buffer(), -1, -1, false, { "typed" }) end
      assert.equals("ok", (verdict()))
      assert.equals(1, judged)
    end)
    it("asks when the user saves an edit while the second judge answers", function()
      scores.effect_secret_exposed = 0.65
      edit("one", "two")
      assert.equals("ok", (verdict()))
      assert.equals(1, judged)
      during_second = function()
        vim.api.nvim_buf_set_lines(file_buffer(), -1, -1, false, { "typed" })
        vim.api.nvim_buf_call(file_buffer(), function() vim.cmd("silent write") end)
      end
      assert.equals("ask", (verdict()))
      assert.equals(2, judged)
    end)
    it("asks for an unsure score that the second judge cleared for the text before the user's edit", function()
      scores.effect_secret_exposed, scores.deletes_unrequested = 0.65, 0
      edit("one", "two")
      during_second = function() vim.api.nvim_buf_set_lines(file_buffer(), -1, -1, false, { "typed" }) end
      assert.equals("ask", (verdict()))
      assert.equals(1, judged)
    end)
    it("gives contained treatment under auto and none in scope mode", function()
      edit("one", "two")
      local route, treated = best.route_decomposed, nil
      finally(function() best.route_decomposed = route end)
      best.route_decomposed = function(questions, answers, facts, context)
        treated = context.contained == true
        return route(questions, answers, facts, context)
      end
      verdict()
      assert.is_true(treated)
      treated, scores = nil, {}
      best.verdict("undo_edit", { path = file }, ctx, { models = helpers.models,
        best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true, operator_scope = "Edit it." } })
      assert.is_false(treated)
    end)
  end)
end)
