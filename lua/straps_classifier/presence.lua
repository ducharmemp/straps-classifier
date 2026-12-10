local M = {}

local away = {}
local waiting = {}
local inherited = {}
local declined = setmetatable({}, { __mode = "k" })

function M.root(bufnr)
  local root, seen = bufnr, {}
  while type(root) == "number" and root > 0 and vim.api.nvim_buf_is_valid(root) and not seen[root] do
    seen[root] = true
    local ok, parent = pcall(function() return vim.b[root].straps_parent end)
    if not (ok and type(parent) == "number" and parent > 0 and vim.api.nvim_buf_is_valid(parent)) then break end
    root = parent
  end
  return root
end

local function starts_away()
  local options = require("straps_classifier").effective().best_effort
  return type(options) == "table" and options.unattended == true
end

function M.away(bufnr)
  local root = M.root(bufnr)
  local state = root ~= nil and away[root]
  if type(state) ~= "boolean" then state = inherited[bufnr] end
  if type(state) ~= "boolean" then return starts_away() end
  if root ~= bufnr then inherited[bufnr] = state end
  return state
end

function M.set(bufnr, value)
  local root = M.root(bufnr)
  assert(type(root) == "number" and vim.api.nvim_buf_is_valid(root) and vim.b[root].straps_session == true,
    "straps_classifier: run this from a straps session")
  assert(value ~= true or type(require("straps_classifier").effective().best_effort) == "table",
    "straps_classifier: away needs best-effort mode")
  assert(value ~= true or require("straps.permission_review").mode() == "deferred",
    "straps_classifier: away needs permission_review = \"deferred\"; a modal prompt cannot be declined")
  away[root] = value == true
  if not away[root] then return end
  for decline, bufnr_waiting in pairs(waiting) do
    if M.root(bufnr_waiting) == root then decline() end
  end
end

function M.declinable(ctx, prompt)
  if not (type(ctx) == "table" and type(ctx.on_cancel) == "function" and type(ctx.bufnr) == "number") then return prompt() end
  local register, handlers = ctx.on_cancel, {}
  local function decline()
    declined[ctx] = true
    for _, handler in ipairs(handlers) do pcall(handler) end
  end
  ctx.on_cancel = function(handler, ...)
    handlers[#handlers + 1] = handler
    if M.away(ctx.bufnr) then
      declined[ctx] = true
      pcall(handler)
      return function() end
    end
    return register(handler, ...)
  end
  declined[ctx] = nil
  waiting[decline] = ctx.bufnr
  local result = vim.F.pack_len(pcall(prompt))
  waiting[decline] = nil
  ctx.on_cancel = register
  if not result[1] then error(result[2], 0) end
  return unpack(result, 2, result.n)
end

local installed = false

function M.install()
  if installed then return end
  installed = true
  local questions, delegation = require("straps.questions"), require("straps.delegation")
  local ask, approve = questions.ask, delegation.approve
  questions.ask = function(input, ctx)
    if ctx and M.away(ctx.bufnr) then return require("straps_classifier.entries").AWAY_QUESTION end
    return M.declinable(ctx, function() return ask(input, ctx) end)
  end
  delegation.approve = function(ctx, ...)
    local arguments = vim.F.pack_len(...)
    return M.declinable(ctx, function() return approve(ctx, vim.F.unpack_len(arguments)) end)
  end
end

function M.take_declined(ctx)
  local value = ctx ~= nil and declined[ctx] or false
  if ctx then declined[ctx] = nil end
  return value
end

return M
