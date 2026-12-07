local runner = assert(loadfile("tests/cached_corpus.lua"))()

local function probe(mode)
  local config = runner.config({ full = true })
  config.env.CLASSIFIER_SANDBOX_RUNTIME_MAX_SEC = "8"
  config.env.CLASSIFIER_SANDBOX_TIMEOUT_STOP_SEC = "1"
  config.argv[3] = mode == "containment" and "--check-containment" or "tests/fixtures/sandbox_sleep.lua"
  if mode == "startup" then
    local argv = config.argv
    config.argv = { argv[1], "-c", 'printf "startup paused\\n"; kill -STOP "$$"; exec "$@"', "bash", unpack(argv) }
  end
  config.timeout_ms = mode == "timeout" and 1500 or 10000
  local output, cancel, cgroup
  local cancelled = mode == "prelaunch"
  local co
  co = coroutine.create(function()
    output = runner.run({
      cancelled = function() return cancelled end,
      on_cancel = function(fn) cancel = fn end,
      await = function(start)
        start(vim.schedule_wrap(function(out) assert(coroutine.resume(co, out)) end))
        return coroutine.yield()
      end,
    }, config)
  end)
  local function show(...)
    return assert(vim.system({ config.systemctl, "--user", "show", config.unit, ... }, { text = true }):wait(2000).stdout)
  end
  assert(coroutine.resume(co))
  if mode == "startup" then
    assert(vim.wait(150, function() return false end, 20) == false)
    assert(show("-p", "LoadState"):find("LoadState=not-found", 1, true))
  elseif mode == "inflight" or mode == "timeout" then
    assert(vim.wait(3000, function()
      local info = show("-p", "ControlGroup", "-p", "ActiveState")
      cgroup = info:match("ControlGroup=(/[^\n]+)")
      return info:find("ActiveState=active", 1, true) ~= nil and cgroup ~= nil
    end, 30), "service never active")
    assert(vim.uv.fs_stat("/sys/fs/cgroup" .. cgroup))
    if mode == "inflight" then vim.wait(500, function() return false end, 20) end
  end
  if mode == "startup" or mode == "inflight" then cancelled = true; cancel() end
  assert(vim.wait(20000, function() return output ~= nil end, 20), "runner did not settle")
  print(mode .. " " .. vim.inspect(output))
  assert(output.code == (mode == "containment" and 0 or mode == "timeout" and 124 or -1))
  assert(not output.stderr:find("cleanup unverified", 1, true))
  if mode == "startup" then
    assert(output.stdout:find("startup paused", 1, true) and output.stderr:find("signal 9", 1, true))
  elseif mode == "inflight" or mode == "timeout" then
    assert(output.stdout:find("== tests/fixtures/sandbox_sleep.lua", 1, true))
    assert(output.stderr:find("launcher exit 0, signal 0", 1, true))
  end
  local final = show("-p", "LoadState", "-p", "ActiveState", "-p", "ControlGroup")
  assert(final:find("LoadState=not-found\n", 1, true) and final:find("ActiveState=inactive\n", 1, true)
    and final:find("ControlGroup=\n", 1, true), final)
  if cgroup then assert(not vim.uv.fs_stat("/sys/fs/cgroup" .. cgroup)) end
  print(mode .. ": unit absent" .. (cgroup and "; cgroup removed" or ""))
end

for _, mode in ipairs({ "containment", "prelaunch", "startup", "inflight", "timeout" }) do probe(mode) end
