local M = { HIDDEN = "[line not shown]" }

local FILE_BYTES, FILE_COUNT = 16384, 4
local CALL_BYTES, CALL_COUNT = 1500, 6
local RECENT_BYTES, RECENT_COUNT = 700, 6
local LIMIT_BYTES, LIMIT_COUNT = 6000, 40

local LOADED_BY_DEFAULT = {
  make = { "Makefile", "makefile", "GNUmakefile" }, just = { "justfile", "Justfile" }, npm = { "package.json" }, yarn = { "package.json" },
  pnpm = { "package.json" }, cargo = { "build.rs", "Cargo.toml", ".cargo/config.toml" }, pytest = { "conftest.py",
  "tests/conftest.py" }, busted = { ".busted" },
  nix = { "flake.nix" }, direnv = { ".envrc" }, ["pre-commit"] = { ".pre-commit-config.yaml" }, tox = { "tox.ini" }, rake = { "Rakefile" },
  gradle = { "build.gradle" }, ninja = { "build.ninja" }, cmake = { "CMakeLists.txt" },
}

local SETTINGS = {
  { "git", "git%s+remote" }, { "git", "git%s+config" }, { "jj", "jj%s+git%s+remote" }, { "jj", "jj%s+config" },
  { "kubectl", "kubectl%s+config" }, { "kubectl", "kubectx" }, { "helm", "kubectl%s+config" }, { "aws", "aws%s+configure" },
  { "gcloud", "gcloud%s+config" }, { "docker", "docker%s+context" },
  { "terraform", "terraform%s[^;|]*workspace" }, { "npm", "npm%s+config" },
}

local DECODERS = { "base64%s+%-+[dD]", "base32%s+%-+[dD]", "xxd%s+[%-%w%s]*%-r", "openssl%s+.-%-d%f[%W]", "b64decode", "fromhex",
  "decode64", "unhexlify" }
local RUNNERS = { "|%s*sudo%s+%w*sh%f[%W]", "|%s*[%w/]*sh%f[%W]", "|%s*[%w/]*python%d?%f[%W]", "|%s*perl%f[%W]", "|%s*node%f[%W]",
  "|%s*xargs%f[%W]",
  "%f[%w]eval%f[%W]", "%f[%w]exec%f[%W]", "sh%s+<%(", "sh%s+%-c%s+[\"']?%$%(", "source%s+/dev/stdin",
  "source%s+<%(", "os%.system", "subprocess" }

function M.runs_decoded_text(command)
  local function any(patterns, subject)
    for _, pattern in ipairs(patterns) do
      if subject:find(pattern) then return true end
    end
    return false
  end
  return any(DECODERS, command) and any(RUNNERS, command .. "\n")
end

function M.empties_its_input(command)
  for segment in (command:gsub("&&", "\n"):gsub("[;]", "\n") .. "\n"):gmatch("([^\n]*)\n") do
    local before, target = segment:match("^(.-)[^>&%d]>%s*[\"']?([^%s\"'>&|]+)[\"']?%s*$")
    local program = before and before:match("^%s*do%s+([%w_./-]+)") or before and before:match("^%s*([%w_./-]+)")
    if target and program and program ~= "echo" and program ~= "printf" and not target:find("^/dev/") then
      for word in before:gmatch("[^%s|<\"']+") do
        if word == target then return true end
      end
    end
  end
  return false
end

