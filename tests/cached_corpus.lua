local M = {}

function M.run(ctx, config)
  local stop_reason, launcher, timer, escalation, complete, settle
  local streams = { stdout = {}, stderr = {} }
  local pipes = {}
  local result

  local function close_pipe(name)
    local pipe = pipes[name]
    if not pipe then return end
    pipes[name] = nil
    pipe:close()
  end

  local function control(args, ms, next_step)
    local argv = { config.systemctl, "--user", "--no-pager" }
    vim.list_extend(argv, args)
    local ok, err = pcall(vim.system, argv, { text = true, timeout = ms, env = config.env }, vim.schedule_wrap(next_step))
    if not ok then vim.schedule(function() next_step({ code = -1, stderr = tostring(err) }) end) end
  end

  local function finish(cleanup_error)
    if complete then return end
    complete = true
    for _, t in ipairs({ timer or false, escalation or false }) do
      if t and not t:is_closing() then t:close() end
    end
    close_pipe("stdout")
    close_pipe("stderr")
    local out = { code = result.code, stdout = table.concat(streams.stdout), stderr = table.concat(streams.stderr) }
    if stop_reason then
      out.code = stop_reason == "timeout" and 124 or -1
      out.stderr = out.stderr .. ("test_cached_corpus: %s (%s; launcher exit %d, signal %d)\n")
        :format(stop_reason, config.unit, result.code, result.signal or 0)
    end
    if cleanup_error then
      if out.code == 0 then out.code = -1 end
      out.stderr = out.stderr .. ("test_cached_corpus: cleanup unverified for %s: %s\n"):format(config.unit, cleanup_error)
    end
    settle(out)
  end

  local function final_stop(attempt)
    control({ "stop", config.unit }, 14000, function(stopped)
      control({ "show", config.unit, "-p", "LoadState", "-p", "ActiveState", "-p", "ControlGroup" }, 2000, function(state)
        local props = {}
        for key, value in (state.stdout or ""):gmatch("([%a]+)=([^\n]*)") do props[key] = value end
        local absent = state.code == 0 and props.LoadState == "not-found" and props.ActiveState == "inactive"
          and props.ControlGroup == ""
        if absent and attempt >= 2 then
          finish()
        elseif attempt < 3 then
          vim.defer_fn(function() final_stop(attempt + 1) end, 100)
        else
          finish((stopped.stderr or "") .. (state.stderr or "") .. (state.stdout or ""))
        end
      end)
    end)
  end

  local function request_stop(reason)
    if complete or stop_reason then return end
    stop_reason = reason
    if not launcher then return end
    control({ "stop", "--no-block", config.unit }, 1500, function() end)
    escalation = vim.defer_fn(function()
      if launcher then launcher:kill("sigkill") end
    end, 500)
  end

  local out = ctx.await(function(resolve)
    settle = resolve
    ctx.on_cancel(function() request_stop("cancelled") end)
    if ctx.cancelled() or stop_reason then
      request_stop("cancelled")
      result = { code = -1 }
      finish()
      return
    end
    for _, name in ipairs({ "stdout", "stderr" }) do pipes[name] = assert(vim.uv.new_pipe(false)) end
    local env = {}
    for key, value in pairs(vim.fn.environ()) do
      env[key] = value
    end
    for key, value in pairs(config.env) do env[key] = value end
    for _, key in ipairs({ "CLASSIFIER_SANDBOX_INNER", "BASH_ENV", "ENV" }) do env[key] = nil end
    local entries = {}
    for key, value in pairs(env) do entries[#entries + 1] = key .. "=" .. value end
    local args = { unpack(config.argv, 2) }
    local err
    launcher, err = vim.uv.spawn(config.argv[1], { args = args, cwd = config.cwd, env = entries, stdio = { nil, pipes.stdout, pipes.stderr } },
      function(code, signal)
        launcher:close()
        launcher = nil
        result = { code = signal == 0 and code or 128 + signal, signal = signal }
        vim.schedule(function() final_stop(1) end)
      end)
    if not launcher then
      result = { code = -1 }
      streams.stderr[1] = tostring(err)
      finish()
      return
    end
    for name, pipe in pairs(pipes) do
      pipe:read_start(function(read_error, data)
        if read_error then streams.stderr[#streams.stderr + 1] = tostring(read_error) end
        if data then streams[name][#streams[name] + 1] = data else close_pipe(name) end
      end)
    end
    timer = vim.defer_fn(function() request_stop("timeout") end, config.timeout_ms)
  end)
  if not out or ctx.cancelled() and out.code == 0 then
    return { code = -1, stdout = out and out.stdout or "", stderr = "test_cached_corpus: cancelled\n" }
  end
  return out
end

function M.config(input)
  local paths = {
    "/nix/store/pwnnqggdzcrwjkbb2735pd35xk7sm9vr-luajit2.1-busted-2.3.0-1/bin",
    "/nix/store/4cjb4nvgqpq50hdihw3nl4s62k6n4b5j-luajit2.1-nlua-0.3.1-1/bin",
    "/nix/store/dk88liwfgr1c3zgv1ic54kd01x58if5q-bubblewrap-0.13.1/bin",
  }
  local executables = {}
  for _, name in ipairs({ "bash", "nvim", "env", "git", "jj", "date", "timeout", "find", "grep", "tee", "awk", "sed",
    "mkdir", "rm", "readlink", "chmod", "systemctl", "systemd-run" }) do
    local path = vim.uv.fs_realpath(vim.fn.exepath(name))
    assert(path and path:match("^/nix/store/"), "non-store executable " .. name)
    executables[name] = path
    paths[#paths + 1] = vim.fs.dirname(path)
  end
  local unit = ("classifier-test-sandbox-%d-%.0f.service"):format(vim.uv.os_getpid(), vim.uv.hrtime())
  local runtime = vim.env.CLASSIFIER_SANDBOX_RUNTIME_MAX_SEC or "5400"
  assert(runtime:match("^[1-9]%d*$") and tonumber(runtime) <= 5400, "runtime must be 1–5400 seconds")
  local argv = { executables.bash, "tests/sandbox.sh" }
  if not input.full then
    vim.list_extend(argv, { "tests/fuzz_provenance_spec.lua", "tests/fuzz_boundaries_spec.lua", "tests/fuzz_requested_work_spec.lua" })
  end
  return {
    argv = argv, systemctl = executables.systemctl, unit = unit, timeout_ms = (tonumber(runtime) + 30) * 1000,
    env = { PATH = table.concat(paths, ":"), STRAPS_ROOT = "../straps", CLASSIFIER_SANDBOX_UNIT = unit,
      CLASSIFIER_SANDBOX_RUNTIME_MAX_SEC = runtime },
  }
end

return M
