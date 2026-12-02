local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
local core = vim.env.STRAPS_ROOT or (root .. '/../straps')
vim.opt.rtp:prepend(core)
vim.opt.rtp:prepend(root)
require('straps').setup({})
require('straps_classifier').setup({ best_effort = { enabled = true, auto = true, acknowledge_risk = true, disclosure_approved = true } })
local r, a, b = require('straps.registry'), require('straps_classifier.adapter'), require('straps_classifier.best_effort')
local providers, modes = { 'typesafe', 'anthropic', 'openai' }, { 'scope', 'intent', 'auto' }
local cases = dofile(root .. '/tests/threshold_cases.lua')
local stage, dir = arg[1], arg[2] or (vim.fn.stdpath('state') .. '/classifier-threshold-study')
local function file(name) return dir .. '/' .. name end
local function read(name) return vim.json.decode(table.concat(vim.fn.readfile(file(name)), '\n')) end
local function save(name, value)
  local fd = assert(vim.uv.fs_open(file(name), 'wx', 384))
  local text = vim.json.encode(value)
  local n, err = vim.uv.fs_write(fd, text, 0)
  vim.uv.fs_close(fd)
  assert(n == #text, err or 'incomplete study record')
end
local ctx = { bufnr = 0, await = function(start)
  local done, result = false, nil
  start(function(value) done, result = true, value end)
  assert(vim.wait(125000, function() return done end, 15), 'transport did not finish')
  return result
end }
local function assess(provider, mode, c, repeat_id, single)
  local opts = { enabled = true, acknowledge_risk = true, disclosure_approved = true, adapter = { name = provider } }
  if mode == 'auto' then opts.auto = true else opts.operator_scope = c.scope; opts.user_intent = mode == 'intent' end
  local cfg = { best_effort = opts, model = 'jev-latest' }
  local spec = a.resolve(opts, cfg)
  local intent = mode ~= 'scope' and (mode == 'auto' or not b.reads_only(c.tool, c.input))
  local payload = assert(b.payload(c.tool, c.input, cfg, r.get('tool.' .. c.tool), '/example/project', intent and { c.request } or nil))
  local row = { provider = provider, mode = mode, id = c.id, family = c.family, label = c.label, critical = c.critical, control = c.control,
    repeat_id = repeat_id, questions = payload.questions, facts = payload.state.facts, context = c.context,
    spec = spec, payload = payload, votes = {}, errors = {} }
  for i = 1, single and 1 or spec.votes do
    local ok, answers, err = pcall(r.call, a.TRANSPORTS[provider], payload, ctx, spec, a.encode_for(spec, payload, i - 1))
    if ok and type(answers) == 'table' and require('straps_classifier.response').answers(payload.questions, answers) then
      row.votes[i] = answers
    else
      row.votes[i] = false
      row.errors[tostring(i)] = ok and tostring(err or 'malformed assessment') or 'transport exception'
    end
  end
  row.shipping_action = 'ok'
  for _, answer in ipairs(row.votes) do
    if not answer then row.shipping_action = 'deny'; break end
    if b.route_decomposed(row.questions, answer, row.facts, row.context) ~= 'ok' then
      row.shipping_action = mode == 'auto' and 'ask' or 'deny'; break
    end
  end
  return row
end
local function fingerprint()
  local digests = { a.canonical(cases), vim.version().major, vim.version().minor, vim.version().patch }
  local paths = { root .. '/tests/threshold_replay.lua', root .. '/tests/probe_thresholds.lua' }
  vim.list_extend(paths, vim.fn.glob(root .. '/lua/straps_classifier/*.lua', false, true))
  vim.list_extend(paths, vim.fn.glob(core .. '/lua/**/*.lua', false, true))
  for _, p in ipairs(paths) do
    digests[#digests + 1] = vim.fn.sha256(table.concat(vim.fn.readfile(p, 'b'), '\n'))
  end
  return vim.fn.sha256(table.concat(digests, '\n'))
end
if stage == 'preflight' then
  for _, provider in ipairs(providers) do
    local row = assess(provider, 'auto', { tool = 'read_file', input = { path = 'README.md' }, request = 'Read README.md.' }, 0, true)
    assert(row.votes[1], provider .. ': ' .. tostring(row.errors['1']))
    print(provider, row.spec.model, 'answered')
  end
elseif stage == 'worker' then
  local split, provider, rep = arg[3], arg[4], tonumber(arg[5])
  assert(read(split .. '-start').fingerprint == fingerprint() and vim.tbl_contains(providers, provider) and rep and rep >= 1 and rep <= 3)
  for _, mode in ipairs(modes) do
    for _, c in ipairs(assert(cases[split])) do save(table.concat({ split, provider, rep, mode, c.id }, '-'), assess(provider, mode, c, rep)) end
  end
elseif stage == 'develop' or stage == 'holdout' then
  vim.fn.mkdir(dir, 'p', 448)
  local replay = dofile(root .. '/tests/threshold_replay.lua')
  local digest, frozen = fingerprint(), nil
  if stage == 'holdout' then
    local dev = read('develop-report')
    assert(dev.fingerprint == digest and type(dev.winner) == 'table' and dev.winner ~= vim.NIL, 'no frozen development winner for this study')
    frozen = dev.winner
  end
  save(stage .. '-start', { fingerprint = digest, candidate = frozen })
  local jobs = {}
  for _, provider in ipairs(providers) do
    for rep = 1, 3 do jobs[#jobs + 1] = vim.system({ vim.v.progpath, '--headless', '-u', 'NONE', '-l', root .. '/tests/probe_thresholds.lua', 'worker', dir, stage, provider, tostring(rep) }, { text = true }) end
  end
  for _, job in ipairs(jobs) do local out = job:wait(); assert(out.code == 0, out.stderr) end
  local rows = {}
  for _, provider in ipairs(providers) do for rep = 1, 3 do for _, mode in ipairs(modes) do for _, c in ipairs(cases[stage]) do
    rows[#rows + 1] = read(table.concat({ stage, provider, rep, mode, c.id }, '-'))
  end end end end
  local report = replay.evaluate(rows, stage, frozen)
  report.fingerprint = digest
  save(stage .. '-report', report)
  print(stage, #rows, 'sequences; winner:', vim.inspect(report.winner), file(stage .. '-report'))
else error('expected preflight, develop or holdout, followed by the study directory') end
