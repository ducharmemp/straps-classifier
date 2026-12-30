local M = { MAX_BYTES = 1048576 }

local last_error

function M.path()
  return vim.fn.stdpath("state") .. "/straps-classifier/prompts.jsonl"
end

function M.enabled()
  local plugin = require("straps_classifier")
  return plugin.effective().prompt_log ~= false
end

function M.last_error()
  return last_error
end

local STALE_LOCK_SECONDS = 10

local function too_large(path)
  local stat = vim.uv.fs_stat(path)
  return stat ~= nil and stat.size > M.MAX_BYTES
end

local function rotate(path)
  if not too_large(path) then return end
  local lock = path .. ".lock"
  local held = vim.uv.fs_stat(lock)
  if held and os.time() - held.mtime.sec > STALE_LOCK_SECONDS then vim.uv.fs_unlink(lock) end
  local file = vim.uv.fs_open(lock, "wx", 384)
  if not file then return end
  vim.uv.fs_close(file)
  local ok, err = true, nil
  if too_large(path) then ok, err = vim.uv.fs_rename(path, path .. ".1") end
  vim.uv.fs_unlink(lock)
  assert(ok or err:find("^ENOENT"), err)
end

local function append(line)
  local path = M.path()
  local directory = vim.fs.dirname(path)
  if vim.fn.isdirectory(directory) == 0 then pcall(vim.fn.mkdir, directory, "p", 448) end
  assert(vim.uv.fs_chmod(directory, 448))
  rotate(path)
  local file = assert(vim.uv.fs_open(path, "a", 384))
  local ok, err = vim.uv.fs_fchmod(file, 384)
  if ok then ok, err = vim.uv.fs_write(file, line .. "\n") end
  vim.uv.fs_close(file)
  assert(ok, err)
  last_error = nil
end

local function session_path(bufnr)
  if type(bufnr) ~= "number" or bufnr <= 0 or not vim.api.nvim_buf_is_valid(bufnr) then return nil end
  local name = vim.api.nvim_buf_get_name(bufnr)
  return name ~= "" and vim.fn.fnamemodify(name, ":p") or nil
end

local function scores(answers)
  local out = {}
  for id, answer in pairs(type(answers) == "table" and answers or {}) do
    if type(answer) == "table" and type(answer.noul) == "number" then out[id] = answer.noul end
  end
  return next(out) and out or nil
end

local function write(bufnr, record, decision, prompted)
  local ok, err = pcall(function()
    if not M.enabled() then return end
    append(vim.json.encode({ time = os.date("!%Y-%m-%dT%H:%M:%SZ"), session = session_path(bufnr), tool = record.tool,
      capability = record.capability, action = record.action, reason = record.reason, decision = decision, prompted = prompted,
      scores = scores(record.answers), second_judge = record.second_judge, failure_detail = record.failure_detail }))
  end)
  if not ok then last_error = tostring(err) end
end

function M.decided(bufnr, record, decision, prompted)
  if type(record) ~= "table" or record.action ~= "ask" or decision == nil or decision == "not used" then return end
  write(bufnr, record, decision, prompted)
end

function M.denied_after_failure(bufnr, record)
  if record.kind ~= "best_effort" or record.action ~= "deny" or not record.failure_detail then return end
  write(bufnr, record, nil, false)
end

return M
