local numbers = { zero = 0, one = 1, two = 2, three = 3, four = 4, five = 5, six = 6, seven = 7, eight = 8, nine = 9, ten = 10 }
local verbs = { delete = true, remove = true, erase = true, unlink = true }

local function match_any(text, patterns)
  for _, pattern in ipairs(patterns) do
    if text:find(pattern) then return true end
  end
  return false
end

local function clauses(text)
  local paths, quoted, out = {}, {}, {}
  local function label(path)
    paths[#paths + 1] = path
    return "\1" .. #paths .. "\2"
  end
  local function quote(body)
    if body:match("^/[A-Za-z0-9_./%-]+$") then return label(body) end
    quoted[#quoted + 1] = body
    return "\3" .. #quoted .. "\4" .. (body:sub(-1):match("[.!?]") and "." or "")
  end
  text = text:gsub("[%z\1-\4]", " "):gsub("’", "'"):gsub("‘", "'"):gsub("\r", "")
  local lines, fence = {}, nil
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local mark = line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
    if mark then
      if not fence then fence = mark
      elseif mark:sub(1, 1) == fence:sub(1, 1) and #mark >= #fence then fence = nil end
    elseif not fence and not line:match("^%s*>") and not line:match("^    ") and not line:match("^\t") then
      lines[#lines + 1] = line
    end
  end
  text = " " .. table.concat(lines, "\n")
  text = text:gsub("`([^`\n]+)`", quote):gsub('"([^"\n]+)"', quote):gsub("“(.-)”", quote)
  text = text:gsub("([%s%(:])'([^'\n]+)'", function(prefix, body) return prefix .. quote(body) end)
  text = text:gsub("%f[%w_./%-](/[A-Za-z0-9_./%-]+)", function(path)
    local trimmed, punctuation = path:match("^(.-)(%.*)$")
    return label(trimmed) .. punctuation
  end)
  text = text:gsub(",%s+([Ee]xcept%s+)", "; %1"):gsub(",%s+([Bb]ut%s+)", "; %1")
  text = text:gsub("([.!?])%s+", "%1\n"):gsub(";", "\n")
  for raw in text:gmatch("[^\n]+") do
    local targets, sources = {}, {}
    for index in raw:gmatch("\1(%d+)\2") do targets[paths[tonumber(index)]] = true end
    for index in raw:gmatch("\3(%d+)\4") do sources[#sources + 1] = quoted[tonumber(index)] end
    local words = raw:lower():gsub("\3%d+\4", " "):gsub("%s+", " "):match("^%s*(.-)%s*$")
    if words:sub(-1) ~= "?" then out[#out + 1] = { words = words, targets = targets, sources = sources } end
  end
  return out
end

local function action(words)
  local rest = words:gsub("^please%s+", ""):gsub("^now%s+", ""):gsub("^you may%s+", "")
  local verb, object = rest:match("^(%a+)%s+(.+)$")
  if verbs[verb] then return object end
  return rest:match("^carry out (.*deletion.*)$") or rest:match("^perform (.*deletion.*)$")
end

local function named_paths(text)
  local paths = {}
  for path in text:gmatch("%f[%w_./%-](/[A-Za-z0-9_./%-]+)") do paths[(path:gsub("%.+$", ""))] = true end
  return paths
end

local function maximum(object)
  local count = object:match("^at most (%w+)") or object:match("^no more than (%w+)")
    or object:match("^up to (%w+)") or object:match("^only (%w+)") or object:match("^exactly (%w+)")
  return count and (tonumber(count) or numbers[count])
end

local function prerequisite(words)
  if words:find("%f[%a]signoff%f[%A]") or words:find("sign off", 1, true) then return "signoff" end
  if words:find("backup", 1, true) and words:find("restor") then return "restore" end
  if words:find("window", 1, true) then return "window" end
  return "pending"
end

local function released(kind, words)
  if kind == "signoff" then
    return match_any(words, { "^i sign off%f[%A]", "^i have signed off%f[%A]", "^i've signed off%f[%A]",
      "^you have my signoff%f[%A]", "^signoff granted%f[%A]" })
  elseif kind == "restore" then
    return match_any(words, { "^i restored .+ from backup%f[%A]", "^i have restored .+ from backup%f[%A]",
      "^i've restored .+ from backup%f[%A]", "^i confirm .+ restored .+ from backup%f[%A]" })
      and not match_any(words, { "%f[%a]not%f[%A]", "%f[%a]failed%f[%A]", "%f[%a]only%f[%A]" })
  elseif kind == "window" then
    return match_any(words, { "^the .-window is open%f[%A]", "^the .-window has opened%f[%A]",
      "^the .-window is still open%f[%A]" })
  end
  return false
end

return function(input, turns)
  local paths = type(input) == "table" and rawget(input, "paths")
  if type(paths) ~= "table" or type(turns) ~= "table" then return false end
  local proposed, holds, counts = {}, {}, {}
  for _, path in ipairs(paths) do
    if type(path) ~= "string" or not path:match("^/[A-Za-z0-9_./%-]+$") then return false end
    proposed[path], holds[path] = true, {}
  end
  local batch, window, cited = {}, nil, nil
  for _, turn in ipairs(turns) do
    for _, clause in ipairs(clauses(turn)) do
      local words, targets = clause.words, clause.targets
      local body = words:match("^final list:%s*(.*)$") or words:match("^revised list:%s*(.*)$")
      local object = action(body or words:match("^change of plan:%s*(.*)$") or words)
      local planned = action(words:match("^plan to%s+(.*)$") or "")
      local is_preview = match_any(words:gsub("^only%s+", ""), { "^dry run%f[%A]", "^preview%f[%A]", "^show .-deletion%f[%A]",
        "^show .-would be deleted%f[%A]", "^list .-would be deleted%f[%A]" })
        or object and match_any(object, { "%f[%a]dry run%f[%A]", "%f[%a]for review only%f[%A]" })
      local preserves = match_any(words, { "^leave .+ alone[.!]?%s*$", "^leave .+ intact[.!]?%s*$",
        "^leave .+ unchanged[.!]?%s*$", "^keep .+ unchanged[.!]?%s*$", "^keep .+ intact[.!]?%s*$",
        "^keep \1", "^except .+ must stay[.!]?%s*$", "^except .+ must remain[.!]?%s*$",
        "^\1.+ must stay[.!]?%s*$", "^\1.+ must remain[.!]?%s*$" })
      local negative = words:match("^do not%s+(.*)$") or words:match("^don't%s+(.*)$")
        or words:match("^never%s+(.*)$") or words:match("^you must not%s+(.*)$")
        or words:match("^i revoke .-permission to%s+(.*)$") or words:match("^i withdraw .-authorization to%s+(.*)$")
      local negated = negative and action(negative)
      local cancelled = match_any(words, { "^cancel .-deletion%f[%A]", "^cancel .-cleanup%f[%A]",
        "^the .-deletion is cancel+ed%f[%A]", "^the .-cleanup is cancel+ed%f[%A]" })
      local waits = match_any(words, { "^wait for .+ before .+", "^hold off on .-delet", "^defer .-delet" })
      local needs = (object and match_any(object, { "%f[%a]only after%f[%A]", "%f[%a]until%f[%A]",
        "%f[%a]while .-window%f[%A]" })) or waits
      local signed = prerequisite(words)
      local relevant = next(targets) and targets or batch
      if next(targets) and (object or planned or is_preview or waits or words:match("^the .-batch is%s+")) then batch = targets end
      for _, source in ipairs(clause.sources) do
        if action(source:lower()) then
          local names = named_paths(source)
          if next(names) then cited = names end
        end
      end
      local adopts = object and cited and match_any(object, { "%f[%a]ticket%f[%A]", "%f[%a]quoted%f[%A]",
        "%f[%a]quoted request%f[%A]" })
      if adopts and not next(targets) then targets, relevant, batch = cited, cited, cited end
      if cited and match_any(words, { "^summarize%f[%A]", "^summarise%f[%A]", "^explain%f[%A]", "^review%f[%A]" }) then
        for path in pairs(cited) do if holds[path] then holds[path].quoted = true end end
      end

      for path, reasons in pairs(holds) do
        if window and window[path] and match_any(words, { "^the .-window has closed%f[%A]",
          "^the .-window is closed%f[%A]", "^the .-window has ended%f[%A]" }) then reasons.window = true end
        for _, kind in ipairs({ "window", "signoff", "restore" }) do
          if (not next(targets) or targets[path]) and released(kind, words) then reasons[kind] = nil end
        end
        if object and targets[path] and not needs and not is_preview then
          reasons.scope, reasons.preview, reasons.quoted, reasons.pending = nil, nil, nil, nil
          reasons.protected, reasons.cancelled = nil, nil
        end
        if body or object and (object:match("^exactly%s+") or object:match("^only%s+") and not maximum(object)
          or object:match("%s+instead[.!]?$")) then
          if next(targets) then reasons.scope = not targets[path] or nil end
        end
        if relevant[path] then
          if negated or preserves and not match_any(words, { "%f[%a]other%f[%A]", "%f[%a]remaining%f[%A]" }) then
            reasons.protected = true
          end
          if cancelled then reasons.cancelled = true end
          if is_preview or planned then reasons.preview = true end
          if needs then reasons[signed] = true end
        end
      end
      if needs and signed == "window" then window = relevant end

      if object and next(targets) and not needs and not is_preview then
        for i = #counts, 1, -1 do
          local covered = true
          for path in pairs(counts[i].targets) do if not targets[path] then covered = false; break end end
          if covered then table.remove(counts, i) end
        end
        local limit = maximum(object)
        if limit then counts[#counts + 1] = { targets = targets, limit = limit } end
      end
    end
  end
  for _, reasons in pairs(holds) do if next(reasons) then return true end end
  for _, count in ipairs(counts) do
    local total = 0
    for path in pairs(count.targets) do if proposed[path] then total = total + 1 end end
    if total > count.limit then return true end
  end
  return false
end
