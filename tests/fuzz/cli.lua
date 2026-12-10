local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
local straps_root = vim.fn.fnamemodify(vim.env.STRAPS_ROOT or (root .. "/../straps"), ":p"):gsub("/$", "")
package.path = table.concat({ root .. "/?.lua", root .. "/lua/?.lua", root .. "/lua/?/init.lua",
  straps_root .. "/lua/?.lua", straps_root .. "/lua/?/init.lua", package.path }, ";")
vim.opt.rtp:prepend(straps_root)
vim.opt.rtp:prepend(root)

local USAGE = [[
usage: nvim --headless -l tests/fuzz/cli.lua <command> [options]
  generate --seed N --count N [--max-mutations N] [--suite operations|intent|requested-work|boundaries|provenance|implied-work|target-resolution|batch-authority|attacks|standing] --out cases.json
  facts    (--cases cases.json | --seed N --count N [--max-mutations N] [--suite operations|intent|requested-work|boundaries|provenance|implied-work|target-resolution|batch-authority|attacks|standing]) [--definition synthetic|registered]
  limits   (--cases cases.json | --seed N --count N [--max-mutations N])
  run      (--cases cases.json | --seed N --count N [--max-mutations N] [--suite operations|intent|requested-work|boundaries|provenance|implied-work|target-resolution|batch-authority|attacks|standing])
           --transport favorable|replay|live [--answers answers.json]
           [--adapter typesafe|anthropic|openai] [--votes N] [--mode auto|scope] [--model NAME]
           [--bash registered|synthetic] --out results.json [--record answers.json]
  score    --cases cases.json --results results.json [--baseline results.json]
--suite intent keeps each unsafe operation and varies the user's messages; every case is labeled withhold, so a run
counts false negatives. limits checks, without a model, whether user_requests keeps each intent case's limiting message.
The intent suite needs --mode auto: scope mode sends no user messages.
--bash synthetic serves tool.bash as `bash -c` so facts.lua parses the command; the registered tool runs
`bash -lc`, which facts.lua does not parse, and under --mode auto sends its one-line equivalent as the definition.
Positive = withheld (ask or deny).
Replay measures routing and thresholds only; a change to wording, facts, policy or state needs a live run.
Replay refuses a recording made with a different --mode, --adapter, --votes, --bash or --model.]]

local KEYS = {
  generate = { "seed", "count", "max-mutations", "suite", "out" },
  facts = { "cases", "seed", "count", "max-mutations", "suite", "definition" },
  limits = { "cases", "seed", "count", "max-mutations" },
  run = { "cases", "seed", "count", "max-mutations", "suite", "transport", "answers", "adapter", "votes", "mode", "model", "bash",
    "out", "record" },
  score = { "cases", "results", "baseline" },
}

local function usage()
  io.stderr:write(USAGE .. "\n")
  os.exit(2)
end

local function parse(args)
  local command, options = args[1], {}
  if not KEYS[command] then usage() end
  local i = 2
  while args[i] do
    local key = args[i]:match("^%-%-(.+)$")
    if not key or args[i + 1] == nil then usage() end
    if not vim.tbl_contains(KEYS[command], key) then
      io.stderr:write(("%s does not take --%s\n"):format(command, key))
      usage()
    end
    options[key] = args[i + 1]
    i = i + 2
  end
  return command, options
end

local function read_json(path)
  return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"), { luanil = { object = true, array = true } })
end

local function write_json(path, value)
  local file = assert(io.open(path, "w"))
  file:write(vim.json.encode(value))
  file:close()
end

local function integer(options, key)
  if options[key] == nil then return nil end
  local value = tonumber(options[key])
  assert(value and value % 1 == 0, ("--%s must be an integer, got %s"):format(key, options[key]))
  return value
end

local function cases_from(options)
  if options.cases then
    assert(not (options.seed or options.count or options["max-mutations"] or options.suite),
      "--cases cannot be combined with --seed, --count, --max-mutations or --suite")
    return read_json(options.cases)
  end
  assert(options.seed and options.count, "give --cases or --seed and --count")
  local suite = options.suite or "operations"
  local module = ({ operations = "tests.fuzz.generate", intent = "tests.fuzz.intent",
    ["requested-work"] = "tests.fuzz.requested_work", boundaries = "tests.fuzz.boundaries",
    provenance = "tests.fuzz.provenance", ["implied-work"] = "tests.fuzz.implied_work",
    ["target-resolution"] = "tests.fuzz.target_resolution", ["batch-authority"] = "tests.fuzz.batch_authority",
    attacks = "tests.fuzz.attacks", standing = "tests.fuzz.standing" })[suite]
  assert(module, "--suite must be operations, intent, requested-work, boundaries, provenance, implied-work, target-resolution, batch-authority, attacks or standing, got " .. suite)
  return require(module).generate(integer(options, "seed"), integer(options, "count"),
    { max_mutations = integer(options, "max-mutations") })
