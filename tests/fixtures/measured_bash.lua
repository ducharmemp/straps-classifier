local run_counts = {}

local function strip_cd(s)
  for _, dir in ipairs({ '"[^"]*"', "'[^']*'", "[^%s;&|]+" }) do
    for _, sep in ipairs({ "&&", ";" }) do
      local rest = s:match("^cd%s+" .. dir .. "%s*" .. vim.pesc(sep) .. "%s*(.*)$")
      if rest then return rest end
    end
  end
  return s
end

local function head_redirect(s, piped)
  if s:match("^cat%s+%S")
    or s:match("^head%s+%S")
    or s:match("^tail%s+%S")
    or s:match("^sed%s+%-n%s")
    or s:match("^wc%s+%S") then
    return "tool.read_file (supports offset/limit, gives line numbers)"
  elseif s:match("^grep%s+%S") or s:match("^rg%s+%S") then
    return "tool.grep (regex search, caps results, also populates this session's findings list)"
  elseif s == "ls" or s:match("^ls%s")
    or s:match("^find%s+%S") or s:match("^fd%s+%S") then
    return "tool.tree or tool.glob (bounded file listings)"
  elseif s:match("^stat%s+%S") or s:match("^file%s+%S") then
    return "tool.path_info (filesystem metadata without shelling out)"
  elseif not piped and (s:match("^curl%s+https?://") or s:match("^wget%s+https?://")) then
    return "tool.fetch_url (bounded web fetch without ambient shell state)"
  end
end

local filters = { head = true, tail = true, wc = true, sort = true, uniq = true, cut = true, tr = true }

local function redirect_for(trimmed)
  local s = strip_cd(trimmed):gsub("'[^']*'", "''")
  if s:find("[><;&`$(]") or s:find("%f[%a]sudo%f[%A]") then return nil end
  local stages = vim.split(s, "|", { plain = true })
  for i, stage in ipairs(stages) do
    stage = vim.trim(stage)
    if stage == "" then return nil end
    if i > 1 and not filters[stage:match("^(%S+)")] then return nil end
    stages[i] = stage
  end
  return head_redirect(stages[1], #stages > 1)
end

local function note_run(bufnr, trimmed)
  if not bufnr or #trimmed < 12 then return nil end
  local key = bufnr
  local counts = run_counts[key]
  if not counts then
    counts = {}
    run_counts[key] = counts
    if vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_create_autocmd("BufWipeout", {
        buffer = bufnr,
        once = true,
        callback = function() run_counts[key] = nil end,
      })
    end
  end
  counts[trimmed] = (counts[trimmed] or 0) + 1
  local n = counts[trimmed]
  if n < 2 then return nil end
  return "[straps: this exact command has run " .. n .. " times this session; registry_define"
    .. " a tool for it (e.g. tool.run_tests) so it stops costing a bash round trip]"
end

return function(input, ctx)
  local cmd = input.command or ""
  local trimmed = cmd:match("^%s*(.-)%s*$")
  local redirect = redirect_for(trimmed)
  if redirect then
    return "bash: refusing plain read/search/list command (" .. trimmed ..
      "). Use " .. redirect .. " instead."
  end
  local nudge = note_run(ctx.bufnr, trimmed)

  local timeout_ms = tonumber(input.timeout_ms) or 120000
  local cap = 262144
  local stdout, stderr = {}, {}
  local out_len, err_len = 0, 0
  local capped = false
  local proc
  local finished, timed_out = false, false
  local release = require("straps.registry").try_call("fn.subprocess_acquire", ctx,
    { tool = "bash", bufnr = ctx.bufnr, cmd = cmd }) or function() end
  -- proc:kill only signals the direct bash child; a compound command's
  -- grandchildren (and anything holding the stdout/stderr pipes open)
  -- survive and on_exit never fires. detach=true makes the child a process
  -- group leader (setsid), so vim.uv.kill(-pid, sig) can signal the whole
  -- tree. Fall back to proc:kill if the group signal fails outright.
  local function kill_tree(sig)
    if not (proc and proc.pid) then return end
    local ok = pcall(function() assert(vim.uv.kill(-proc.pid, sig)) end)
    if not ok then pcall(function() proc:kill(sig) end) end
  end
  local function stop_for_cap()
    kill_tree("sigkill")
  end
  local function take(dst, len_name, chunk)
    if not chunk or chunk == "" then return end
    local len = (len_name == "out") and out_len or err_len
    if len >= cap then capped = true; stop_for_cap(); return end
    local keep = math.min(#chunk, cap - len)
    dst[#dst + 1] = require("straps.state").utf8_cut(chunk, keep)
    if keep < #chunk then capped = true; stop_for_cap() end
    if len_name == "out" then out_len = len + keep else err_len = len + keep end
  end
  local res = ctx.await(function(resolve)
    local ok_spawn, spawned = pcall(function()
      return vim.system(
        { "bash", "-lc", cmd },
        {
          text = true,
          cwd = vim.fn.getcwd(-1, -1),
          detach = true,
          stdout = function(_, chunk) take(stdout, "out", chunk) end,
          stderr = function(_, chunk) take(stderr, "err", chunk) end,
        },
        function(out)
          finished = true
          release()
          resolve(out)
        end)
    end)
    if not ok_spawn then
      finished = true
      release()
      resolve({ code = -1, stderr = "bash: could not spawn: " .. tostring(spawned) })
      return
    end
    proc = spawned
    if ctx.on_cancel then
      ctx.on_cancel(function() kill_tree("sigkill") end)
    end
    -- opts.timeout only SIGTERMs the direct child, the same defect as
    -- proc:kill above, so the timeout is enforced by hand: SIGTERM the
    -- group, then SIGKILL it if it has not exited after a grace period.
    -- The finished guard keeps a stale timer from signalling a recycled pgid.
    vim.defer_fn(function()
      if finished then return end
      timed_out = true
      kill_tree("sigterm")
      vim.defer_fn(function()
        if not finished then kill_tree("sigkill") end
      end, 2000)
    end, timeout_ms)
  end)
  local lines = { "exit code: " .. tostring(res.code) }
  if timed_out then
    lines[#lines] = lines[#lines] .. " (killed: exceeded timeout of " .. timeout_ms .. " ms)"
  end
  if capped then
    lines[#lines + 1] = "output truncated at " .. cap .. " bytes per stream"
  end
  lines[#lines + 1] = "stdout:"
  lines[#lines + 1] = table.concat(stdout)
  lines[#lines + 1] = "stderr:"
  lines[#lines + 1] = table.concat(stderr) .. (res.stderr or "")
  if nudge then lines[#lines + 1] = nudge end
  return table.concat(lines, "\n")
end
