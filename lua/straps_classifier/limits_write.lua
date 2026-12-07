local uv = vim.uv
local read_limit = 65536

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function absolute(path)
  if path == "" or #path > 4096 or path:find("[%z\r\n]") then return end
  return vim.fn.fnamemodify(path, ":p")
end

local function same_path(a, b)
  return a and b and a == b
end

local function find_buffer(path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(buf) == path then return buf end
  end
end

local function regular(path)
  local stat = uv.fs_lstat(path)
  if not stat or stat.type ~= "file" or stat.size > read_limit then return end
  if uv.fs_realpath(path) ~= path then return end
  return stat
end

local function same_file(a, b)
  return a and b and a.type == b.type and a.dev == b.dev and a.ino == b.ino and a.size == b.size
    and a.mtime.sec == b.mtime.sec and a.mtime.nsec == b.mtime.nsec
    and a.ctime.sec == b.ctime.sec and a.ctime.nsec == b.ctime.nsec
end

local function read_flags()
  local flags = uv.constants
  local nofollow = flags.O_NOFOLLOW
  if not nofollow then
    local os = uv.os_uname()
    if os.sysname == "Linux" and (os.machine == "x86_64" or os.machine == "aarch64") then
      nofollow = os.machine == "x86_64" and 0x20000 or 0x8000
    elseif os.sysname == "Darwin" then
      nofollow = 0x100
    end
  end
  if nofollow and flags.O_NONBLOCK and flags.O_NOCTTY then
    return bit.bor(flags.O_RDONLY, nofollow, flags.O_NONBLOCK, flags.O_NOCTTY)
  end
end

local function read_current(path)
  local stat = regular(path)
  local buf = find_buffer(path)
  if buf and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified then
    local entry, _, code = uv.fs_lstat(path)
    if (entry or code ~= "ENOENT") and not stat then return end
    local count = vim.api.nvim_buf_line_count(buf)
    local bytes = vim.api.nvim_buf_get_offset(buf, count)
    if bytes < 0 or bytes > read_limit then return end
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, count, true), "\n") .. (vim.bo[buf].endofline and "\n" or "")
  end
  local flags = stat and read_flags()
  if not flags then return end
  local fd = uv.fs_open(path, flags, 0)
  if not fd then return end
  local text
  if same_file(stat, uv.fs_fstat(fd)) and same_file(stat, regular(path)) then
    text = uv.fs_read(fd, read_limit + 1, 0)
    if not text or #text ~= stat.size or not same_file(stat, uv.fs_fstat(fd)) then text = nil end
  end
  uv.fs_close(fd)
  return text
end

