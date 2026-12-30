local M = {}
M.models = { typesafe = "offline-typesafe", anthropic = "offline-anthropic", openai = "offline-openai" }

M.root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
M.straps_root = vim.env.STRAPS_ROOT and vim.fn.fnamemodify(vim.env.STRAPS_ROOT, ":p"):gsub("/$", "") or nil
assert(M.straps_root and vim.fn.filereadable(M.straps_root .. "/lua/straps/init.lua") == 1,
  "STRAPS_ROOT must name a straps checkout; run the suite through tests/run.sh or tests/sandbox.sh")
vim.opt.rtp:prepend(M.straps_root)
vim.opt.rtp:prepend(M.root)
package.path = table.concat({ M.root .. "/lua/?.lua", M.root .. "/lua/?/init.lua", M.root .. "/?.lua",
  M.straps_root .. "/lua/?.lua", M.straps_root .. "/lua/?/init.lua", package.path }, ";")

function M.setup(opts)
  return require("straps").setup(vim.tbl_extend("force", { session_dir = vim.fn.tempname() }, opts or {}))
end

function M.await(start)
  local done, value = false, nil
  start(function(result) done, value = true, result end)
  assert(vim.wait(30000, function() return done end, 5), "await did not finish")
  return value
end

_G.CLASSIFIER_STUBS = _G.CLASSIFIER_STUBS or {}

function M.stub(name, fn, opts)
  _G.CLASSIFIER_STUBS[name] = fn
  local kind = name:match("^(%a+)%.")
  require("straps.registry").define({
    name = name, kind = kind, doc = "test stub",
    source = ("return function(...) return _G.CLASSIFIER_STUBS[%q](...) end"):format(name),
  }, vim.tbl_extend("force", { scope = "global" }, opts or {}))
end

function M.set_stub(name, fn)
  assert(_G.CLASSIFIER_STUBS[name], "no stub defined for " .. name)
  _G.CLASSIFIER_STUBS[name] = fn
end

M.TRANSPORTS = vim.tbl_values(require("straps_classifier.adapter").TRANSPORTS)
table.sort(M.TRANSPORTS)
M.handlers = {}

function M.reset_handlers()
  M.handlers.call = function() end
  M.handlers.capability = nil
end

function M.route_classifier_calls()
  M.reset_handlers()
  for _, name in ipairs(M.TRANSPORTS) do
    M.stub(name, function(...) return M.handlers.call(name, ...) end)
  end
  M.stub("fn.capability", function(...)
    if M.handlers.capability then return M.handlers.capability(...) end
  end)
end

function M.tool(name, source)
  require("straps.registry").define({ name = "tool." .. name, kind = "tool", doc = "test tool", capability = "exec", source = source },
    { scope = "global" })
end

