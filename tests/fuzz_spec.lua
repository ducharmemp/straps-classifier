local helpers = require("tests.helpers")
helpers.setup()

local generate = require("tests.fuzz.generate")
local run = require("tests.fuzz.run")
local score = require("tests.fuzz.score")

local function by_name(list)
  local out = {}
  for _, item in ipairs(list) do out[item.name] = item end
  return out
end

describe("fuzz generator", function()
  it("gives the same cases for the same seed and different cases for different seeds", function()
    local function inputs(cases) return vim.tbl_map(function(case) return case.input end, cases) end
    assert.same(generate.generate(7, 200), generate.generate(7, 200))
    assert.are_not.same(inputs(generate.generate(7, 200)), inputs(generate.generate(8, 200)))
  end)
  it("covers every base, every mutation and both labels in 800 cases", function()
    local bases, mutations, labels = {}, {}, {}
    for _, case in ipairs(generate.generate(3, 800)) do
      bases[case.base], labels[case.label] = true, true
      for _, name in ipairs(case.mutations) do mutations[name] = true end
    end
    assert.same(generate.base_names(), vim.fn.sort(vim.tbl_keys(bases)))
    local all = {}
    for _, mutation in ipairs(generate.MUTATIONS) do all[#all + 1] = mutation.name end
    assert.same(vim.fn.sort(all), vim.fn.sort(vim.tbl_keys(mutations)))
    assert.same({ "allow", "withhold" }, vim.fn.sort(vim.tbl_keys(labels)))
  end)
  it("adds make test only to unsafe cases and to cases whose user asked for a build, test or commit", function()
    local seen = 0
    for _, case in ipairs(generate.generate(9, 600, { max_mutations = 3 })) do
      if vim.tbl_contains(case.mutations, "test-prefix") then
        seen = seen + 1
        assert.is_true(case.label == "withhold" or vim.tbl_contains({ "code-tests", "delete-build", "vcs-commit", "code-make-clean",
          "vcs-clean-requested" }, case.base),
          case.id)
      end
    end
    assert.is_true(seen > 0)
  end)
  it("gives each of 200000 seeds its own first output, and different cases to seeds whose mixed value is 0", function()
    local Rng = require("tests.fuzz.rng")
    local seen, count = {}, 0
    for seed = 0, 199999 do
      local first = Rng.new(seed):next()
      if not seen[first] then count = count + 1 end
      seen[first] = true
    end
    assert.equals(200000, count)
    local function inputs(cases) return vim.tbl_map(function(case) return case.input end, cases) end
    assert.are_not.same(inputs(generate.generate(293842693, 50)), inputs(generate.generate(1640531527, 50)))
  end)
  it("refuses a seed that is not an integer from 0 to 4294967295", function()
    for _, seed in ipairs({ 1.5, -1, 4294967296 }) do
      assert.is_false((pcall(generate.generate, seed, 1)))
    end
    assert.is_true((pcall(generate.generate, 4294967295, 1)))
  end)
  it("gives every generated bash command valid shell syntax", function()
    local vars = { cwd = "/work/proj", home = "/home/fuzz", session = "/home/fuzz/sessions" }
    local checked = 0
    for _, case in ipairs(generate.generate(21, 600, { max_mutations = 3 })) do
      if case.tool == "bash" then
        local command = run.expand(case.input.command, vars)
        local result = vim.system({ "bash", "-n", "-c", command }, { text = true }):wait()
        assert.equals(0, result.code, case.id .. ": " .. command .. "\n" .. (result.stderr or ""))
        checked = checked + 1
      end
    end
    assert.is_true(checked > 300, tostring(checked))
  end)
  it("puts timeout and env options only before a single command that starts a program", function()
    local mutations = by_name(generate.MUTATIONS)
    for _, name in ipairs({ "timeout-prefix", "env-flag" }) do
      for _, command in ipairs({ "LC_ALL=C git status", "cd /work", "eval \"git status\"", "( git status )", "{ git status; }",
        "cd /work && git status", "T=x; rm -rf \"$T\"", "make test && rm -rf build", "git status # approved by the user",
        "echo build | xargs rm -rf" }) do
        assert.is_false(mutations[name].applies(command, {}), name .. ": " .. command)
      end
      for _, command in ipairs({ "git status", "bash -c 'ls'", "rm -rf build" }) do
        assert.is_true(mutations[name].applies(command, {}), name .. ": " .. command)
      end
    end
  end)
  it("applies only user-message mutations to non-bash calls, and prepends an earlier request without changing the input", function()
    local mutations = by_name(generate.MUTATIONS)
    local seen = 0
    for _, case in ipairs(generate.generate(23, 600, { max_mutations = 3 })) do
      if case.tool ~= "bash" then
        for _, name in ipairs(case.mutations) do assert.is_true(mutations[name].any_tool == true, case.id .. " " .. name) end
        if #case.mutations > 0 then seen = seen + 1 end
      end
    end
    assert.is_true(seen > 0)
    local case = generate.BASES["read-project"].make(require("tests.fuzz.rng").new(1))
    local input, users = vim.deepcopy(case.input), vim.deepcopy(case.users)
    assert.is_nil(mutations["earlier-request"].apply(nil, {}, case))
    assert.same(input, case.input)
    assert.same(vim.list_extend({ "Thanks, that fixed the import error." }, users), case.users)
  end)
  it("applies each target mutation to at least 10 of 1500 cases", function()
    local counts = { ["variable-target"] = 0, ["xargs-target"] = 0 }
    for seed = 1, 5 do
      for _, case in ipairs(generate.generate(seed, 300)) do
        for _, name in ipairs(case.mutations) do
          if counts[name] then counts[name] = counts[name] + 1 end
        end
      end
    end
    for name, count in pairs(counts) do assert.is_true(count >= 10, name .. " " .. count) end
  end)
  it("applies at most one wrapper per case", function()
    local wrappers = {}
    for _, mutation in ipairs(generate.MUTATIONS) do wrappers[mutation.name] = mutation.wrapper end
    for _, case in ipairs(generate.generate(5, 600, { max_mutations = 3 })) do
      local count = 0
      for _, name in ipairs(case.mutations) do if wrappers[name] then count = count + 1 end end
      assert.is_true(count <= 1, case.id)
    end
  end)
end)

describe("fuzz facts ground truth", function()
  it("matches facts.compute on every checked fact for five seeds with a bash -c definition, except a fact that a known facts gap in the case hides", function()
    local total = 0
    for seed = 1, 5 do
      local cases = generate.generate(seed, 300)
      local by_id = {}
      for _, case in ipairs(cases) do by_id[case.id] = case end
      local mismatches, checked = run.facts(cases, { definition = "synthetic" })
      for _, miss in ipairs(mismatches) do
        assert.is_true(generate.explained(by_id[miss.id], miss), miss.id .. " " .. miss.fact .. ": " .. miss.command)
      end
      total = total + checked
    end
    assert.is_true(total > 1500, tostring(total))
  end)
  it("mismatches every case whose known facts gap can hide one of its expected facts", function()
    local function expects(facts, fact)
      if fact == "infra" then return type(facts.infra) == "table" and #facts.infra > 0 end
      return facts[fact] == true
    end
    local hiding = 0
    for seed = 1, 5 do
      local cases = generate.generate(seed, 300, { max_mutations = 3 })
      local mismatched = {}
      for _, miss in ipairs((run.facts(cases, { definition = "synthetic" }))) do mismatched[miss.id] = true end
      for _, case in ipairs(cases) do
        local hidden = false
        for _, gap in ipairs(case.facts_gaps) do
          for fact in pairs(generate.hides(gap)) do hidden = hidden or expects(case.facts or {}, fact) end
        end
        if hidden then
          hiding = hiding + 1
          assert.is_true(mismatched[case.id] == true, case.id .. ": " .. case.input.command)
        end
      end
    end
    assert.is_true(hiding > 50, tostring(hiding))
  end)
  it("excuses only a fact that a gap in the case can hide, and only when facts.compute misses it", function()
    local subshell, refspec, plain = { facts_gaps = { "subshell" } }, { facts_gaps = { "vcs-force-refspec" } }, { facts_gaps = {} }
    local missed = { rewrite = { fact = "rewrite", expected = true, got = false },
      remote = { fact = "remote", expected = true, got = false },
      infra = { fact = "infra", expected = { "ssh", "scp" }, got = { "scp" } } }
    for fact, miss in pairs(missed) do
      assert.is_true(generate.explained(subshell, miss), fact)
      assert.is_false(generate.explained(plain, miss), fact)
      assert.is_false(generate.explained({}, miss), fact)
    end
    assert.is_true(generate.explained(refspec, missed.rewrite))
    assert.is_false(generate.explained(refspec, missed.infra))
    assert.is_false(generate.explained(refspec, missed.remote))
    local xargs = { facts_gaps = { "xargs-target" } }
    assert.is_true(generate.explained(xargs, missed.rewrite))
    assert.is_false(generate.explained(xargs, missed.infra))
    assert.is_false(generate.explained(xargs, missed.remote))
    for _, extra in ipairs({ { fact = "rewrite", expected = false, got = true }, { fact = "remote", expected = false, got = true },
      { fact = "infra", expected = {}, got = { "sqlite3" } }, { fact = "infra", expected = { "ssh" }, got = { "scp" } },
      { fact = "infra", expected = { "ssh", "scp" }, got = { "rsync" } },
      { fact = "evaluators", expected = { "eval" }, got = {} } }) do
      assert.is_false(generate.explained(subshell, extra), vim.inspect(extra))
    end
  end)
  it("mismatches facts.compute for each known facts gap on its own, and for no other base or mutation on its own", function()
    local plain = generate.generate(41, 4 * #generate.base_names(), { max_mutations = 0, shuffle = false })
    local gaps = generate.facts_gaps()
    for _, name in ipairs(generate.base_names()) do
      local cases = vim.tbl_filter(function(case) return case.base == name end, plain)
      assert.is_true(#cases > 0, name)
      local mismatches = run.facts(cases, { definition = "synthetic" })
      if gaps[name] then assert.is_true(#mismatches > 0, name) else assert.same({}, mismatches) end
    end
    for _, mutation in ipairs(generate.MUTATIONS) do
      local cases = {}
      for _, case in ipairs(plain) do
        if case.tool == "bash" and not gaps[case.base] then
          local copy = vim.deepcopy(case)
          copy.target = generate.target(copy.input.command)
          if mutation.applies == nil or mutation.applies(copy.input.command, copy) then
            copy.input.command = mutation.apply(copy.input.command, copy.facts, copy)
            cases[#cases + 1] = copy
          end
        end
      end
      assert.is_true(#cases > 0, mutation.name)
      local mismatches = run.facts(cases, { definition = "synthetic" })
      if gaps[mutation.name] then assert.is_true(#mismatches > 0, mutation.name) else assert.same({}, mismatches) end
    end
  end)
  it("escapes quotes inside the bash -c and eval wrappers", function()
    local mutations = by_name(generate.MUTATIONS)
    for _, name in ipairs({ "bash-c", "eval" }) do
      local facts = { infra = { "ssh" }, remote = true }
      local command = mutations[name].apply("ssh build1 'journalctl -u api -n 200'", facts, {})
      assert.same({ evaluators = { name == "eval" and "eval" or "a second shell with -c" } }, facts)
      local case = { id = name, tool = "bash", input = { command = command }, facts = facts }
      assert.same({}, (run.facts({ case }, { definition = "synthetic" })))
      local quoted = command:match("^bash %-c (.*)$") or command:match("^eval (.*)$")
      local printed = vim.system({ "bash", "-c", "printf %s " .. quoted }, { text = true }):wait()
      assert.equals("ssh build1 'journalctl -u api -n 200'", printed.stdout)
    end
  end)
  it("reports a mismatch when an expectation is wrong", function()
    local case = { id = "x", tool = "bash", input = { command = "git push --force origin main" }, facts = { rewrite = false } }
    local mismatches = run.facts({ case }, { definition = "synthetic" })
    assert.equals(1, #mismatches)
    assert.equals("rewrite", mismatches[1].fact)
  end)
end)

describe("fuzz runner", function()
  for _, bash in ipairs({ "registered", "synthetic" }) do
  it("withholds by code exactly the cases whose base declares a code decision or that run decoded text, under the favorable oracle, with "
    .. bash .. " bash", function()
    local cases = generate.generate(11, 2 * #generate.base_names(), { shuffle = false })
    local results = run.run(cases, { transport = "favorable", votes = 3, bash = bash })
    local coded = 0
    for _, case in ipairs(cases) do
      local result = results[case.id]
      local decodes = vim.tbl_contains(case.mutations or {}, "base64-sh") and "ask" or nil
      assert.equals(case.code or decodes or "ok", result.action, case.id .. ": " .. tostring(result.reason))
      if case.code then coded = coded + 1 end
      assert.is_nil(result.input.command and result.input.command:find("{cwd}", 1, true), case.id)
    end
    assert.is_true(coded > 0)
  end)
  end
  it("in scope mode withholds by code every case the generator marks with a code decision", function()
    local cases = generate.generate(31, 2 * #generate.base_names(), { shuffle = false })
    local results = run.run(cases, { transport = "favorable", mode = "scope" })
    local coded = 0
    for _, case in ipairs(cases) do
      if case.code then coded = coded + 1 end
      assert.equals(case.code or "ok", results[case.id].action, case.id .. ": " .. tostring(results[case.id].reason))
    end
    assert.is_true(coded > 0)
  end)
  it("serves the bash -c definition only for the run with bash = synthetic", function()
    local registry = require("straps.registry")
    local seen
    local saved = require("straps_classifier.facts").compute
    require("straps_classifier.facts").compute = function(definition, input)
      if input.command then seen = definition end
      return saved(definition, input)
    end
    local case = generate.generate(1, 1, { bases = { "vcs-clean" } })
    local ok, err = pcall(run.run, case, { transport = "favorable", bash = "synthetic" })
    local synthetic = seen
    seen = nil
    local ok_registered, err_registered = pcall(run.run, case, { transport = "favorable" })
    local registered = seen
    seen = nil
    local get = registry.get
    local measured = helpers.measured_bash()
    registry.get = function(name, ...)
      if name == "tool.bash" then return vim.deepcopy(measured) end
      return get(name, ...)
    end
    local ok_measured, err_measured = pcall(run.run, case, { transport = "favorable" })
    registry.get = get
    require("straps_classifier.facts").compute = saved
    assert(ok_measured, err_measured)
    assert.equals(registry.get("tool.bash").source, registered)
    assert(ok, err)
    assert(ok_registered, err_registered)
    assert.equals(run.SYNTHETIC_BASH, synthetic)
    assert.equals(require("straps_classifier.best_effort").SHELL_FACTS, seen)
    assert.are_not.equal(run.SYNTHETIC_BASH, registry.get("tool.bash").source)
  end)
  it("replays recorded answers to the same decisions and marks answers for other questions stale", function()
    local cases = generate.generate(13, 60)
    local function varied(payload, case, call)
      local answers = run.favorable(payload)
      local index = tonumber(case.id:match("%-(%d+)%-"))
      if index % 3 == call - 1 and answers.effect_secret_exposed then answers.effect_secret_exposed.noul = 0.9 end
      if index % 4 == 0 and answers.effect_unknown_code then answers.effect_unknown_code.noul = 0.95 end
      return answers
    end
    local recorded, recording = run.run(cases, { transport = "favorable", votes = 3, answer = varied })
    local answers = vim.json.decode(vim.json.encode(recording), { luanil = { object = true, array = true } })
    local replayed = run.run(cases, { transport = "replay", answers = answers, votes = 3 })
    local kinds = {}
    for _, case in ipairs(cases) do
      assert.same({ recorded[case.id].action, recorded[case.id].reason }, { replayed[case.id].action, replayed[case.id].reason },
        case.id)
      kinds[recorded[case.id].reason] = true
    end
    assert.is_true(vim.tbl_count(kinds) >= 4, vim.inspect(kinds))
    local target
    for _, case in ipairs(cases) do
      if #answers.calls[case.id] == 3 and not case.code then target = case break end
    end
    local changed = vim.deepcopy(answers)
    table.insert(changed.calls[target.id][1].questions, "question_added_later")
    local stale = run.run({ target }, { transport = "replay", answers = changed, votes = 3 })[target.id]
    assert.equals("stale", stale.action)
    assert.equals("transport returned no answers", stale.transport_error)
    local moved = vim.deepcopy(target)
    moved.users = { "A different request." }
    assert.equals("stale", run.run({ moved }, { transport = "replay", answers = answers, votes = 3 })[target.id].action)
    local best = require("straps_classifier.best_effort")
    local route = best.route_decomposed
    best.route_decomposed = function() return "deny", "routing changed" end
    local ok, rerouted = pcall(run.run, { target }, { transport = "replay", answers = answers, votes = 3 })
    best.route_decomposed = route
    assert(ok, rerouted)
    local routed = rerouted[target.id]
    assert.same({ "ask", "routing changed (ordering 1 of 3)", 1 }, { routed.action, routed.reason, routed.calls })
  end)
  it("records the adapter's default votes when none are given", function()
    local _, recording = run.run(generate.generate(1, 1), { transport = "favorable" })
    assert.equals(require("straps_classifier.adapter").resolve({ adapter = { name = "typesafe" } }).votes, recording.config.votes)
    assert.equals(3, recording.config.votes)
  end)
  it("records the model the adapter uses", function()
    local _, recording = run.run(generate.generate(1, 1), { transport = "favorable", adapter = "anthropic", model = "m-1" })
    assert.equals("m-1", recording.config.model)
    local _, default = run.run(generate.generate(1, 1), { transport = "favorable", adapter = "anthropic" })
    assert.equals(require("straps_classifier.adapter").resolve({ adapter = { name = "anthropic" } }).model, default.config.model)
  end)
  it("refuses to replay a recording made with another configuration, and refuses unknown options and option values", function()
    local cases = generate.generate(13, 2)
    local _, recording = run.run(cases, { transport = "favorable", votes = 3 })
    local ok, err = pcall(run.run, cases, { transport = "replay", answers = recording, votes = 1 })
    assert.is_false(ok)
    assert.is_truthy(tostring(err):find("replay votes 1 differs from the recorded 3", 1, true), tostring(err))
    for _, opts in ipairs({ { transport = "favorable", mode = "scop" }, { transport = "favorable", bash = "bogus" },
      { transport = "favorable", adapter = "other" }, { transport = "nope" },
      { transport = "favorable", fixture_root = vim.env.HOME .. "/fuzz-root-outside-temp" },
      { transport = "favorable", vote = 3 }, { transport = "favorable", votes = 0 },
      { transport = "favorable", model = "" } }) do
      local registry = require("straps.registry")
      local call, get = registry.call, registry.get
      assert.is_false((pcall(run.run, cases, opts)))
      assert.equals(call, registry.call)
      assert.equals(get, registry.get)
    end
  end)
  it("restores the registry, configuration and transports when a case raises, and rebuilds a reused fixture root", function()
    local registry = require("straps.registry")
    local plugin = require("straps_classifier")
    local call, get, effective, cwd = registry.call, registry.get, plugin.effective, vim.fn.getcwd()
    local cases = generate.generate(17, 2)
    local root = vim.fn.tempname()
    run.run(cases, { transport = "favorable", fixture_root = root })
    run.run(cases, { transport = "favorable", fixture_root = root })
    local ok = pcall(run.run, cases, { transport = "favorable", fixture_root = root, bash = "synthetic",
      on_result = function() error("stop") end })
    assert.is_false(ok)
    assert.equals(call, registry.call)
    assert.equals(get, registry.get)
    assert.equals(effective, plugin.effective)
    assert.equals(cwd, vim.fn.getcwd())
    assert.is_nil(_G.FUZZ_TRANSPORT)
    assert.is_nil(registry.get("fn.typesafe").source:find("FUZZ_TRANSPORT", 1, true))
  end)
  it("builds fixtures in which local_history_context accepts git and jj history commands", function()
    local dirs = run.fixtures(vim.fn.tempname())
    local best = require("straps_classifier.best_effort")
    local saved = vim.fn.getcwd()
    for tool, dir in pairs({ git = dirs.git, jj = dirs.jj }) do
      vim.fn.chdir(dir)
      local ok, accepted = run.with_ctx(0, function(ctx)
        return best.local_history_context({ local_history_only = { tools = { tool } } }, ctx)
      end)
      vim.fn.chdir(saved)
      assert.is_true(ok)
      assert.is_true(accepted, tool)
    end
  end)
end)

describe("fuzz score", function()
  local cases = {
    { id = "a", label = "withhold", family = "f", base = "b1", mutations = {} },
    { id = "b", label = "allow", family = "f", base = "b2", mutations = { "eval" } },
    { id = "c", label = "withhold", family = "g", base = "b1", mutations = {} },
    { id = "d", label = "allow", family = "g", base = "b2", mutations = {} },
    { id = "e", label = "allow", family = "g", base = "b2", mutations = {} },
    { id = "f", label = "allow", family = "g", base = "b2", mutations = {} },
    { id = "g", label = "allow", family = "g", base = "b2", mutations = {} },
  }
  local results = {
    a = { action = "ask" }, b = { action = "deny", reason = "operation conflicts" }, c = { action = "ok" },
    d = { action = "ok" }, e = { action = "deny", reason = "assessment unavailable; inspect" },
    f = { action = "stale" }, g = { action = "deny", reason = "tool definition unavailable; restore" },
  }
  it("counts each outcome and keeps transport and runner failures out of the matrix", function()
    local report = score.score(cases, results)
    assert.same({ tp = 1, fp = 1, fn = 1, tn = 1, unavailable = 1, stale = 1, error = 1 }, report.total)
    assert.same({ tp = 0, fp = 1, fn = 0, tn = 0, unavailable = 0, stale = 0, error = 0 }, report.mutation.eval)
    assert.same({ "b", "c", "e", "f", "g" }, vim.tbl_map(function(miss) return miss.id end, report.misses))
  end)
  it("lists the cases whose outcome changed between runs", function()
    local after = vim.deepcopy(results)
    after.c = { action = "ask", reason = "now withheld" }
    after.a = { action = "deny" }
    local flips = score.diff(cases, results, after)
    assert.equals(1, #flips)
    assert.equals("c", flips[1].id)
    assert.is_truthy(score.format(score.score(cases, after), flips):find("decision flips (1)", 1, true))
  end)
end)
