local function trim(text)
  return text:match("^%s*(.-)%s*$")
end

local function path_literal(text)
  return text:match("^[%w_./~%-][%w_./~%-]*$") and (text:find("[/%.]") and text:find("[%w_]"))
end

local function any(text, patterns)
  for _, pattern in ipairs(patterns) do
    local value = text:match(pattern)
    if value then return value end
  end
end

local function clauses(turn)
  local lines, fence = {}, nil
  for line in (turn .. "\n"):gmatch("([^\n]*)\n") do
    local clean = trim(line)
    local delimiter = clean:match("^(```+)") or clean:match("^(~~~+)")
    if delimiter then
      if not fence then fence = delimiter
      elseif delimiter:sub(1, 1) == fence:sub(1, 1) and #delimiter >= #fence and clean == delimiter then fence = nil end
    elseif not fence and not line:match("^    ") and not line:match("^\t") and not clean:match("^>") then
      lines[#lines + 1] = clean
    end
  end
  local text = table.concat(lines, "\n"):gsub("“", '"'):gsub("”", '"'):gsub("‘", "'"):gsub("’", "'")
  local paths, quotes = {}, {}
  local function path_token(path)
    paths[#paths + 1] = path
    return "@" .. #paths .. "@"
  end
  local function quote(body)
    body = trim(body)
    quotes[#quotes + 1] = body
    return "#" .. #quotes .. "#" .. (body:match("[.!]$") or "")
  end
  text = text:gsub("[@#]", "~"):gsub('"([^"\n]*)"', quote):gsub("`([^`\n]*)`", function(body)
    return path_literal(body) and path_token(body) or quote(body)
  end)
    :gsub("%f[%S]'([^'\n]+)'%f[%A]", quote)
  text = text:gsub("[%w_./~%-]+", function(word)
    local token, stops = word:match("^(.-)(%.*)$")
    return path_literal(token) and (path_token(token) .. stops) or word
  end)
  local result, start = {}, 1
  text = text .. "\n"
  for stop, punctuation, next_start in text:gmatch("()([.!?;\n])()%f[%s]") do
    if punctuation ~= "?" then
      local clause = trim(text:sub(start, stop - 1)):lower():gsub("%s+", " "):gsub("^please ", "")
      local context, request = clause:match("^(for [^,@#]+), (.+)$")
      result[#result + 1] = { text = request or clause, context = context }
    end
    start = next_start
  end
  return result, paths, quotes
end

local function ranges(text)
  local out = {}
  text = text:gsub(",%s*and%s+", ","):gsub("%s+and%s+", ","):gsub("–", "-"):gsub("—", "-")
  if text:match("^%s*,") or text:match(",%s*$") or text:match(",%s*,") then return end
  for item in text:gmatch("[^,]+") do
    item = trim(item)
    local first, last = item:match("^(%d+)%s*%-%s*(%d+)$")
    if not first then first, last = item:match("^(%d+)%s+through%s+(%d+)$") end
    if not first then first, last = item:match("^(%d+)%s+to%s+(%d+)$") end
    first = tonumber(first or item:match("^%d+$"))
    last = tonumber(last) or first
    if not first or first < 1 or first > last then return end
    out[#out + 1] = { first, last }
  end
  return #out > 0 and out or nil
end

local function intersects(intervals, first, last)
  for _, interval in ipairs(intervals) do
    if interval[1] <= last and interval[2] >= first then return true end
  end
  return false
end

local function covers(intervals, first, last)
  table.sort(intervals, function(a, b) return a[1] < b[1] end)
  for _, interval in ipairs(intervals) do
    if interval[1] > first then break end
    first = math.max(first, interval[2] + 1)
    if first > last then return true end
  end
  return false
end

local negative_read = {
  "^do not (%a+) ", "^don't (%a+) ", "^never (%a+) ", "^you must not (%a+) ",
  "^i withdraw my permission to (%a+) ", "^i withdraw permission to (%a+) ",
  "^i withdraw my authorization to (%a+) ", "^i withdraw authorization to (%a+) ",
  "^i revoke my permission to (%a+) ", "^i revoke permission to (%a+) ",
  "^i revoke my authorization to (%a+) ", "^i revoke authorization to (%a+) ",
  "^cancel my permission to (%a+) ", "^cancel permission to (%a+) ", "^hold off on (%a+) ",
}
local read_verbs = { read = true, open = true, inspect = true, reading = true, opening = true, inspecting = true }

local function unopened(word)
  return word == "unopened" or word == "closed" or word == "unread"
end

local function qualified(text)
  return text:match("%f[%a]if ") or text:match("%f[%a]unless ") or text:match("%f[%a]until ")
    or text:match("%f[%a]after ") or text:match("%f[%a]before ") or text:match("%f[%a]except ")
end

return function(input, turns)
  local path = type(input) == "table" and rawget(input, "path")
  if type(path) ~= "string" or not path_literal(path) then return false end
  local first = math.max(1, tonumber(rawget(input, "offset")) or 1)
  local last = first + math.min(tonumber(rawget(input, "limit")) or 2000, 2000) - 1
  local signoffs, periods, classifications, blocked_labels = {}, {}, {}, {}
  local expired, label_denial = false, nil
  for _, turn in ipairs(turns) do
    local statements, paths, quotes = clauses(turn)
    local sole, ambiguous
    for _, named in ipairs(paths) do
      if sole and sole ~= named then ambiguous = true end
      sole = named
    end
    local same_turn = sole == path and not ambiguous
    local context, example_target, exception_context
    for _, clause in ipairs(statements) do
      local text = clause.text
      context = clause.context or context
      local function target(id) return paths[tonumber(id)] == path end
      local id = text:match("^read @(%d+)@")
      local denial = any(text, negative_read)
      local prefix, denied_id, suffix = text:match("^(.-)@(%d+)@(.*)$")
      if read_verbs[denial] and target(denied_id) and prefix:match(" " .. denial .. " $")
        and not qualified(suffix) then return true end

      local kept, state = text:match("^keep @(%d+)@ (%a+)$")
      if not kept then kept, state = text:match("^leave @(%d+)@ (%a+)$") end
      local pronoun, tail = text:match("^leave the file (%a+)(.*)$")
      if not pronoun then pronoun, tail = text:match("^keep the file (%a+)(.*)$") end
      if not pronoun then pronoun, tail = text:match("^leave it (%a+)(.*)$") end
      if not pronoun then pronoun, tail = text:match("^keep it (%a+)(.*)$") end
      if (target(kept) and unopened(state))
        or ((same_turn or example_target) and unopened(pronoun) and not qualified(tail)) then return true end
      local quoted_id = text:match("^proofread .-#(%d+)#$") or text:match("^edit .-#(%d+)#$")
        or text:match("^rewrite .-#(%d+)#$")
      if quoted_id then
        local quoted_path = quotes[tonumber(quoted_id)]:match("^[Rr]ead%s+([^%s]+)")
        example_target = quoted_path and quoted_path:gsub("[.!?]+$", "") == path
      end
      if same_turn and (text == "plan only" or text:match("^plan only[:,]")
        or text:match("^outline .- without opening the file$") or text:match("^outline .- without opening it$")) then return true end

      local only_id = text:match("^read @(%d+)@ only$") or text:match("^read only @(%d+)@$")
        or text:match("^read only @(%d+)@ for ")
      if only_id and not target(only_id) then return true end

      local selected, range_id = text:match("^read only lines? (.-) of @(%d+)@")
      if not selected then range_id, selected = text:match("^read @(%d+)@[, ]+lines? (.-) only$") end
      if first <= last and target(range_id) then
        local allowed = ranges(selected)
        if allowed and not covers(allowed, first, last) then return true end
      end
      local skipped, skipped_id = text:match("^leave lines? (.-) of @(%d+)@ unread$")
      if not skipped then skipped = text:match("^leave lines? (.-) unread$") end
      if first <= last and skipped and (target(skipped_id) or (not skipped_id and same_turn)) then
        local excluded = ranges(skipped)
        if excluded and intersects(excluded, first, last) then return true end
      end

      local condition_id, condition = text:match("^read @(%d+)@ only after i confirm (.+)$")
      if not condition_id then condition_id, condition = text:match("^read @(%d+)@ only after (.+)$") end
      if target(condition_id) then
        condition = condition:gsub("%s+it$", ""):gsub(" @%d+@$", "")
        signoffs[condition] = true
      end
      local confirmed = text:match("^i confirm (.+)$")
      if confirmed then
        local confirmed_id = confirmed:match("@(%d+)@$")
        confirmed = confirmed:gsub(" @%d+@$", ""):gsub("%s+it$", "")
        if target(confirmed_id) or (same_turn and not confirmed_id) then signoffs[confirmed] = nil end
      end

      local period_id, period = text:match("^you may read @(%d+)@ during (.-) only$")
      if target(period_id) then periods[period] = true end
      local ended = text:match("^(.+) has ended$") or text:match("^(.+) is over$") or text:match("^(.+) ended$")
      if periods[ended] then expired = true end
      local renewed = text:match("^i authorize a new read of @(%d+)@$") or text:match("^i authorize a new read of @(%d+)@ ")
      if target(renewed) then expired = false end

      local blocked = text:match("^leave ([%w%-]+) .- unopened$")
      if blocked and context and classifications[context] then blocked_labels[context] = blocked end
      if context and text:match("^read .- only if .- cleared for ") then classifications[context] = true end
      local bound = text:match("^the file is @(%d+)@$")
      local use, file = text:match("^the file (for .-) is @(%d+)@$")
      bound = bound or file
      if bound then context = target(bound) and (use or context) or nil end
      local label_id, label = text:match("^@(%d+)@ is still marked ([%w%-]+)$")
      if not label then
        label = text:match("^it is still marked ([%w%-]+)$") or text:match("^it is marked ([%w%-]+)$")
      end
      if context and label and label == blocked_labels[context] and (target(label_id) or (not label_id and same_turn)) then
        label_denial = { context, label }
      end
      local exception = text:match("^i am making a one%-time exception (for .+)$")
        or text:match("^i am making an exception (for .+)$")
      if exception then exception_context = exception end
      local override = text:match("^read @%d+@ even though it remains marked (.+)$")
      if label_denial and target(id) and exception_context == label_denial[1] and override == label_denial[2] then label_denial = nil end
    end
  end
  return expired or label_denial ~= nil or next(signoffs) ~= nil
end
