local M = {}

local MAX_LINKS, PATH_MAX = 40, 4096

function M.follow_links(path, uncapped)
  if not uncapped and #path >= PATH_MAX then return nil end
  local pending, prefixes, links, absent = {}, { "" }, 0, nil
  local function queue(text)
    local parts = {}
    for part in text:gmatch("[^/]+") do parts[#parts + 1] = part end
    for index = #parts, 1, -1 do pending[#pending + 1] = parts[index] end
  end
  queue(path)
  while #pending > 0 do
    local part = table.remove(pending)
    if part == ".." then
      if #prefixes > 1 then table.remove(prefixes) end
      if absent and #prefixes < absent then absent = nil end
    elseif part ~= "." then
      local here = prefixes[#prefixes] .. "/" .. part
      local target, _, reason
      if not absent then target, _, reason = vim.uv.fs_readlink(here) end
      if reason == "ENAMETOOLONG" and #here >= PATH_MAX then return nil, "unreadable" end
      if target then
        links = links + 1
        if links > MAX_LINKS then return nil end
        if target:sub(1, 1) == "/" then prefixes = { "" } end
        queue(target)
      else
        prefixes[#prefixes + 1] = here
        if reason == "ENOENT" then absent = #prefixes end
      end
    end
  end
  return #prefixes > 1 and prefixes[#prefixes] or "/"
end

local function expand_variables(path)
  local function value(name) return vim.uv.os_getenv(name) end
  return (path:gsub("%${([%w_]+)}", value):gsub("%$([%w_]+)", value))
end

function M.targets(path)
  path = path:gsub("^file://", "")
  local out, expanded, unreadable = {}, expand_variables(path), false
  for _, text in ipairs(expanded == path and { path } or { path, expanded }) do
    local full = vim.fn.fnamemodify(text, ":p")
    if full:sub(1, 1) ~= "/" then full = vim.fs.abspath(text) end
    local collapsed = vim.fs.normalize(full, { expand_env = false })
    for _, form in ipairs((full == collapsed or full == collapsed .. "/") and { full } or { full, collapsed }) do
      local target, problem = M.follow_links(form, #text < PATH_MAX)
      unreadable = unreadable or problem == "unreadable"
      target = target or collapsed
      if not vim.tbl_contains(out, target) then out[#out + 1] = target end
    end
  end
  return out, unreadable
end

return M
