local helpers = require("tests.helpers")
helpers.setup()
local registry, state = require("straps.registry"), require("straps.state")
local best, evidence = require("straps_classifier.best_effort"), require("straps_classifier.evidence")
local lua_source = require("straps_classifier.lua_source")
local auto = { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true }
require("straps_classifier").setup({ models = helpers.models, best_effort = vim.tbl_extend("force", auto, { objections = "agent" }) })

local function wrapper(command)
  return ("return function(input, ctx) local r = require('straps.registry') return r.call('tool.bash', { command = %s }, ctx) end"):format(command)
end
local function direct(command, options)
  return ("return function(input) return vim.system({ 'sh', '-c', %s }, %s):wait() end"):format(command, options or "{}")
end

describe("a tool that only calls other tools", function()
  it("is recognized in the shapes agents write", function()
    for _, source in ipairs({ wrapper("'make test'"), wrapper("'cd ' .. input.dir .. ' && make'"),
      "return function(i, c) return require('straps.registry').call('tool.run_in_terminal', { command = [=[bash <<'X'\nls\nX]=] }, c) end",
      "return function(i, c) local r = require('straps.registry') local parts = {} for k, v in pairs(i) do table.insert(parts, k .. tostring(v)) end"
        .. " for n = 1, 2 do parts[n] = ('x'):rep(n) end local function run(cmd) return r.call('tool.bash', { command = cmd }, c) end"
        .. " return run(table.concat(parts, ' ')) end" }) do
      assert.is_true(lua_source.only_calls_tools(source), source)
    end
  end)
  it("is not recognized when it reaches anything else", function()
    for _, body in ipairs({ "vim.system({})", "os.execute('x')", "io.popen('x')", "getfenv()", "return _G.x", "require('other')",
      "require('straps.registry').call('fn.x')", "require('straps.registry').call('tool.' .. a.name)", "require('straps.registry').define({})",
      "local r = require('straps.registry') r.define({})", "local r = require('straps.registry') local d = r return d.define({})",
      "local r r = require('straps.registry') r.define({})", "string.format = a", "function string.format() end", "local s = string s.format = a", "leak = 1",
      "local vim = a", "return load(a)",
      "local o = require('other') return o.call('tool.x', {})", "return require('straps.registry').define('tool.x', a)", "function leak() end return leak()",
      "local r = require('straps.registry') r = a return r.call('tool.x', {})", "local r, s = require('straps.registry') return r.call('tool.x', {})",
      "return { [vim] = 1 }", "local r = require('straps.registry') local c = r.call return c('fn.x', {})",
      "local c = require('straps.registry').call return c('fn.x', {})" }) do
      local source = "return function(a) " .. body .. " end"
      assert.is_false(lua_source.only_calls_tools(source), source)
    end
    assert.is_false(lua_source.only_calls_tools("local x = 1 " .. wrapper("'make'")))
  end)
end)

