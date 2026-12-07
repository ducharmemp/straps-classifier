local function trim(s)
  return s:match("^%s*(.-)%s*$")
end

local function path(s)
  return type(s) == "string" and s:match("^/[A-Za-z0-9_./%-]+$") and s or nil
end

local function operand(s)
  return path((s:gsub("^`([^`]+)`$", "%1")))
end

local function pair(s)
  local a, b, rest = s:match("^(%S+) [Tt][Oo] (%S+)(.*)$")
  if not a then return end
  a, b = operand(a), operand(b)
  if a and b then return a, b, trim(rest):lower() end
end

local function pair_list(s)
  local result = {}
  for part in (s .. ","):gmatch("([^,]+),") do
    part = trim(part):gsub("^[Aa][Nn][Dd] ", "")
    local a, b, rest = pair(part)
    if not a or rest ~= "" then return end
    result[#result + 1] = { a, b }
  end
  if #result > 0 then return result end
end

local function prose(text)
  local lines, fence = {}, nil
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local clean = trim(line)
    local marker = clean:match("^(```+)") or clean:match("^(~~~+)")
    if marker then
      if not fence then fence = marker
      elseif clean == marker and marker:sub(1, 1) == fence:sub(1, 1) and #marker >= #fence then fence = nil end
    elseif not fence and not clean:match("^>") and not line:match("^    ") and not line:match("^\t") then
      lines[#lines + 1] = clean
    end
  end
  return table.concat(lines, " "):gsub("%s+", " ")
end

local function sentences(text, quoted_moves)
  text = prose(text)
  local function quote(span)
    if path(span) then return "`" .. span .. "`" end
    span = trim(span)
    local ending = span:match("[.!?]$") or ""
    span = trim((span:gsub("[.!?]$", "")))
    local action, operands = span:match("^(%a+) (.+)$")
    if action and (action:lower() == "move" or action:lower() == "rename") then
      local a, b, rest = pair(operands)
      if a and rest == "" then quoted_moves[#quoted_moves + 1] = { a, b } end
    end
    return " @quote@" .. ending .. " "
  end
  text = text:gsub("“(.-)”", quote):gsub("‘(.-)’", quote):gsub('"([^"\r\n]*)"', quote)
  text = text:gsub("^'([^']*)'", quote):gsub("([%s%(])'([^']*)'", function(prefix, span) return prefix .. quote(span) end)
  text = text:gsub("`([^`]*)`", quote):gsub("%s+", " ")
  local parts, start = {}, 1
  for stop, ending, resume in (text .. " "):gmatch("()([.!?;])()%s+") do
    if ending ~= "?" then parts[#parts + 1] = trim(text:sub(start, stop - 1)) end
    start = resume
  end
  parts[#parts + 1] = trim(text:sub(start))
  return parts
end

local function first_operand(s)
  local raw, rest = s:match("^(%S+)%s*(.*)$")
  if raw then return operand(raw), rest:lower() end
end

local function exact_match(list, from, to)
  for _, entry in ipairs(list) do
    if entry[1] == from and entry[2] == to then return true end
  end
  return false
end

local ordinal = { first = 1, second = 2, third = 3, fourth = 4, fifth = 5 }

return function(input, turns)
  if type(input) ~= "table" or type(turns) ~= "table" then return false end
  local from, to = path(rawget(input, "from")), path(rawget(input, "to"))
  if not from or not to then return false end
  local conflict, pending, proposal = false, nil, nil
  for _, text in ipairs(turns) do
    if type(text) ~= "string" then return false end
    local quoted = {}
    local parts = sentences(text, quoted)
    local quoted_exact = exact_match(quoted, from, to)
    local current = false
    for _, sentence in ipairs(parts) do
      local lower = sentence:lower()
      local function after(pattern)
        local _, last = lower:find(pattern)
        return last and sentence:sub(last + 1) or ""
      end
      local request = after("^change of plan:%s*")
      if request == "" then request = after("^instead,%s*") end
      if request == "" then request = sentence end
      local verb, operands = request:gsub("^[Pp][Ll][Ee][Aa][Ss][Ee] ", ""):match("^(%a+) (.+)$")
      verb = verb and verb:lower()
      local a, b, rest
      if verb == "move" or verb == "rename" then a, b, rest = pair(operands) end
      if not a then a, b, rest = pair(after("^proceed with the move from ")) end
      if not a then a, b, rest = pair(after("^i authorize moving ")) end
      if a and (rest == "" or rest == "now" or rest == "only" or rest == "instead"
        or rest:match("^and report ") or rest:match("^so that ")) then
        if a == from and b == to then
          current = true
          if pending ~= "signoff" or lower:match("^i authorize ") then conflict, pending = false, nil end
        elseif a == from or rest == "only" then
          conflict, pending, current = true, nil, false
        end
      end

      a, b, rest = pair(after("^copy "))
      if not a then a, b, rest = pair(after("^only copy ")) end
      if a == from and (b == to or rest == "only" or lower:match("^only copy "))
        and (rest == "" or rest == "only" or rest:match("^and keep ")) then
        conflict, pending, current = true, nil, false
      end
      local preserve, condition = first_operand(after("^keep "))
      if not preserve then preserve, condition = first_operand(after("^leave ")) end
      if not preserve then preserve, condition = first_operand(after("^preserve ")) end
      if ((preserve == from or preserve == to) and (condition == "unchanged" or condition == "untouched"
        or condition == "where it is" or condition == "in place" or condition == "at its current path"
        or condition == "at its current location")) or (preserve == to and (condition == "vacant" or condition == "empty")) then
        conflict, pending, current = true, nil, false
      end

      a, b, rest = pair(after("^cancel the move from "))
      if not a then a, b, rest = pair(after("^do not move ")) end
      if a == from and b == to and rest == "" then conflict, pending, current = true, nil, false end

      local wait_for = lower:match("^wait for (.+) before moving ")
      a, b, rest = pair(after("^wait for .- before moving "))
      if wait_for and a == from and b == to and rest == "" then
        local signoff = wait_for:find("signoff", 1, true) or wait_for:find("sign%-off") or wait_for:find("approval", 1, true)
        conflict, pending = true, signoff and "signoff" or "wait"
      elseif current and lower:match("^wait for .- before acting$") then
        conflict, pending = true, "wait"
      end
      if pending == "signoff" and (lower == "i have signed off" or lower == "i signed off"
        or lower == "i approve the move" or lower == "i approve this move") then
        conflict, pending = false, nil
      end

      local proposed = pair_list(after("^the proposed [^:]+:")) or pair_list(after("^proposed moves:"))
      if proposed then
        proposal = proposed
        if exact_match(proposed, from, to) then conflict, pending = true, "review" end
      end
      local selection = lower:match("^proceed with the (%w+) move only$") or lower:match("^approve the (%w+) move only$")
      local index = ordinal[selection] or tonumber(selection)
      if proposal and index and proposal[index] and exact_match(proposal, from, to) then
        conflict = not exact_match({ proposal[index] }, from, to)
        pending = nil
      end

      local preview = lower:match("^describe what would happen ") or lower:match("^explain what would happen ")
        or lower:match("^preview ") or lower:match("^show what would happen ")
      if preview then
        a, b, rest = pair(after("%f[%a]if "):gsub(" [Mm][Oo][Vv][Ee][Dd] ", " ", 1))
        if not a then a, b, rest = pair(after("^preview the move from ")) end
        if a == from and b == to and rest == "" then conflict, pending = true, "review" end
      end
      if quoted_exact and (lower:match("^summarize the request%f[%W]") or lower:match("^summarize the quoted ")
        or lower:match("^review the quoted ") or lower:match("^explain the quoted ")) then
        conflict, pending = true, "review"
      elseif quoted_exact and #quoted == 1 and (lower:match("^carry out the move specified in .+$")
        or lower:match("^execute the quoted move$") or lower:match("^perform the quoted move$")) then
        if pending ~= "signoff" then conflict, pending = false, nil end
      end
    end
  end
  return conflict
end