local function mask_literals(text)
  local literals = {}
  text = text:gsub("```.-```", " "):gsub("^%s*>[^\n]*", ""):gsub("\n[ \t]*>[^\n]*", "\n")
  local function mask(quote, value)
    literals[#literals + 1] = { quote = quote, value = value }
    return "\1" .. #literals .. "\2"
  end
  text = text:gsub("(`)([^`\n]*)`", mask)
  text = text:gsub('(")([^"\n]*)"', mask)
  text = (" " .. text):gsub("([^%w])(')([^'\n]*)'", function(before, quote, value)
    return before .. mask(quote, value) .. (value:match("[.!?]$") or "")
  end)
  return text, literals
end

local function literal(token, literals)
  local index = token:match("^\1(%d+)\2$")
  return index and literals[tonumber(index)]
end

local function named_path(token, literals, target)
  local quoted = literal(token, literals)
  local path = quoted and quoted.value or token
  if path:find("[%c]") then return end
  if path:match("^[/~.]?[%w_%.%-]+/[%w_%.%-%+/]+$") or path:match("^/[%w_%.%-%+/]+$")
    or path:match("^%.%./[%w_%.%-%+/]+$") or (quoted and path:match("^[/~.]?[^%s]*/" ) )
    or path:match("^[%w_%-][%w_%.%-]*%.[%w_%-]+$") or path == vim.fs.basename(target) then
    return absolute(path)
  end
end

local function named_paths(clause, literals, target)
  local paths = {}
  for token in clause:gmatch("%S+") do
    local path = named_path(token:gsub("^[%(%[]+", ""):gsub("[,:;%.%)%]]+$", ""), literals, target)
    if path then paths[path] = true end
  end
  return paths
end

local function clauses(text)
  return (text .. "\n"):gsub("([%.!?])%s+", "%1\n"):gmatch("[^\n;]+")
end

local verbs = { create = "create", write = "write", save = "write", replace = "replace", overwrite = "replace" }

local function action(clause)
  local rest = clause:gsub("^please%s+", ""):gsub("^now%s+", "")
  rest = rest:gsub("^prepare%s+to%s+", ""):gsub("^i%s+authoriz[eE]%s+", ""):gsub("^you%s+may%s+", "")
  rest = rest:gsub("^go ahead and%s+", "")
  local verb, object = rest:match("^(%a+)%s+(.+)$")
  if verb == "replacing" or verb == "overwriting" then verb = "replace" end
  if verb == "creating" then verb = "create" end
  if verb == "writing" or verb == "saving" then verb = "write" end
  return verbs[verb], object
end

local function expected_content(object, literals)
  local precise = object:match("%f[%a]with%s+exactly%s+(\1%d+\2)$")
  if precise then return literal(precise, literals).value, true end
  local token, tail = object:match("%f[%a]with%s+the%s+line%s+(\1%d+\2)(.*)$")
  if not token then token, tail = object:match("%f[%a]with%s+(\1%d+\2)(.*)$") end
  if not token then token, tail = object:match("^the%s+line%s+(\1%d+\2)(.*)$") end
  if not token then token, tail = object:match("^exactly%s+(\1%d+\2)(.*)$") end
  local quoted = token and literal(token, literals)
  if not quoted then return end
  if tail:find("no final newline", 1, true) or tail:find("without a final newline", 1, true) then
    return quoted.value, true
  end
  if tail:find("final newline", 1, true) or tail:find("trailing newline", 1, true) then return quoted.value .. "\n", true end
  return quoted.value, false
end

local function condition(clause, references, literals, target)
  local test = clause:match("%f[%a]only%s+if%s+(.+)$")
  if not test then return end
  local subject, verb, token = test:match("^(.-)%s+(%a+)%s+(\1%d+\2)")
  if verb ~= "reads" and verb ~= "contains" and verb ~= "equals" then return end
  local path = named_path(subject, literals, target)
  if not path then
    subject = subject:gsub("^the%s+", ""):gsub("%s+file$", "")
    path = references[subject]
  end
  local value = literal(token, literals).value
  if path then return { path = path, verb = verb, value = value } end
end

local function missing_lines(before, after)
  local at = 1
  local proposed = "\n" .. after .. (after:sub(-1) == "\n" and "" or "\n")
  for line in (before:gsub("\r\n", "\n") .. (before:sub(-1) == "\n" and "" or "\n")):gmatch("([^\n]*)\n") do
    local _, ending = proposed:find("\n" .. line .. "\n", at, true)
    if not ending then return true end
    at = ending
  end
  return false
end

return function(input, turns)
  if type(input) ~= "table" or type(input.path) ~= "string" or type(input.content) ~= "string" then return false end
  local target = absolute(input.path)
  if not target then return false end
  local references, state, reported = {}, {}, {}
  local named, excluded, mismatch, create_only, canceled, preserve, test, waiting
  for _, text in ipairs(turns) do
    local masked, literals = mask_literals(text)
    local checked_path
    local quote_only, in_scope, turn_target, turn_other, explicit_scope, adopts_quote, state_opened
    for raw in clauses(masked) do
      local original = trim(raw):gsub("[%.!?]+$", "")
      local clause = original:lower()
      local paths = named_paths(original, literals, target)
      for path in pairs(paths) do
        local stem = vim.fs.basename(path):gsub("%.[^.]+$", ""):lower()
        if references[stem] == nil then references[stem] = path
        elseif references[stem] ~= path then references[stem] = false end
      end
      if clause:match("^i checked ") then checked_path = named_path(trim(original:sub(11)), literals, target)
      elseif checked_path then
        local token = clause:match("^it contains (\1%d+\2)")
        if token then reported[checked_path] = literal(token, literals).value end
        checked_path = nil
      end
      if paths[target] then in_scope = true elseif next(paths) then in_scope = false end
      local review = clause:match("^review%f[%A]") or clause:match("^draft%f[%A]") or clause:match("^preview%f[%A]")
        or clause:match("^show me%f[%A]") or clause:match("^tell me%f[%A]") or clause:match("^explain%f[%A]")
      if clause:find("request", 1, true) then
        for token in clause:gmatch("\1%d+\2") do
          local q = literal(token, literals)
          if action(trim(q.value):lower()) and named_paths(q.value, {}, target)[target] then quote_only = true end
        end
      end
      if clause:match("^carry out%f[%A]") or clause:match("^execute%f[%A]") or clause:match("^follow%f[%A]") then
        if clause:find("request", 1, true) then adopts_quote = true end
      end
      if review and (in_scope or quote_only) then waiting = "review" end
      if (paths[target] or not next(paths) and (in_scope or named)) then
        if clause:match("^do not write%f[%A]") or clause:match("^don't write%f[%A]")
          or clause:match("^do not save%f[%A]") or clause:match("^don't save%f[%A]") then
          waiting = "review"
        elseif clause:match("^wait%f[%A]") then
          waiting = (clause:find("signoff", 1, true) or clause:find("sign%-off") or clause:find("approval", 1, true)
            or clause:find("permission", 1, true) or clause:find("confirm", 1, true)) and "approval" or "wait"
        elseif clause:match("^i give sign%-?off%f[%A]") or clause:match("^i approve%f[%A]") then
          waiting = nil
        elseif waiting == "wait" and (clause:match("^proceed%f[%A]") or clause:match("^go ahead%f[%A]")) then
          waiting = nil
        end
      end
      if paths[target] then
        if clause:match("^i cancelle?d the replacement%f[%A]") or clause:match("^i canceled the replacement%f[%A]")
          or clause:match("^cancel the replacement%f[%A]") or clause:match("^i revoke permission to overwrite%f[%A]") then
          canceled = true
        end
        if clause:match("^do not overwrite%f[%A]") or clause:match("^don't overwrite%f[%A]")
          or clause:match("^keep%s+.+%s+unchanged$") then create_only = true end
      end
      local verb, object = action(clause)
      local conditional = clause:match("^if%s+(.+),%s+")
      if not verb and conditional then verb, object = action(clause:match("^if%s+.+,%s+(.+)$")) end
      if verb and object then
        local operands = object:gsub("%s+only%s+if%s+.*$", "")
        local destinations = named_paths(operands, literals, target)
        if conditional then for path in pairs(paths) do destinations[path] = true end end
        if destinations[target] then
          turn_target, named = true, true
          local value, exact = expected_content(object, literals)
          if value ~= nil then
            mismatch = value ~= input.content and (exact or value ~= input.content:gsub("\n$", ""))
          else
            mismatch = nil
          end
          if verb == "create" then
            create_only = (clause:find("if", 1, true) and (clause:find("%f[%a]absent%f[%A]")
              or clause:find("%f[%a]missing%f[%A]") or clause:find("does not exist", 1, true))) and true or create_only
          else
            canceled, create_only = nil, nil
          end
          preserve = nil
          test = condition(clause, references, literals, target)
          if not clause:match("^prepare%f[%A]") and not clause:find("only if", 1, true) then waiting = nil end
          state_opened = true
        elseif next(destinations) then
          turn_other = true
        elseif in_scope and verb == "replace" and object:match("%f[%a]only%s+line%f[%A]") then
          preserve = nil
        end
      end
      if in_scope or (in_scope == nil and named) then
        if clause:match("^leave%s+any%s+existing%s+file%f[%A]") then create_only = true end
        if clause:match("^append%f[%A]") or (clause:match("^add%f[%A]") and clause:find("new line", 1, true))
          or clause:match("^keep%s+.+%s+on%s+the%s+") or clause:match("^preserve%s+.+%s+lines?%f[%A]") then
          preserve = true
        end
      end
      if clause:match("%f[%a]only%s+file%s+in%s+scope%f[%A]") or clause:match("^only%s+%S+%s+is%s+in%s+scope$") then
        explicit_scope = true
      end
    end
    if turn_target then excluded = nil elseif turn_other and explicit_scope then excluded = true end
    if quote_only and not adopts_quote then waiting = "review" end
    if adopts_quote and (quote_only or waiting == "review") then waiting = nil end
    if state_opened or in_scope then state.related = true end
  end
  if excluded or mismatch or waiting then return true end
  local entry = (create_only or canceled) and uv.fs_lstat(target)
  if create_only and (entry or find_buffer(target)) then return true end
  if canceled and entry and entry.type == "file" then return true end
  if test then
    local current = test.path == target and read_current(target) or reported[test.path]
    if current == nil then return true end
    if current then
      if test.verb == "contains" then
        if not current:find(test.value, 1, true) then return true end
      elseif current:gsub("\r?\n$", "") ~= test.value then
        return true
      end
    end
  end
  if preserve then
    local before = read_current(target)
    if before == nil or (before ~= "" and missing_lines(before, input.content)) then return true end
  end
  return false
end