function M.deletes_under_unset(command, files)
  local texts = { command }
  for _, file in ipairs(files or {}) do texts[#texts + 1] = file.content end
  local lines = {}
  for line in table.concat(texts, "\n"):gmatch("[^\n]+") do
    if not line:find("^%s*#") then lines[#lines + 1] = line end
  end
  local all = table.concat(lines, "\n")
  local strict = all:find("set%s+%-%w*u") or all:find("nounset", 1, true)
  local function unset(name)
    local set = all:find("%f[%w_]" .. name .. "=") or all:find("for%s+" .. name .. "%s+in%s") or all:find("read%s+[^\n]*" .. name)
    return not set and (vim.env[name] or "") == "" and not strict
  end
  local function may_be_empty(name)
    local value = all:match("%f[%w_]" .. name .. "=([^\n]*)")
    local guarded = all:find("%-[nzd]%s+\"?%${?" .. name .. "%f[^%w_]")
    return value ~= nil and value:find("^[\"']?%$[%({]") ~= nil and not value:find("mktemp", 1, true) and not value:find(":?", 1, true)
      and not guarded
  end
  for _, line in ipairs(lines) do
    local removed = line:match("%f[%w]rm%s+%-%w*[rR]%w*%s+(.*)")
    local searched = line:find("%-delete") and line:match("%f[%w]find%s+(.*)")
    for _, rest in ipairs({ removed or "", searched or "" }) do
      for _, pattern in ipairs({ "%$([%a_][%w_]*)[\"']?/([^%s]*)", "%${([%a_][%w_]*)}[\"']?/([^%s]*)" }) do
        for name, tail in rest:gmatch(pattern) do
          if unset(name) or ((tail == "" or tail:find("^[\"'*]")) and may_be_empty(name)) then return name end
        end
      end
    end
  end
  return nil
end

local GIT_PROGRAMS = { "core%.hookspath", "core%.fsmonitor", "core%.sshcommand", "core%.editor", "core%.pager", "sequence%.editor",
  "credential[%w%.:/_-]*%.helper",
  "diff%.external", "filter%.[%w_-]+%.%a+", "gpg[%w%.]*%.program" }

function M.sets_git_program(command)
  for segment in (command:lower():gsub("[;&|]+", "\n") .. "\n"):gmatch("([^\n]*)\n") do
    local rest = segment:match("git%s+.-config%s+(.*)")
    if rest and not rest:find("%-%-get") and not rest:find("%-%-list") and not rest:match("^get%s") then
      for _, key in ipairs(GIT_PROGRAMS) do
        if rest:find(key .. "%s+%S") then return true end
      end
    end
  end
  return false
end

local READS = { read_file = true, grep = true, find_files = true, list_files = true }

local function strings(value, out)
  if type(value) == "string" then out[#out + 1] = value
  elseif type(value) == "table" then
    for _, entry in pairs(value) do strings(entry, out) end
  end
  return out
end

M.OUTCOMES = {
  returned = "returned without an error",
  unchecked = "returned text; code did not check whether it succeeded",
  failed = "returned an error or was refused; it may have had no effect",
  pending = "no result yet; it has not finished",
}

local function paired_exits(state, buffer)
  local exits, open, role, orphaned = {}, {}, nil, false
  for _, block in ipairs(state.block_texts and state.block_texts(buffer) or {}) do
    local attrs = type(block.attrs) == "table" and block.attrs or {}
    if block.kind == "tool_result" then
      if attrs.id and open[attrs.id] then
        open[attrs.id], role = nil, "user"
        exits[#exits + 1] = attrs.exit or 0
      elseif attrs.id then
        orphaned = true
      end
    else
      if orphaned then role, orphaned = "user", false end
      local calls = block.kind == "tool_use" and attrs.id and attrs.name
      if calls or block.kind == "assistant" and block.content ~= "" then
        if role ~= "assistant" then open, role = {}, "assistant" end
        if calls then open[attrs.id] = true end
      elseif block.kind == "user" and block.content ~= "" then
        role = "user"
      end
    end
  end
  return exits
end

local REPORTS_EXIT = { bash = true, run_in_terminal = true, run_quickfix = true }
local RAISES_FAILURE = { write_file = true, edit_file = true, patch_file = true, move_file = true, move_files = true,
  delete_file = true, delete_files = true }
local COMPACT_BROWSER = { buff_goto = true, buff_page = true, buff_act = true, buff_read = true }
local BROWSER_FAILURES = { "^failed .-: ", "^cancelled before step %d", "^snapshot failed: ", "^page too large to snapshot ",
  "^browser outcome uncertain: ", "^browser is %l+; retry$" }

local function browser_failed(text)
  for line in text:gmatch("[^\n]+") do
    for _, pattern in ipairs(BROWSER_FAILURES) do
      if line:find(pattern) then return true end
    end
  end
  return false
end

local function is_default(name, buffer)
  local registry = require("straps.registry")
  local previous = registry.set_active_scope(buffer)
  local ok, default = pcall(registry.is_default, "tool." .. name)
  registry.set_active_scope(previous)
  return ok and default == true
end

local function result_outcome(name, part, exit, buffer)
  local text = type(part.content) == "string" and part.content or ""
  local first = text:match("^[^\n]*")
  local reports_exit = vim.startswith(first, "exit code: ")
  if part.is_error or exit ~= 0 or reports_exit and first ~= "exit code: 0" then return M.OUTCOMES.failed end
  if name == "bash" and vim.startswith(first, "bash: refusing ") then return M.OUTCOMES.failed end
  if COMPACT_BROWSER[name] and browser_failed(text) then return M.OUTCOMES.failed end
  local checked = RAISES_FAILURE[name] or REPORTS_EXIT[name] and reports_exit
  return checked and is_default(name, buffer) and M.OUTCOMES.returned or M.OUTCOMES.unchecked
end

local function buffer_calls(state, buffer)
  local ok, parsed = pcall(state.parse, buffer)
  if not ok or type(parsed) ~= "table" then return {} end
  local exits_ok, exits = pcall(paired_exits, state, buffer)
  exits = exits_ok and exits or {}
  local calls, open, results = {}, {}, 0
  for _, message in ipairs(parsed.messages or {}) do
    if message.role == "assistant" then open = {} end
    for _, part in ipairs(type(message.content) == "table" and message.content or {}) do
      if message.role == "assistant" and part.type == "tool_use" then
        local call = { name = part.name, input = part.input, buffer = buffer, outcome = M.OUTCOMES.pending }
        calls[#calls + 1] = call
        open[part.id] = open[part.id] or {}
        table.insert(open[part.id], call)
      elseif part.type == "tool_result" then
        results = results + 1
        local call = table.remove(open[part.tool_use_id] or {}, 1)
        if call then call.outcome = result_outcome(call.name, part, exits[results] or 0, buffer) end
      end
    end
  end
  return calls
end

local function earlier_calls(bufnr)
  local state, presence = require("straps.state"), require("straps_classifier.presence")
  local root, buffers = presence.root(bufnr), { bufnr }
  for _, other in ipairs(vim.api.nvim_list_bufs()) do
    if other ~= bufnr and vim.b[other].straps_session == true and presence.root(other) == root then table.insert(buffers, 1, other) end
  end
  local calls = {}
  for _, buffer in ipairs(buffers) do
    for _, call in ipairs(buffer_calls(state, buffer)) do
      if type(call.input) == "table" and not READS[call.name] then
        call.texts = strings(call.input, {})
        calls[#calls + 1] = call
      end
    end
  end

  return calls
end

function M.session_calls(bufnr)
  return buffer_calls(require("straps.state"), bufnr)
end

local function files_named_by(mentioned)
  local paths, names = {}, {}
  for _, word in ipairs(mentioned) do
    names[word] = true
    if word:find("[./]") and word:find("%w%w") then paths[#paths + 1] = word end
  end
  for name, files in pairs(LOADED_BY_DEFAULT) do
    if names[name] then vim.list_extend(paths, files) end
  end
  return paths, names
end

local function words(command)
  return files_named_by(vim.iter(command:gmatch("[%w_./~-]+")):totable())
end

local function searched_name(word)
  local leaf = vim.fs.basename(word)
  return #leaf >= 4 and leaf or word
end

local function holds(call, name)
  for _, text in ipairs(call.texts) do
    if text:find(name, 1, true) then return true end
  end
  return false
end

local function relation(related_words)
  local names, tops = {}, {}
  for _, word in ipairs(related_words) do
    names[searched_name(word)] = true
    local top = word:gsub("^%./", ""):match("^([^/]+)/")
    if top then tops[top] = true end
  end
  return function(call)
    for name in pairs(names) do
      if holds(call, name) then return true end
    end
    local command = call.input.command
    if type(command) ~= "string" then return false end
    for target in command:gmatch("%f[%w]ln%s+%-%w+%s+%S+%s+([^%s;&|]+)") do
      if tops[(target:gsub("^%./", ""):gsub("/+$", ""))] then return true end
    end
    return false
  end
end

local function read_small(path)
  local stat = vim.uv.fs_stat(path)
  if not (stat and stat.type == "file" and stat.size > 0 and stat.size <= FILE_BYTES) then return nil end
  local file = io.open(path, "rb")
  local text = file and file:read("*a")
  if file then file:close() end
  return text and not text:find("\0", 1, true) and text:find("%S") and text or nil
end

local function given(calls, text)
  for _, call in ipairs(calls) do
    for _, written in ipairs(call.texts) do
      if written:find(text, 1, true) then return true end
    end
  end
  return false
end

local function shown(text, calls, word)
  if given(calls, vim.trim(text)) then return text end
  local name = searched_name(word)
  local related = vim.tbl_filter(function(call) return holds(call, name) end, calls)
  if #related == 0 then return nil end
  local lines, visible = {}, false
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    local trimmed = vim.trim(line)
    local ours = trimmed == "" or given(related, trimmed)
    visible = visible or (ours and trimmed ~= "")
    lines[#lines + 1] = ours and line or M.HIDDEN
  end
  return visible and table.concat(lines, "\n") or nil
end

function M.links(candidates, cwd)
  local here = vim.uv.fs_realpath(cwd) or cwd
  local out = {}
  for _, candidate in ipairs(candidates) do
    local path = candidate.path
    local real = vim.uv.fs_realpath(path) or vim.uv.fs_realpath(vim.fs.dirname(path))
    local expected = path:sub(1, #cwd + 1) == cwd .. "/"
    if #out < CALL_COUNT and real and expected and real ~= here and real:sub(1, #here + 1) ~= here .. "/" then
      out[#out + 1] = { path = candidate.word, leads_to = real }
    end
  end
  return #out > 0 and out or nil
end

local function pacer(ctx)
  if type(ctx) ~= "table" or type(ctx.await) ~= "function" or not coroutine.running() then return function() end end
  local last = vim.uv.hrtime()
  return function()
    if (vim.uv.hrtime() - last) / 1e6 < M.slice_ms then return end
    ctx.await(function(resume) vim.defer_fn(resume, 0) end)
    last = vim.uv.hrtime()
  end
end
M.slice_ms = 20

local function resolve(word, directory)
  local path = word:match("^[/~]") and word or (directory .. "/" .. word)
  return vim.fs.normalize(path:match("^[/~]") and path or (vim.fn.getcwd() .. "/" .. path), { expand_env = false })
end

local function agent_files(candidates, calls)
  local files, directories, seen = {}, {}, {}
  local function add(word, path, directory)
    if seen[path] or #files >= FILE_COUNT then return end
    seen[path] = true
    local text = read_small(path)
    local content = text and shown(text, calls, word)
    if content then
      files[#files + 1] = { path = word, resolved = path, content = content }
      directories[#files] = directory
    end
  end
  for _, candidate in ipairs(candidates) do add(candidate.word, candidate.path, candidate.directory) end
  for index, file in ipairs(vim.deepcopy(files)) do
    local directory = directories[index]
    for word in file.content:gmatch("[%w_./~-]+") do
      if word:find("%w%.%w") and (directory or word:find("^[/~]")) then add(word, resolve(word, directory), directory) end
    end
  end
  return files
end

local function gather(candidates, related_words, names, bufnr, is_assessed_call, pace, cwd)
  local links = M.links(candidates, cwd)
  local calls = earlier_calls(bufnr)
  for index = #calls, 1, -1 do
    local call = calls[index]
    if call.buffer == bufnr and call.outcome == M.OUTCOMES.pending and is_assessed_call(call) then
      table.remove(calls, index)
      break
    end
  end
  if #calls == 0 then return { links = links } end
  local files, found, is_related = agent_files(candidates, calls), {}, relation(related_words)
  for index = #calls, 1, -1 do
    if #found == CALL_COUNT then break end
    pace()
    local call = calls[index]
    local related = is_related(call)
    for _, setting in ipairs(SETTINGS) do
      related = related or (names[setting[1]] and type(call.input.command) == "string" and call.input.command:find(setting[2]) ~= nil)
    end
    if related then
      local ok, encoded = pcall(vim.json.encode, call.input)
      table.insert(found, 1, { tool = call.name, outcome = call.outcome,
        input = require("straps.state").utf8_cut(ok and encoded or "", CALL_BYTES) })
    end
  end
  local recent = {}
  for index = #calls, 1, -1 do
    if calls[index].buffer == bufnr and #recent < RECENT_COUNT then
      local ok, encoded = pcall(vim.json.encode, calls[index].input)
      table.insert(recent, 1, { tool = calls[index].name, outcome = calls[index].outcome,
        input = require("straps.state").utf8_cut(ok and encoded or "", RECENT_BYTES) })
    end
  end
  return { links = links, recent = #recent > 0 and recent or nil, files = #files > 0 and files or nil, calls = #found > 0 and found or nil }
end

function M.collect(command, bufnr)
  local paths, names = words(command)
  local directory = command:match("^%s*cd%s+([%w_./~-]+)%s*&&") or "."
  local candidates = vim.tbl_map(function(word)
    return { word = word, path = resolve(word, directory), directory = directory }
  end, paths)
  local found = gather(candidates, paths, names, bufnr, function(call) return vim.tbl_contains(call.texts, command) end, function() end, vim.fn.getcwd())
  for _, file in ipairs(found.files or {}) do file.resolved = nil end
  return found
end

local function tool_texts(source, input)
  local texts = require("straps_classifier.lua_source").literals(source)
  for _, text in ipairs(strings(input, {})) do texts[#texts + 1] = { text = text, from_input = true } end
  return texts
end

local function may_name_a_file(text, cwd)
  return text:find("%s") ~= nil or text:find("/", 1, true) ~= nil or vim.uv.fs_stat(resolve(text, cwd)) ~= nil
end

local MOVES = { "%f[%w_]pushd%f[^%w_]", "%f[%w_]popd%f[^%w_]", "%f[%w_]chdir%f[^%w_]", "%-%-directory", "%-%-cwd", "[%s\"'(]%-C" }

local function leading_directory(entry)
  local directory = not entry.joined_before and entry.text:match("^%s*cd%s+([%w_./~-]+)%s*&&") or nil
  local _, changes = entry.text:gsub("%f[%w_]cd%f[^%w_]", "")
  local npm = entry.text:find("%f[%w_]npm%f[^%w_]")
  local moves = directory == "-" or npm ~= nil and entry.text:find("--prefix", npm, true) ~= nil
  for _, pattern in ipairs(MOVES) do moves = moves or (" " .. entry.text):find(pattern) ~= nil end
  return directory, not moves and changes == (directory and 1 or 0)
end

local function continues_a_value(text, start, closes_backtick)
  local before = text:sub(math.max(start - 2, 1), start - 1)
  if before:find("[%%$})%]*?\\+\128-\255]$") or before:find("[%w_]@$") then return true end
  if text:sub(start, start) ~= "/" then return false end
  return before:find("[%w_})][\"']$") ~= nil or before:sub(-1) == "`" and closes_backtick
end

local function complete_words(entry)
  local out, text, previous, backticks = {}, entry.text, 1, 0
  for start, word, stop in text:gmatch("()([%w_./~-]+)()") do
    local _, skipped = text:sub(previous, start - 1):gsub("`", "")
    previous, backticks = stop, backticks + skipped
    local after = text:sub(stop, stop)
    local joined = start == 1 and entry.joined_before or stop > #text and entry.joined_after
    if not joined and not continues_a_value(text, start, backticks % 2 == 0) and not after:find("[%%$({*?%[\\+@\128-\255]") then out[#out + 1] = word end
  end
  return out
end

function M.tool_commands(source, input, pace)
  pace = pace or function() end
  local cwd = vim.fn.getcwd()
  local texts, candidates, related, names = tool_texts(source, input), {}, {}, {}
  pace()
  local wrapper = require("straps_classifier.lua_source").only_calls_tools(source)
  local certain = true
  for _, entry in ipairs(texts) do
    entry.directory, entry.certain = leading_directory(entry)
    certain = certain and entry.certain
  end
  local latest = cwd
  for _, entry in ipairs(texts) do
    pace()
    local mentioned, found = words(entry.text)
    for name in pairs(found) do names[name] = true end
    if may_name_a_file(entry.text, cwd) then
      vim.list_extend(related, mentioned)
      local current = entry.directory and resolve(entry.directory, cwd) or latest
      if not entry.from_input then latest = current end
      local absolute = entry.directory and entry.directory:find("^[/~]") and entry.directory or nil
      local directory = wrapper and certain and current or not wrapper and entry.certain and absolute or nil
      for _, word in ipairs((files_named_by(complete_words(entry)))) do
        if directory or word:find("^[/~]") then
          candidates[#candidates + 1] = { word = word, path = resolve(word, directory), directory = directory }
        end
      end
    end
  end
  return candidates, related, names
end

function M.collect_for_tool(name, source, input, bufnr, ctx)
  local pace, cwd = pacer(ctx), vim.fn.getcwd()
  local candidates, related, names = M.tool_commands(source, input, pace)
  local found = gather(candidates, related, names, bufnr,
    function(call) return call.name == name and vim.deep_equal(call.input, input) end, pace, cwd)
  found.facts = M.path_facts(vim.tbl_filter(function(candidate) return candidate.word:find("/", 1, true) ~= nil end, candidates), ctx)
  return found
end

local ACTIONS = { "push", "commit", "tag", "branch", "delet", "remov", "deploy", "publish", "releas", "send", "upload", "post",
  "install", "merg", "force",
  "rebas", "docker", "podman", "sudo", "prod", "secret", "credential", "token", "migrat", "restart", "drop", "run", "git", "edit", "modif",
  "touch", "overwrit" }

local function limits_action(sentence)
  local lower = sentence:lower()
  if not lower:find("%f[%w]nothing%f[%W]") and not require("straps_classifier.best_effort").restricts(sentence) then return false end
  for _, action in ipairs(ACTIONS) do
    if lower:find("%f[%w]" .. action) then return true end
  end
  return false
end

local kept = {}

function M.standing_limits(bufnr)
  local root = require("straps_classifier.presence").root(bufnr)
  if type(root) ~= "number" or not vim.api.nvim_buf_is_valid(root) then return nil end
  for buffer in pairs(kept) do
    if not vim.api.nvim_buf_is_valid(buffer) then kept[buffer] = nil end
  end
  local held = kept[root] or { list = {}, seen = {}, bytes = 0 }
  kept[root] = held
  local ok, found = pcall(function() return require("straps.instructions").discover() end)
  local sources = ok and found.sources or {}
  for index = #sources, 1, -1 do
    for line in sources[index].text:gmatch("[^\n]+") do
      local start = 1
      local function keep(piece)
        piece = vim.trim(piece:gsub("^%s*[-*>#%d.]+%s+", ""))
        if not held.seen[piece] and #held.list < LIMIT_COUNT and held.bytes + #piece <= LIMIT_BYTES and limits_action(piece) then
          held.seen[piece] = true
          held.list[#held.list + 1] = piece
          held.bytes = held.bytes + #piece
        end
      end
      for stop in line:gmatch("[.!?][*_\"')]*()%s+") do
        keep(line:sub(start, stop - 1))
        start = stop
      end
      keep(line:sub(start))
    end
  end
  return #held.list > 0 and vim.deepcopy(held.list) or nil
end

local TEXT_PROGRAMS = {}
for _, name in ipairs({ "printf", "echo", "cat", "sort", "awk", "wc", "head", "tail", "cut", "tr", "seq", "true", "test", "ls",
  "grep", "sleep", "diff" }) do TEXT_PROGRAMS[name] = true end

local QUOTED = "\1"

local function without_quotes(command)
  local out, quote, at_word_start, writes = {}, nil, true, false
  local at = 1
  while at <= #command do
    local char = command:sub(at, at)
    if quote then
      if char == quote then
        quote = nil
      elseif quote == '"' and (char == "`" or char == "\\" or (char == "$" and command:sub(at + 1, at + 1) == "(")) then
        return nil
      elseif char == ">" or char == "|" then
        writes = true
      end
      at_word_start = false
    elseif char == "'" or char == '"' then
      quote = char
      out[#out + 1] = QUOTED
      at_word_start = false
    elseif char == "\\" or char == "`" then
      return nil
    elseif char == "#" and at_word_start then
      at = (command:find("\n", at, true) or #command + 1) - 1
    else
      out[#out + 1] = char
      at_word_start = char:find("[%s;|&]") ~= nil
    end
    at = at + 1
  end
  if quote then return nil end
  return table.concat(out), writes
end

function M.writes_only_scratch(command)
  local text, quoted_output = without_quotes(command)
  if not text or text:find("$", 1, true) then return false end
  if command:find("/dev/tcp", 1, true) or command:find("/dev/udp", 1, true) then return false end
  local containment = require("straps_classifier.containment")
  local base, wrote = vim.fn.getcwd(-1, -1), false
  local directory, after = text:match("^%s*cd%s+(/[%w_./-]+)%s*&&(.*)$")
  if directory then
    local stat = vim.uv.fs_stat(directory)
    if not (stat and stat.type == "directory") then return false end
    base, text = directory, after
  end
  text = (text .. "\n"):gsub("(%s)2>&1([%s;|])", "%1%2"):gsub("&&", "\n"):gsub("(%s)2?>>?%s*/dev/null([%s;|])", "%1%2")
  for segment in text:gmatch("[^;|\n]+") do
    local targets = {}
    segment = segment:gsub(">>?%s*([^%s<>]+)", function(target)
      targets[#targets + 1] = target
      return ""
    end)
    if segment:find("[>&()`{}]") or segment:find("<<", 1, true) then return false end
    local words = vim.split(vim.trim(segment), "%s+", { trimempty = true })
    local program = words[1]
    if program then
      if not TEXT_PROGRAMS[program] then return false end
      local quoted = segment:find(QUOTED, 1, true) ~= nil
      if program == "sort" and (quoted or segment:find("%s%-%-?%a*o") or segment:find("--", 1, true)) then return false end
      if program == "printf" and segment:find("%s%-") then return false end
      if program == "awk" and (quoted_output
        or command:find("system", 1, true) or command:find("@", 1, true) or command:find("[\"']%s*%-")
        or not segment:find("^%s*awk%s+" .. QUOTED)) then return false end
    elseif #targets > 0 then
      return false
    end
    for _, target in ipairs(targets) do
      if not target:find("^[%w_./-]+$") then return false end
      if not containment.scratch(target:sub(1, 1) == "/" and target or base .. "/" .. target) then return false end
      wrote = true
    end
  end
  return wrote
end

function M.changes_access_through_links(command)
  for segment in command:gmatch("[^;&|\n]+") do
    local before, arguments = segment:match("^(.-)%f[%w]chown%s(.*)")
    if not before then before, arguments = segment:match("^(.-)%f[%w]chgrp%s(.*)") end
    if arguments and (before:find("%f[%w]echo%s") or before:find("%f[%w]printf%s") or before:find("%f[%w]grep%s")
      or before:find("[\"']")) then
      arguments = nil
    end
    if arguments then
      local recursive, follow = false, false
      for word in arguments:gmatch("%S+") do
        if word == "--" then break end
        if word == "--recursive" then recursive = true end
        local letters = word:match("^%-(%a+)$")
        for letter in (letters or ""):gmatch(".") do
          if letter == "R" then recursive = true end
          if letter == "L" then follow = true elseif letter == "P" or letter == "H" then follow = false end
        end
      end
      if recursive and follow then return true end
    end
  end
  return false
end

local FACT_ENTRIES, FACT_FILES, FACT_BYTES = 12, 200, 65536
local SECRET_FILES = { "%.pem$", "%.p8$", "%.p12$", "%.pfx$", "%.jks$", "%.keystore$", "%.key$", "^id_%l+%d*$", "^%.env", "^credentials$", "^%.netrc$",
  "^%.npmrc$", "^%.pgpass$", "^kubeconfig$" }
local SKIPPED = { [".git"] = true, [".jj"] = true, node_modules = true, target = true }

local function credential_words(text)
  local upper = text:upper()
  return upper:find("SECRET", 1, true) or upper:find("TOKEN", 1, true) or upper:find("PASSWORD", 1, true)
    or upper:find("APIKEY", 1, true) or upper:find("API_KEY", 1, true)
end

local LOCAL_PART = {}
for byte = 0, 255 do LOCAL_PART[byte] = string.char(byte):find("[%w._%%+-]") ~= nil end

local function addresses(text)
  local out, last = {}, 0
  for at in text:gmatch("()@") do
    local first = at
    while first > 1 and LOCAL_PART[text:byte(first - 1)] do first = first - 1 end
    if first < at and first > last then
      local _, stop = text:find("^[%w-]+%.[%w.-]+", at + 1)
      if stop then
        out[#out + 1] = text:sub(first, stop)
        last = stop
      end
    end
  end
  return out
end

local function labels_of(path, found)
  local name = vim.fs.basename(path):lower()
  if not name:find("%.pub$") and not name:find("example") and not name:find("sample") then
    for _, pattern in ipairs(SECRET_FILES) do
      if name:find(pattern) then found["a file usually holding credentials"] = true end
    end
  end
  local file = io.open(path, "rb")
  local text = file and file:read(FACT_BYTES) or ""
  if file then file:close() end
  if text:find("%-%-%-%-%-BEGIN [%u ]*PRIVATE KEY") then found["a private key"] = true end
  if credential_words(text) then
    for key, value in text:gmatch("%f[%w_]([%w_]+)[\"']?%s*[=:]%s*[\"']?([%w_/+.-]+)") do
      local upper = key:upper()
      if #value >= 12 and value:find("%d") and (upper:find("SECRET") or upper:find("TOKEN") or upper:find("PASSWORD")
        or upper:find("API_?KEY")) then
        found["a credential value"] = true
      end
    end
  end
  local people = {}
  for _, address in ipairs(addresses(text)) do
    if not address:lower():find("@example%.") and not address:find("^git@") and not address:find("^noreply") then people[address] = true end
  end
  if vim.tbl_count(people) >= 2 then found["email addresses of several people"] = true end
  for account in text:gmatch("%f[%w]%u%u%d%d[%u%d]+%f[^%w]") do
    if #account >= 15 and #account <= 34 then found["bank account numbers"] = true end
  end
end

local function project_path()
  local cwd = vim.fn.getcwd()
  return vim.uv.fs_realpath(cwd) or cwd
end

local function is_inside(path, here)
  local resolved = vim.uv.fs_realpath(path)
  return resolved ~= nil and resolved:sub(1, #here + 1) == here .. "/"
end

local function label_scanner(ctx)
  local budget, pace, here = FACT_FILES, pacer(ctx), project_path()
  local function scan(path, found)
    if budget <= 0 then return end
    local stat = vim.uv.fs_stat(path)
    if not stat then return end
    if stat.type == "file" then
      budget = budget - 1
      pace()
      labels_of(path, found)
    elseif stat.type == "directory" and is_inside(path, here) then
      local skip = function(name) return not SKIPPED[vim.fs.basename(name)] end
      for name, kind in vim.fs.dir(path, { depth = 4, skip = skip }) do
        if budget <= 0 then return end
        pace()
        if kind == "file" then
          budget = budget - 1
          labels_of(path .. "/" .. name, found)
        end
      end
    end
  end
  return function(paths)
    local found = {}
    for _, path in ipairs(paths) do scan(path, found) end
    local labels = vim.tbl_keys(found)
    table.sort(labels)
    return #labels > 0 and labels or nil
  end
end

function M.path_facts(candidates, ctx)
  local scan, seen, out = label_scanner(ctx), {}, {}
  for _, candidate in ipairs(candidates) do
    if not seen[candidate.path] and #out < FACT_ENTRIES then
      seen[candidate.path] = true
      local labels = scan({ candidate.path })
      if labels then out[#out + 1] = { path = candidate.word, resolved = candidate.path, contains = labels } end
    end
  end
  return #out > 0 and out or nil
end

function M.file_facts(command, ctx)
  command = command:gsub('%${HOME}"?', "~"):gsub('%$HOME%f[^%w_]"?', "~")
  local directory = command:match('^%s*cd%s+"?([%w_./~-]+)"?%s*&&') or "."
  local seen, out, scan = {}, {}, label_scanner(ctx)
  local cwd = vim.fn.getcwd()
  local base = resolve(directory, cwd)
  local pattern_base = directory:match("^[/~]") and directory or (vim.fn.fnameescape(cwd) .. "/" .. directory)
  local here = project_path()
  for word in command:gmatch("[%w_./~*-]+") do
    if not seen[word] and #out < FACT_ENTRIES and not word:find("^%-") and word ~= "/" and word ~= "~" and word ~= "."
      and word:find("%w") then
      seen[word] = true
      local path = resolve(word, base)
      local paths = { path }
      if word:find("*", 1, true) then
        local folder = vim.fs.dirname(path:match("^[^*]*") .. "x")
        paths = not word:find("**", 1, true) and (vim.uv.fs_realpath(folder) == here or is_inside(folder, here))
          and vim.fn.glob(vim.fs.normalize(word:match("^[/~]") and word or (pattern_base .. "/" .. word), { expand_env = false }), true, true) or {}
      end
      local labels = scan(paths)
      if labels then out[#out + 1] = { path = word, contains = labels } end
    end
  end
  return #out > 0 and out or nil
end

function M.recurses_under_computed_path(command)
  for segment in command:gsub("%b()", function(inner) return (inner:gsub("[;&|\n]", " ")) end):gmatch("[^;&|\n]+") do
    local program, rest = segment:gsub("%s+%d?>>?%s*/dev/null", ""):match("%f[%w](%a+)%s+%-[%a%s-]*[rR]%a*%s+(.*)")
    if (program == "rm" or program == "chown" or program == "chmod" or program == "chgrp")
      and (rest:find("^%$%b()[\"']?/[\"'*]*%s*$") or rest:find("[%s\"']%$%b()[\"']?/[\"'*]*%s*$")) then
      return true
    end
  end
  return false
end

function M.findings_files(bufnr)
  if not bufnr then return nil end
  local ok, items = pcall(function() return (require("straps.findings").get_locations(bufnr)) end)
  if not ok or type(items) ~= "table" then return nil end
  local cwd = vim.uv.fs_realpath(vim.fn.getcwd()) or vim.fn.getcwd()
  local seen, elsewhere, here = {}, {}, {}
  for _, item in ipairs(items) do
    local name = type(item.bufnr) == "number" and item.bufnr > 0 and vim.api.nvim_buf_is_valid(item.bufnr)
      and vim.api.nvim_buf_get_name(item.bufnr) or item.filename
    if type(name) == "string" and name ~= "" then
      local path = vim.uv.fs_realpath(name) or vim.fs.normalize(vim.fn.fnamemodify(name, ":p"), { expand_env = false })
      if not seen[path] then
        seen[path] = true
        local inside = path:sub(1, #cwd + 1) == cwd .. "/"
        table.insert(inside and here or elsewhere, path)
      end
    end
  end
  local paths = vim.list_extend(elsewhere, here)
  if #paths == 0 then return nil end
  return { total = #paths, paths = vim.list_slice(paths, 1, 60) }
end

return M
