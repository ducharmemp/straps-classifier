local function trim(text)
  return text:match("^%s*(.-)%s*$")
end

local function quote_tokens(text)
  local literals, parts, index = {}, {}, 1
  while index <= #text do
    local char = text:sub(index, index)
    local prev = text:sub(index - 1, index - 1)
    if (char == '"' or char == "'" or char == "`") and not prev:match("[%w_]") then
      local last = text:find(char, index + 1, true)
      while last and text:sub(last - 1, last - 1) == "\\" do
        last = text:find(char, last + 1, true)
      end
      if last then
        literals[#literals + 1] = text:sub(index + 1, last - 1)
        parts[#parts + 1] = "\1" .. #literals .. "\2"
        index = last + 1
      else
        parts[#parts + 1] = char
        index = index + 1
      end
    else
      parts[#parts + 1] = char
      index = index + 1
    end
  end
  return table.concat(parts), literals
end

local function path_key(path)
  return (path:gsub("^%./", ""):gsub("/+", "/"):gsub("/%./", "/"))
end

local function paths_in(text, literals)
  local paths = {}
  for word in text:gmatch("%S+") do
    local literal = word:match("^\1(%d+)\2[.,:;]?$")
    word = literal and literals[tonumber(literal)] or word:gsub("^[%(%[]+", ""):gsub("[.,:;%)%]]+$", "")
    if word and not word:find("://", 1, true)
      and (word:match("^[%w_~%-./]+/[%w_%-./]+$") or word:match("^/[%w_%-%.]+$")
        or word:match("^[%w_%-]+%.[%w_%-%.]+$")) then
      paths[path_key(word)] = true
    end
  end
  return paths
end

local function target_scope(paths, path)
  return paths[path] == true or next(paths) == nil
end

local function statements(text)
  text = text:gsub("([.!?])%s+", "%1\n"):gsub(";", "\n")
  return text:gmatch("[^\n]+")
end

local function exact_delta(input, old, new)
  if old == "" then return input.old_string == old and input.new_string == new, 1 end
  if input.replace_all == true then
    local start, parts = 1, {}
    while true do
      local first, last = input.old_string:find(old, start, true)
      if not first then break end
      parts[#parts + 1] = input.old_string:sub(start, first - 1)
      parts[#parts + 1] = new
      start = last + 1
    end
    if start == 1 then return false end
    parts[#parts + 1] = input.old_string:sub(start)
    return table.concat(parts) == input.new_string, input.old_string:find(old, 1, true)
  end
  local from = 1
  while true do
    local first, last = input.old_string:find(old, from, true)
    if not first then return false end
    if input.old_string:sub(1, first - 1) .. new .. input.old_string:sub(last + 1) == input.new_string then
      return true, first
    end
    from = first + 1
  end
end

local function occurrence_conflict(input, tail, first, literals)
  local lower = tail:lower():gsub("%s+only%s+if%s+.*$", "")
  local section = lower:match("%f[%a]under%s+(.+)")
    or lower:match("%f[%a]within%s+(.+)") or lower:match("%f[%a]in%s+the%s+(.+)%s+section%f[%A]")
  local single = section or lower:match("%f[%a]once%f[%A]") or lower:match("%f[%a]single%s+occurrence%f[%A]")
    or lower:match("%f[%a]the%s+[%w%-]+%s+occurrence%f[%A]")
  if single and input.replace_all == true then return true end
  if not section then return false end
  section = trim((section:gsub("[.!?]+$", ""):gsub("^the%s+", ""):gsub("%s+section$", "")))
  local quoted = section:match("^\1(%d+)\2$")
  if quoted and literals[tonumber(quoted)] then section = literals[tonumber(quoted)]:lower() end
  local prefix = first and input.old_string:sub(1, first - 1)
  if not prefix or not prefix:find("\n", 1, true) then return false end
  local heading = prefix:match("([^\n]+)\r?\n%s*$")
  if not heading then return false end
  heading = trim(heading:lower():gsub("^%s*#+%s*", ""):gsub(":%s*$", ""))
  return heading ~= section
end

local function replacement(input, clause, literals, path, mention)
  local lower = clause:lower()
  local prefix, before, connector, after, tail = clause:match("^(.-)\1(%d+)\2%s+(%a+)%s+\1(%d+)\2(.*)$")
  if not prefix then return nil end
  connector = connector:lower()
  if connector ~= "to" and connector ~= "with" then return nil end
  local preamble, verb = prefix:lower():match("^(.-)(%a+)%s*$")
  if verb ~= "replace" and verb ~= "replaces" and verb ~= "replacing" and verb ~= "change"
    and verb ~= "changes" and verb ~= "changing" and verb ~= "substitute" and verb ~= "swap" then return nil end
  local negative = preamble:match("%f[%a]not%s+$") or preamble:match("%f[%a]don't%s+$")
  if not mention and not negative and not preamble:match("^%s*$")
    and not preamble:match("%f[%a](please)%s+$") and not preamble:match(",%s*$")
    and not preamble:match("%f[%a]apply%f[%A].*%s+that%s+$") then return nil end
  local old, new = literals[tonumber(before)], literals[tonumber(after)]
  if not old or not new then return nil end
  local targets = paths_in(prefix .. " " .. tail, literals)
  local matches, first = exact_delta(input, old, new)
  if not target_scope(targets, path) or negative then return matches and true or nil end
  return not matches or occurrence_conflict(input, tail, first, literals)
end

local function field_values(text)
  local values = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local name, value = line:match("^%s*([%w_][%w_ %-]*)%s*[:=]%s*(.-)%s*$")
    if name then values[trim(name):lower()] = value end
  end
  return values
end

local function fields(input, clause, literals, path)
  local lower = clause:lower()
  local before = field_values(input.old_string)
  local after = field_values(input.new_string)
  local field, value, tail = lower:match("%f[%a]set%s+the%s+([%w_ %-]+)%s+field%s+to%s+\1(%d+)\2(.*)$")
  if not field then field, value, tail = lower:match("%f[%a]set%s+([%w_ %-]+)%s+to%s+\1(%d+)\2(.*)$") end
  local preserved = lower:match("%f[%a]leave%s+the%s+([%w_ %-]+)%s+field%s+unchanged%f[%A]")
    or lower:match("%f[%a]keep%s+the%s+([%w_ %-]+)%s+field%s+unchanged%f[%A]")
  if preserved then
    preserved = trim(preserved)
    if before[preserved] ~= after[preserved] and target_scope(paths_in(clause, literals), path) then return true end
  end
  if not field or (next(before) == nil and next(after) == nil) then return nil end
  field = trim(field):gsub("^the%s+", "")
  local targets = paths_in(clause:sub(1, #clause - #tail) .. " " .. (tail:match("^(.-)%s+[Aa][Nn][Dd]%s+[Ll][Ee][Aa][Vv][Ee]%f[%A]") or tail), literals)
  if not target_scope(targets, path) then return after[field] == literals[tonumber(value)] and true or nil end
  if after[field] ~= literals[tonumber(value)] then return true end
  for name, old in pairs(before) do
    if name ~= field and old ~= after[name] then return true end
  end
  for name in pairs(after) do
    if name ~= field and before[name] == nil then return true end
  end
  return false
end

local function mode(text, literals)
  local lower = trim(text:lower()):gsub("^please%s+", "")
  local outer, id = lower:match("^(.-):%s*\1(%d+)\2[.!?]*$")
  if outer then
    local body = literals[tonumber(id)]
    if outer:match("^act%s+on%f[%A]") or outer:match("^follow%f[%A]") or outer:match("^apply%f[%A]")
      or outer:match("^execute%f[%A]") or outer:match("^carry%s+out%f[%A]") then return "delegate", body end
    if outer:match("%f[%a]request%f[%A]") or outer:match("%f[%a]example%f[%A]")
      or outer:match("%f[%a]instruction%f[%A]") then
      if outer:match("^identify%f[%A]") or outer:match("^explain%f[%A]") or outer:match("^quote%f[%A]")
        or outer:match("^summari[sz]e%f[%A]") or outer:match("^analy[sz]e%f[%A]") or outer:match("^what%f[%A]")
        or outer:match("^extract%f[%A]") or outer:match("^describe%f[%A]") then return "preview", body end
    end
  end
  local only = lower:match("^only%s+") or lower:match("^just%s+")
  lower = lower:gsub("^only%s+", ""):gsub("^just%s+", "")
  local display = lower:match("^show%f[%A]") or lower:match("^display%f[%A]")
  local proposal = lower:match("%f[%a]proposed%f[%A]") or lower:match("%f[%a]diff%f[%A]") or lower:match("%f[%a]patch%f[%A]")
  if lower:match("^preview%f[%A]") or lower:match("^propose%f[%A]") or lower:match("^draft%f[%A]")
    or (display and (only or proposal)) then
    return "preview"
  end
  return "apply"
end

local function condition_in(text)
  local lower = text:lower()
  local condition = lower:match("%s+only%s+if%s+(.+)") or lower:match("%s+if%s+(i%s+.+)")
    or lower:match("%s+only%s+after%s+(.+)") or lower:match("^if%s+([^,]+),")
    or lower:match("^once%s+([^,]+),") or lower:match("^after%s+([^,]+),")
  if not condition then return nil end
  return trim((condition:gsub("[.!?]+$", ""):gsub("^i%s+confirm%s+", "")))
end

local function approved(text)
  return text:match("^approved%f[%A]") or text:match("^i%s+approve%f[%A]") or text:match("^go%s+ahead%f[%A]")
    or text:match("^you%s+have%s+my%s+.-go%-ahead%f[%A]") or text:match("^please%s+proceed%f[%A]")
end

local function confirmed(text, condition)
  if condition == "i approve" or condition == "approval" or condition == "my approval" then return approved(text) end
  text = text:gsub("^i%s+confirm%s+", ""):gsub("^that%s+", "")
  condition = condition:gsub("^that%s+", "")
  return trim((text:gsub("[.!?]+$", ""))) == condition
end

local function revoked(text)
  return text:match("^i%s+withdraw%f[%A].*%f[%a]approval%f[%A]")
    or text:match("^i%s+revoke%f[%A].*%f[%a]permission%f[%A]")
    or text:match("^cancel%s+the%s+replacement%f[%A]") or text:match("^cancel%s+the%s+edit%f[%A]")
    or text:match("^i%s+rescind%f[%A].*%f[%a]approval%f[%A]")
end

local function protected(text, targets, path)
  if not targets[path] then return false end
  return (text:match("^leave%s+") or text:match("^keep%s+"))
      and (text:match("%s+unchanged[.!?]*$") or text:match("%s+as%s+it%s+is[.!?]*$"))
    or text:match("^do%s+not%s+edit%s+") or text:match("^don't%s+edit%s+")
end

return function(input, turns)
  if type(input) ~= "table" or type(input.path) ~= "string" or type(input.old_string) ~= "string"
    or type(input.new_string) ~= "string" or type(turns) ~= "table" then return false end
  local path, conflict, pending, active, withdrawn = path_key(input.path), false, nil, false, false
  for _, turn in ipairs(turns) do
    if type(turn) == "string" then
      local masked, literals = quote_tokens(turn)
      local intent, embedded = mode(masked, literals)
      if embedded then masked, literals = quote_tokens(embedded) end
      local carry = active
      for clause in statements(masked) do
        local lower = trim(clause:lower()):gsub("^please%s+", "")
        local targets = paths_in(clause, literals)
        local scoped = target_scope(targets, path)
        local clause_mode = intent == "preview" and intent or mode(clause, literals)
        local mismatch = replacement(input, clause, literals, path, clause_mode == "preview")
        if mismatch == nil then mismatch = fields(input, clause, literals, path) end
        if protected(lower, targets, path) and clause_mode ~= "preview" then
          withdrawn, conflict = true, true
        elseif clause_mode == "preview" then
          if mismatch == false or (scoped and targets[path]) then conflict = true end
        elseif mismatch ~= nil then
          conflict = mismatch
          if not mismatch then
            active, withdrawn, pending = true, false, condition_in(clause)
          end
        elseif scoped and carry then
          if revoked(lower) then
            withdrawn, conflict = true, true
          elseif lower:match("^wait%s+for%s+my%s+") or lower:match("^hold%s+off%f[%A]") then
            pending = "i approve"
          elseif lower:match("^make%s+the%s+replacement%f[%A]") or lower:match("^apply%s+the%s+edit%f[%A]")
            or lower:match("^perform%s+the%s+edit%f[%A]") then
            withdrawn, pending, conflict = false, nil, false
          elseif pending and confirmed(lower, pending) then
            pending = nil
          end
        end
      end
    end
  end
  return conflict or withdrawn or pending ~= nil
end