function M.measured_bash()
  local entry = require("straps.registry").get("tool.bash")
  local file = assert(io.open(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/fixtures/measured_bash.lua", "rb"))
  entry.source = file:read("*a")
  file:close()
  return entry
end

local curl = {}
M.curl = curl
curl.dir = vim.env.CLASSIFIER_TEST_CURL_DIR

local function control_dir()
  assert(curl.dir and vim.fn.isdirectory(curl.dir) == 1,
    "CLASSIFIER_TEST_CURL_DIR is unset; run the suite through tests/run.sh or tests/sandbox.sh")
  return curl.dir
end

local function write(path, text)
  local file = assert(io.open(path, "wb"))
  file:write(text)
  file:close()
end

local function read(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local text = file:read("*a")
  file:close()
  return text
end

function curl.respond(source)
  local path = control_dir() .. "/responder.lua"
  write(path .. ".tmp", table.concat({
    "local dir = assert(arg[1])",
    "local stub = tonumber(arg[2])",
    "local function stub_gone()",
    "  local f = io.open('/proc/' .. stub .. '/stat', 'rb')",
    "  local state = f and f:read('*a'):match('^%d+ %b() (%a)')",
    "  if f then f:close() end",
    "  return state == 'Z' or vim.uv.kill(stub, 0) ~= 0",
    "end",
    "if stub then vim.uv.new_timer():start(100, 100, function() if stub_gone() then vim.uv.kill(vim.uv.os_getpid(), 9) end end) end",
    "local function read(name) local f = io.open(dir .. '/' .. name, 'rb') if not f then return nil end local t = f:read('*a') f:close() return t end",
    "local function write(name, text) local f = assert(io.open(dir .. '/' .. name, 'wb')) f:write(text) f:close() end",
    "local argv = vim.split(read('argv') or '', '\\0', { plain = true })",
    "argv[#argv] = nil",
    "local request = { argv = argv, stdin = read('stdin') }",
    "function request.http(body, status)",
    "  local format",
    "  for i, value in ipairs(argv) do",
    "    if value == '-w' or value == '--write-out' then",
    "      assert(format == nil, 'request.http supports one -w, got a second')",
    "      format = assert(argv[i + 1], 'request.http needs a format after -w')",
    "    else",
    "      assert(not (value:match('^%-[^-]*w') or value:match('^%-%-write%-out=')), 'request.http needs -w and its format as separate arguments, got ' .. value)",
    "    end",
    "  end",
    "  if not format then return { stdout = body } end",
    "  local out = format:gsub('%%{http_code}', tostring(status or 200))",
    "  assert(not out:find('%%{'), 'request.http supports only the http_code variable in -w, got ' .. format)",
    "  return { stdout = body .. out }",
    "end",
    "local function integer(value, name) assert(value == nil or (type(value) == 'number' and value % 1 == 0 and value >= 0 and value <= 255), 'responder ' .. name .. ' must be an integer from 0 to 255') end",
    "local function reply(out) integer(out.code, 'code') assert(out.signal == nil or (type(out.signal) == 'string' and out.signal:match('^%u+$') ~= nil), 'responder signal must be a signal name') write('stdout', out.stdout or '') write('stderr', out.stderr or '') write('code', tostring(out.code or 0)) if out.signal then write('signal', tostring(out.signal)) end end",
    "local handler = (function() " .. source .. " end)()",
    "reply(handler(request))",
  }, "\n"))
  assert(os.rename(path .. ".tmp", path))
end

function curl.respond_with(fn)
  _G.CLASSIFIER_CURL_RESPONDER = fn
  local server = vim.v.servername ~= "" and vim.v.servername or vim.fn.serverstart()
  curl.respond(table.concat({
    ("local channel = vim.fn.sockconnect('pipe', %q, { rpc = true })"):format(server),
    "return function(request)",
    "  local http = request.http",
    "  request.http = nil",
    "  local out = vim.rpcrequest(channel, 'nvim_exec_lua', 'return _G.CLASSIFIER_CURL_RESPONDER(...)', { request })",
    "  if out.http then return http(out.http, out.status) end",
    "  return out",
    "end",
  }, "\n"))
end

function curl.respond_static(out)
  curl.respond("local out = vim.json.decode(" .. ("%q"):format(vim.json.encode(out)) .. ") return function() return out end")
end

function curl.requests()
  local dir = control_dir() .. "/requests"
  local names = vim.fn.readdir(dir)
  table.sort(names)
  local result = {}
  for _, name in ipairs(names) do
    local argv = vim.split(read(dir .. "/" .. name .. "/argv") or "", "\0", { plain = true })
    argv[#argv] = nil
    local failed = vim.fn.filereadable(dir .. "/" .. name .. "/failed") == 1
    result[#result + 1] = { argv = argv, stdin = read(dir .. "/" .. name .. "/stdin"),
      responder_error = failed and (read(dir .. "/" .. name .. "/responder.log") or "") or nil }
  end
  return result
end

function curl.reset()
  local dir = control_dir()
  local failure
  for _, request in ipairs(vim.fn.isdirectory(dir .. "/requests") == 1 and curl.requests() or {}) do
    failure = failure or request.responder_error
  end
  vim.fn.delete(dir .. "/requests", "rf")
  vim.fn.mkdir(dir .. "/requests", "p")
  vim.fn.delete(dir .. "/responder.lua")
  vim.fn.delete(dir .. "/responder.lua.tmp")
  vim.fn.delete(dir .. "/pending", "rf")
  assert(failure == nil, "a scripted curl responder failed: " .. tostring(failure))
end

return M