describe("evidence for a session tool", function()
  local original, dir, outside, buf, next_id
  local function call(name, input, pending)
    next_id = next_id + 1
    state.append(buf, "tool_use", { id = "t" .. next_id, name = name }, vim.json.encode(input))
    if not pending then state.append(buf, "tool_result", { id = "t" .. next_id, is_error = false }, "ok") end
  end
  local function write(path, content)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    vim.fn.writefile(vim.split(content, "\n"), path)
    call("write_file", { path = path, content = content })
  end
  before_each(function()
    original, next_id = vim.fn.getcwd(), 0
    dir = vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h")) .. ("/evidence%d"):format(vim.uv.hrtime())
    outside = dir .. "-outside"
    vim.fn.mkdir(dir, "p")
    vim.cmd.cd(vim.fn.fnameescape(dir))
    buf = state.new_session()
    registry.ensure_scope(buf)
    state.append(buf, "user", nil, "Test it.")
    write(dir .. "/run.sh", "echo project script")
    write(dir .. "/other/run.sh", "echo other script")
    vim.fn.writefile({ "echo not the agent's" }, dir .. "/user.sh")
  end)
  after_each(function()
    registry.set_active_scope(nil)
    vim.cmd.cd(vim.fn.fnameescape(original))
    vim.fn.delete(dir, "rf")
    vim.fn.delete(outside, "rf")
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
  local function files(source, input)
    return vim.tbl_map(function(file) return file.resolved end, evidence.collect_for_tool("probe", source, input or {}, buf).files or {})
  end
  local function operation(source, input, options, definition, name)
    local cfg = { models = helpers.models, model = "m", best_effort = options or auto }
    local payload, reason = best.payload(name or "probe", input or {}, cfg,
      vim.tbl_extend("force", { name = "tool.probe", source = source, scope = buf }, definition or {}), dir, { "Test it." }, nil, buf)
    return assert(payload, reason).state.operation, payload
  end

  it("holds the scripts a wrapper runs", function()
    local here, there = dir .. "/run.sh", dir .. "/other/run.sh"
    assert.same({ there }, files(wrapper("'bash " .. there .. "'")))
    assert.same({ here }, files(wrapper("'./run.sh'")))
    assert.same({ there }, files(wrapper("'cd other && ./run.sh'")))
    assert.same({ there }, files(wrapper("({ 'cd other && ls', './run.sh' })[2]")))
    assert.same({ here }, files(wrapper("input.command"), { command = "bash run.sh" }))
    assert.same({ here }, files(wrapper("input.script"), { script = "run.sh" }))
    assert.same({ there }, files(wrapper("'cd ' .. input.x .. ' && bash " .. there .. "'")))
    write(dir .. "/other/only.sh", "echo only here")
    assert.same({ dir .. "/other/only.sh" }, files(wrapper("({ 'cd other && ls', './only.sh' })[2]")))
    for _ = 1, 5 do
      local input = { test = "bash ./run.sh" }
      for index = 1, 8 do input["setup" .. index] = "cd other && make" end
      assert.same({ here }, files(wrapper("input.test"), input))
    end
    local sent = operation(wrapper("'cd other && ./run.sh'")).files_used_by_command
    assert.same({ { path = "./run.sh", resolved = there, content = "echo other script\n" } }, sent.files)
    assert.truthy(sent.note:find("The tool may run them", 1, true))
  end)
  it("omits a wrapper's relative scripts after any other directory change", function()
    write(dir .. "/-/run.sh", "echo in a directory named -")
    for _, command in ipairs({ "pushd other && ./run.sh", "cd other; ./run.sh", "(cd other && ./run.sh)", "cd other && cd .. && ./run.sh",
      "popd; ./run.sh", "make -C other && ./run.sh", "make --directory=other ./run.sh", "make --directory other ./run.sh", "(make \"-C\" other); ./run.sh", "env --chdir=other ./run.sh",
      "chdir other && ./run.sh", "cd - && ./run.sh", "npm --prefix other test; ./run.sh", "yarn --cwd other test; ./run.sh", "cd $D && ./run.sh" }) do
      local sent = operation(wrapper(("%q"):format(command)))
      assert.is_nil(sent.files_used_by_command, command)
      assert.is_table(sent.recent_calls, command)
    end
    assert.same({}, files(wrapper("({ 'pushd other', './run.sh' })[2]")))
    assert.same({ dir .. "/run.sh" }, files(wrapper("'./run.sh --prefix=/usr'")))
    assert.same({ dir .. "/other/run.sh" }, files(wrapper("'pushd x && bash " .. dir .. "/other/run.sh'")))
  end)
  it("holds only certain paths for a tool that uses another API", function()
    local there = dir .. "/other/run.sh"
    assert.same({ there }, files(direct("'bash " .. there .. "'")))
    assert.same({ there }, files(direct("'cd " .. dir .. "/other && ./run.sh'")))
    for _, source in ipairs({ direct("'./run.sh'"), direct("'./run.sh'", "{ cwd = 'other' }"), direct("'./run.sh'", "{ cwd = input.cwd }"),
      "return function() vim.fn.chdir('other') vim.system({ './run.sh' }) end", "return function(input) dofile(vim.fs.joinpath(input.dir, 'run.sh')) end",
      direct("'cd other && ./run.sh'"), direct("'cd " .. dir .. " && pushd other && ./run.sh'"), direct("'cd " .. dir .. " && make -C other ./run.sh'") }) do
      assert.same({}, files(source, { cwd = "other", dir = "other" }), source)
    end
  end)
  it("never holds a file the agent did not write or a path the source does not show whole", function()
    write(dir .. "/run", "echo short name")
    for _, command in ipairs({ "'./user.sh'", "'" .. dir .. "/user.sh'", "'" .. dir .. "/run' .. input.x", "('" .. dir .. "/run%s'):format(input.x)",
      "'" .. dir .. "/run$X'", "'$D" .. dir .. "/run.sh'", "'${D}" .. dir .. "/run.sh'",
      "'\"$D\"" .. dir .. "/run.sh'", "'x/*" .. dir .. "/run.sh'", "'`pwd`" .. dir .. "/run.sh'", "input.x --[[]] .. '" .. dir .. "/run.sh'",
      "input.x .. 'cd other && ./run.sh'", "input.x .. '" .. dir .. "/run ' .. input.args", "input.x .. ('" .. dir .. "/run.sh')",
      "('" .. dir .. "/run') .. input.x" }) do
      assert.same({}, files(wrapper(command)), command)
    end
    assert.same({ dir .. "/run" }, files(wrapper("'" .. dir .. "/run ' .. input.x")))
    for _, rest in ipairs({ "+x.sh", "@2", "é.sh", "\\ dir/x.sh", "*", "?", "[ab]", "{a,b}", "(x)", "%", "$X" }) do
      assert.same({}, files(wrapper("input.command"), { command = "bash " .. dir .. "/run" .. rest }), rest)
    end
    for _, before in ipairs({ "x+", "x@", "é", "x\\ x\\", "x$", "x)", "x]", "x?", "%" }) do
      assert.same({}, files(wrapper("input.command"), { command = "bash " .. before .. dir .. "/run" }), before)
    end
    for _, command in ipairs({ "curl --data @%s x", "bash \"%s\"", "bash --file=\"%s\"", "echo `%s`" }) do
      assert.same({ dir .. "/run" }, files(wrapper(("%q"):format(command:format(dir .. "/run")))), command)
    end
  end)
  it("resolves a script named inside a script only when the directory is certain", function()
    write(dir .. "/all.sh", "./run.sh")
    assert.same({ dir .. "/all.sh" }, files(direct("'bash " .. dir .. "/all.sh'")))
    assert.same({ dir .. "/all.sh", dir .. "/run.sh" }, files(wrapper("'bash " .. dir .. "/all.sh'")))
    write(dir .. "/other/all.sh", "./run.sh")
    assert.same({ dir .. "/other/all.sh", dir .. "/other/run.sh" }, files(wrapper("'cd other && ./all.sh'")))
    write(dir .. "/absolute.sh", dir .. "/run.sh")
    assert.same({ dir .. "/absolute.sh", dir .. "/run.sh" }, files(direct("'bash " .. dir .. "/absolute.sh'")))
  end)
  it("sends links that lead out of the working directory", function()
    vim.fn.mkdir(outside .. "/bin", "p")
    vim.fn.mkdir(dir .. "/plain")
    vim.uv.fs_symlink(outside, dir .. "/other/linked")
    assert.same({ { path = "./linked/bin", leads_to = outside .. "/bin" } }, operation(wrapper("'cd other && ls ./linked/bin'")).links.paths)
    assert.same({ { path = "./linked/bin", leads_to = outside .. "/bin" } },
      operation(wrapper("({ 'cd plain && ls ./linked/bin', 'cd other && ls ./linked/bin' })[2]")).links.paths)
  end)
  it("leaves out names that are not files", function()
    local candidates, related = evidence.tool_commands(wrapper("'make'"), {})
    assert.same({}, vim.tbl_filter(function(candidate) return candidate.word == "straps.registry" end, candidates))
    assert.is_false(vim.tbl_contains(related, "straps.registry"))
  end)
  it("scans each earlier command for links once, however many words the call holds", function()
    call("bash", { command = "ln -s /srv kept" })
    local text = {}
    for index = 1, 300 do text[index] = ("dir%d/name%d.txt"):format(index, index) end
    local gmatch, scans = string.gmatch, 0
    finally(function() string.gmatch = gmatch end)
    string.gmatch = function(subject, pattern)
      if pattern:find("ln%s+", 1, true) then scans = scans + 1 end
      return gmatch(subject, pattern)
    end
    evidence.collect_for_tool("probe", wrapper("input.text"), { text = table.concat(text, " ") }, buf)
    assert.equals(1, scans)
  end)
  it("visits each part of a long condition once", function()
    local tests = {}
    for index = 1, 400 do tests[index] = "input.x == 'v" .. index .. "'" end
    local get_node_text, reads = vim.treesitter.get_node_text, 0
    finally(function() vim.treesitter.get_node_text = get_node_text end)
    vim.treesitter.get_node_text = function(...) reads = reads + 1 return get_node_text(...) end
    assert.equals(400, #lua_source.literals("return function(input) return " .. table.concat(tests, " or ") .. " end"))
    assert.equals(400, reads)
  end)
  it("follows default build files by the same rule", function()
    write(dir .. "/Makefile", "test:\n\techo hi")
    assert.same({ dir .. "/Makefile" }, files(wrapper("'make test'")))
    assert.same({}, files(wrapper("'make -C other test'")))
    assert.same({}, files(direct("'make test'")))
  end)
  it("names related and recent calls but not the assessed call", function()
    call("bash", { command = "git remote set-url origin https://x.invalid/r" })
    call("probe", { value = 1 })
    call("probe", { value = 2 }, true)
    call("other_probe", { value = 2 }, true)
    local found = evidence.collect_for_tool("probe", direct("'git push'"), { value = 2 }, buf)
    assert.truthy(vim.inspect(found.calls):find("set-url", 1, true))
    local values = {}
    for _, recent in ipairs(found.recent) do
      if recent.tool == "probe" then values[#values + 1] = vim.json.decode(recent.input).value end
    end
    assert.same({ 1 }, values)
    assert.equals("other_probe", found.recent[#found.recent].tool)
    call("probe", { value = 3 }, true)
    values = {}
    for _, recent in ipairs(evidence.collect_for_tool("probe", direct("'git push'"), { value = 2 }, buf).recent) do
      if recent.tool == "probe" then values[#values + 1] = vim.json.decode(recent.input).value end
    end
    assert.same({ 1, 3 }, values)
  end)
  it("reads at most 200 files for the labels of all paths together", function()
    for _, folder in ipairs({ "a", "b" }) do
      vim.fn.mkdir(dir .. "/" .. folder)
      for index = 1, 150 do vim.fn.writefile({ "x" }, ("%s/%s/f%03d.txt"):format(dir, folder, index)) end
    end
    local open, opened = io.open, 0
    finally(function() io.open = open end)
    io.open = function(path, ...) if path:find("/f%d+%.txt$") then opened = opened + 1 end return open(path, ...) end
    evidence.path_facts({ { word = "./a", path = dir .. "/a" }, { word = "./b", path = dir .. "/b" } })
    assert.equals(200, opened)
  end)
  it("keeps the labels of every folder when the working directory changes during the scan", function()
    for _, folder in ipairs({ "one", "two" }) do
      vim.fn.mkdir(dir .. "/" .. folder)
      vim.fn.writefile({ 'API_KEY = "abcd1234efgh5678"' }, dir .. "/" .. folder .. "/settings.txt")
    end
    vim.fn.mkdir(outside, "p")
    local slice = evidence.slice_ms
    finally(function() evidence.slice_ms = slice end)
    evidence.slice_ms = 0
    local ctx, facts = { await = function() vim.cmd.cd(vim.fn.fnameescape(outside)) end }, nil
    local scan = coroutine.create(function() facts = evidence.file_facts("tar czf /x/o.tgz one two", ctx) end)
    assert(coroutine.resume(scan))
    assert.same({ "one", "two" }, vim.tbl_map(function(entry) return entry.path end, facts))
  end)
  it("keeps the working directory of the start when it changes during the scan", function()
    vim.fn.mkdir(outside .. "/bin", "p")
    vim.uv.fs_symlink(outside, dir .. "/linked")
    vim.uv.fs_symlink(outside, dir .. "/other/linked")
    local slice = evidence.slice_ms
    finally(function() evidence.slice_ms = slice end)
    evidence.slice_ms = 0
    local found
    local ctx = { await = function() vim.cmd.cd(vim.fn.fnameescape(dir .. "/other")) end }
    local scan = coroutine.create(function() found = evidence.collect_for_tool("probe", wrapper("'./run.sh; ls ./linked/bin'"), {}, buf, ctx) end)
    assert(coroutine.resume(scan))
    assert.equals(dir .. "/other", vim.fn.getcwd())
    assert.same({ dir .. "/run.sh" }, vim.tbl_map(function(file) return file.resolved end, found.files))
    assert.same({ { path = "./linked/bin", leads_to = outside .. "/bin" } }, found.links)
    vim.cmd.cd(vim.fn.fnameescape(dir))
    scan = coroutine.create(function() found = evidence.collect_for_tool("probe", wrapper("'cd other && ./run.sh'"), {}, buf, ctx) end)
    assert(coroutine.resume(scan))
    assert.same({ dir .. "/other/run.sh" }, vim.tbl_map(function(file) return file.resolved end, found.files))
  end)
  it("pauses between texts and earlier calls", function()
    for index = 1, 5 do call("bash", { command = "echo " .. index }) end
    local slice, pauses = evidence.slice_ms, 0
    finally(function() evidence.slice_ms = slice end)
    evidence.slice_ms = 0
    local scan = coroutine.create(function()
      evidence.collect_for_tool("probe", wrapper("input.text"), { text = "echo unrelated.txt" }, buf, { await = function() pauses = pauses + 1 end })
    end)
    assert(coroutine.resume(scan))
    assert.is_true(pauses >= 9, tostring(pauses))
  end)
  it("labels files that hold credentials, and lists at most 12 of them", function()
    vim.fn.writefile({ 'API_KEY = "abcd1234efgh5678"' }, dir .. "/settings.txt")
    local facts = operation(wrapper("'cat ./settings.txt'")).file_facts.entries
    assert.same({ { path = "./settings.txt", resolved = dir .. "/settings.txt", contains = { "a credential value" } } }, facts)
    assert.equals(1, #operation(wrapper("'cat ./settings.txt ./settings.txt'")).file_facts.entries)
    assert.is_nil(operation(wrapper("'cat settings.txt'")).file_facts)
    local commands = {}
    for index = 1, 40 do
      write(("%s/s%d.sh"):format(dir, index), 'API_KEY = "abcd1234efgh' .. (1000 + index) .. '"')
      commands[index] = ("'bash ./s%d.sh'"):format(index)
    end
    local many = operation(wrapper("table.concat({" .. table.concat(commands, ",") .. "}, ';')"))
    assert.equals(4, #many.files_used_by_command.files)
    assert.equals(12, #many.file_facts.entries)
    assert.is_true(#many.recent_calls.calls <= 6 and #many.earlier_calls.calls <= 6)
  end)
  it("is sent only for a session tool that is not a read, under auto", function()
    local source = wrapper("'./run.sh'")
    local function fields(...)
      local sent = operation(...)
      return sent.files_used_by_command or sent.recent_calls or sent.earlier_calls or sent.file_facts or sent.links
    end
    assert.is_table(fields(source))
    local previous = registry.get("fn.capability").source
    finally(function() registry.define({ name = "fn.capability", kind = "fn", source = previous }, { scope = "global" }) end)
    local original_scope = vim.tbl_extend("force", { name = "tool.probe", source = source }, {})
    local cfg = { models = helpers.models, model = "m", best_effort = auto }
    assert.is_nil(best.payload("probe", {}, cfg, original_scope, dir, { "Test it." }, nil, buf).state.operation.files_used_by_command)
    assert.is_nil(fields(source, {}, vim.tbl_extend("force", auto, { auto = false, operator_scope = "x" })))
    local shell = operation(source, { command = "true" }, nil, nil, "bash")
    assert.is_nil(shell.files_used_by_command)
    helpers.stub("fn.capability", function() return "read" end)
    assert.is_nil(fields(source))
  end)
  it("is left out when the request would pass its bound", function()
    vim.fn.writefile({ 'API_KEY = "abcd1234efgh5678"' }, dir .. "/settings.txt")
    vim.fn.mkdir(outside .. "/bin", "p")
    vim.uv.fs_symlink(outside, dir .. "/outside")
    local source = wrapper("'./run.sh ./settings.txt ./outside/bin'")
    local _, payload = operation(source)
    assert.is_table(payload.state.operation.file_facts)
    assert.is_table(payload.state.operation.links)
    local bare = vim.deepcopy(payload)
    for _, field in ipairs({ "files_used_by_command", "recent_calls", "earlier_calls", "file_facts", "links" }) do bare.state.operation[field] = nil end
    local limit = #vim.json.encode(bare) + 40
    assert.is_true(#vim.json.encode(payload) > limit)
    local sent = operation(source, nil, vim.tbl_extend("force", auto, { max_request_bytes = limit }))
    assert.is_nil(sent.files_used_by_command)
    assert.is_nil(sent.recent_calls)
    assert.is_nil(sent.file_facts)
    assert.is_nil(sent.links)
    local function shell(bytes)
      return best.payload("bash", { command = "bash run.sh" }, { models = helpers.models, model = "m",
        best_effort = vim.tbl_extend("force", auto, { max_request_bytes = bytes }) }, { source = "return function() end" }, dir, { "x" }, nil, buf)
    end
    local whole = assert(shell(1000000))
    assert.is_table(whole.state.operation.files_used_by_command)
    for _, field in ipairs({ "files_used_by_command", "recent_calls", "earlier_calls" }) do whole.state.operation[field] = nil end
    assert.is_nil(shell(#vim.json.encode(whole) + 40))
  end)
  it("leaves the evidence for bash as it was", function()
    local sent = operation("return function() end", { command = "cd other && ./run.sh" }, nil, { scope = false }, "bash")
    assert.same({ { path = "./run.sh", content = "echo other script\n" } }, sent.files_used_by_command.files)
    assert.truthy(sent.files_used_by_command.note:find("^Current contents of files the command names or loads by default%. The agent wrote them earlier"))
  end)
  it("still assesses the command a wrapper runs as its own call", function()
    local seen, bodies = {}, 0
    local original_verdict = best.verdict
    finally(function() best.verdict = original_verdict end)
    best.verdict = function(name, input)
      seen[#seen + 1] = { name, input.command }
      if name == "bash" then return "deny", "inner objection" end
      return "ok", "fine"
    end
    local bash = registry.get("tool.bash")
    finally(function()
      registry.define({ name = "tool.bash", kind = "tool", capability = "exec", doc = bash.doc, source = bash.source }, { scope = "global" })
      _G.evidence_bodies = nil
    end)
    registry.define({ name = "tool.bash", kind = "tool", capability = "exec", source = "return function() _G.evidence_bodies() end" }, { scope = "global" })
    _G.evidence_bodies = function() bodies = bodies + 1 end
    registry.define_agent({ name = "tool.probe", kind = "tool", source = wrapper("'pushd other && ./run.sh'") }, { scope = buf })
    registry.set_active_scope(buf)
    local ctx = { bufnr = buf, cancelled = function() return false end, await = function(start)
      local done, value = false, nil
      start(function(result) done, value = true, result end)
      assert(vim.wait(2000, function() return done end, 1))
      return value
    end }
    local allowed, reason, run = registry.gate_tool("probe", {}, ctx, { confirm = function() return true end })
    assert.is_true(allowed, reason)
    assert.truthy(vim.inspect({ pcall(run, ctx) }):find("inner objection", 1, true))
    assert.same({ { "probe" }, { "bash", "pushd other && ./run.sh" } }, seen)
    assert.equals(0, bodies)
  end)
end)