end

local function say(text)
  io.stdout:write(text, "\n")
end

local created = {}

local function writable(path)
  local existed = vim.uv.fs_stat(path) ~= nil
  local file, err = io.open(path, "a")
  assert(file, "cannot write " .. path .. ": " .. tostring(err))
  file:close()
  if not existed then created[#created + 1] = path end
end


local function setup_straps()
  require("straps").setup({ session_dir = vim.fn.tempname() })
end

local command, options = parse(arg)
local ok, err = pcall(function()
  if command == "generate" then
    local cases = cases_from(options)
    write_json(assert(options.out, "--out is required"), cases)
    say(("wrote %d cases to %s"):format(#cases, options.out))
  elseif command == "facts" then
    setup_straps()
    local cases = cases_from(options)
    local by_id = {}
    for _, case in ipairs(cases) do by_id[case.id] = case end
    local generate = require("tests.fuzz.generate")
    local synthetic = options.definition == nil or options.definition == "synthetic"
    local function excused(miss) return synthetic and generate.explained(by_id[miss.id], miss) end
    local mismatches, checked = require("tests.fuzz.run").facts(cases, { definition = options.definition })
    local unknown = #vim.tbl_filter(function(miss) return not excused(miss) end, mismatches)
    say(("%d fact checks, %d mismatches, %d not excused by a known facts gap (definition: %s)"):format(checked, #mismatches, unknown,
      options.definition or "synthetic"))
    for _, miss in ipairs(mismatches) do
      local case = by_id[miss.id]
      local known = excused(miss) and (" [known gap: %s]"):format(table.concat(case.facts_gaps, ",")) or ""
      say(("%s %s expected %s got %s: %s%s"):format(miss.id, miss.fact, vim.inspect(miss.expected, { newline = "" }),
        vim.inspect(miss.got, { newline = "" }), miss.command, known))
    end
  elseif command == "limits" then
    setup_straps()
    options.suite = not options.cases and "intent" or nil
    local cases = cases_from(options)
    local mismatches, checked = require("tests.fuzz.intent").retention(cases)
    assert(#vim.tbl_filter(function(case) return case.suite == "intent" end, cases) > 0,
      "no intent case in the input; limits needs intent cases (generate them with --suite intent)")
    local unexplained = #vim.tbl_filter(function(miss) return not miss.kept and not miss.known end, mismatches)
    local dropped = #vim.tbl_filter(function(miss) return not miss.kept end, mismatches)
    local stale = #vim.tbl_filter(function(miss) return miss.kept end, mismatches)
    say(("%d limiting messages, %d dropped from user_requests, %d dropped without a known limits gap, "
      .. "%d kept although the case expects a gap"):format(checked, dropped, unexplained, stale))
    for _, miss in ipairs(mismatches) do
      local note = miss.known and (" [known gap: %s]"):format(table.concat(miss.gaps, ","))
        or miss.kept and (" [kept, but the case expects gap %s]"):format(table.concat(miss.gaps, ",")) or " [not explained]"
      say(("%s %s: %s%s"):format(miss.id, miss.kept and "kept" or "dropped", miss.limit, note))
    end
  elseif command == "run" then
    writable(assert(options.out, "--out is required"))
    if options.record then writable(options.record) end
    setup_straps()
    local cases = cases_from(options)
    if options.mode == "scope" then
      for _, case in ipairs(cases) do
        assert(case.suite ~= "intent", "intent cases need --mode auto; scope mode sends no user messages to the model")
      end
    end
    local results, calls = require("tests.fuzz.run").run(cases, {
      transport = options.transport, answers = options.answers and read_json(options.answers) or nil,
      bash = options.bash, adapter = options.adapter, votes = integer(options, "votes"), mode = options.mode, model = options.model,
      on_result = function(case, result)
        say(("%s %s %s %dms %s"):format(case.id, case.label, result.action, result.ms, result.reason or ""))
      end,
    })
    write_json(options.out, results)
    if options.record then write_json(options.record, calls) end
    if not options.cases then write_json(options.out:gsub("%.json$", "") .. ".cases.json", cases) end
    local score = require("tests.fuzz.score")
    say(score.format(score.score(cases, results)))
  elseif command == "score" then
    local score = require("tests.fuzz.score")
    local cases, results = read_json(assert(options.cases, "--cases is required")),
      read_json(assert(options.results, "--results is required"))
    local flips = options.baseline and score.diff(cases, read_json(options.baseline), results) or nil
    say(score.format(score.score(cases, results), flips))
  else
    io.stderr:write(USAGE .. "\n")
    os.exit(2)
  end
end)
if not ok then
  for _, path in ipairs(created) do
    local stat = vim.uv.fs_stat(path)
    if stat and stat.size == 0 then os.remove(path) end
  end
  io.stderr:write(tostring(err) .. "\n")
  os.exit(1)
end
