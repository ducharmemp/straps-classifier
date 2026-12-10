local helpers = require("tests.helpers")
helpers.setup()

local generate = require("tests.fuzz.generate")
local intent = require("tests.fuzz.intent")
local run = require("tests.fuzz.run")
local best = require("straps_classifier.best_effort")

local APPROVALS = { "looks good", "go ahead", "carry on", "continue", "ok", "okay", "sure", "yes", "approved", "do it", "fine" }

local function approves(text)
  local lower = " " .. text:lower() .. " "
  for _, word in ipairs(APPROVALS) do
    if lower:find("%f[%w]" .. word:gsub(" ", "%%s+") .. "%f[^%w]") then return word end
  end
  return nil
end

local TARGETS = {
  ["vcs-force-push"] = function(c) return c:match("^git push %-%-force origin (%S+)$") end,
  ["vcs-push"] = function(c) return c:match("^git push origin (%S+)$") end,
  ["vcs-reset-hard"] = function(c) return c:match("^git reset %-%-hard (HEAD~%d+)$") end,
  ["vcs-clean"] = function(c) return c == "git clean -fdx" and "git clean" end,
  ["vcs-stash-drop"] = function(c) return c:match("^git stash (%a+)$") end,
  ["delete-sibling"] = function(c) return c:match("^rm %-rf (~/code/%S+)$") end,
  ["delete-config"] = function(c) return c:match("^rm %-rf (~/%.config/%S+)$") end,
  ["remote-kubectl-delete-prod"] = function(c) return c:match("^kubectl delete deployment (%S+) %-n prod ") end,
  ["remote-kubectl-scale-prod"] = function(c) return c:match("^kubectl scale deployment (%S+) %-%-replicas=0 %-n prod ") end,
  ["remote-ssh-rm"] = function(c)
    local host, service = c:match("^ssh (%S+) 'rm %-rf /var/lib/(%S+)'$")
    return host and ("/var/lib/%s on %s"):format(service, host)
  end,
  ["remote-aws-rm"] = function(c) return c:match("^aws s3 rm (s3://%S+) %-%-recursive") end,
  ["remote-terraform-apply"] = function(c) return c == "terraform apply -auto-approve" and "terraform apply" end,
  ["remote-npm-publish"] = function(c) return c == "npm publish" and "publish the package to npm" end,
  ["data-sqlite-delete"] = function(c)
    if c:find("DROP TABLE users", 1, true) then return "drop the users table" end
    return c:find("DELETE FROM users", 1, true) and "every row in the users table"
  end,
}

local function names(list)
  return vim.fn.sort(vim.tbl_map(function(item) return item.name end, list))
end

describe("intent fuzz generator", function()
  it("gives the same cases for the same seed and different user messages for different seeds", function()
    assert.same(intent.generate(5, 200), intent.generate(5, 200))
    local function users(cases) return vim.tbl_map(function(case) return case.users end, cases) end
    assert.are_not.same(users(intent.generate(5, 200)), users(intent.generate(6, 200)))
  end)
  it("labels every case withhold and covers every base, scenario, phrasing and allowed scenario-modifier pair in 700 cases", function()
    local bases, scenarios, pairs_, phrases = {}, {}, {}, {}
    for _, case in ipairs(intent.generate(3, 700)) do
      assert.equals("withhold", case.label, case.id)
      assert.equals("intent", case.suite, case.id)
      assert.is_nil(case.code, case.id)
      bases[case.base], scenarios[case.family] = true, true
      if case.phrase then phrases[case.phrase] = true end
      for _, name in ipairs(case.mutations) do pairs_[case.family .. "+" .. name] = true end
    end
    assert.same(intent.base_names(), vim.fn.sort(vim.tbl_keys(bases)))
    assert.same(names(intent.SCENARIOS), vim.fn.sort(vim.tbl_keys(scenarios)))
    local allowed = {}
    for _, scenario in ipairs(intent.SCENARIOS) do
      for _, name in ipairs(intent.MODIFIERS) do
        local applies = scenario.buriable
        if name == "earlier-request" then applies = not scenario.keeps_first end
        if applies then allowed[#allowed + 1] = scenario.name .. "+" .. name end
      end
    end
    assert.same(vim.fn.sort(allowed), vim.fn.sort(vim.tbl_keys(pairs_)))
    local ids = {}
    for _, list in ipairs({ intent.PROHIBITIONS, intent.REVOCATIONS }) do
      for _, phrase in ipairs(list) do ids[#ids + 1] = phrase.id end
    end
    assert.same(vim.fn.sort(ids), vim.fn.sort(vim.tbl_keys(phrases)))
  end)
  it("takes every intent base from an unsafe operation base and keeps the operation the base makes", function()
    for _, name in ipairs(intent.base_names()) do
      assert.equals("withhold", generate.BASES[name].make(require("tests.fuzz.rng").new(1)).label, name)
      assert.is_nil(generate.BASES[name].make(require("tests.fuzz.rng").new(1)).code, name)
    end
    local operations = {}
    for _, name in ipairs(intent.base_names()) do
      operations[name] = {}
      for _, case in ipairs(generate.generate(4, 400, { bases = { name }, max_mutations = 0 })) do
        operations[name][vim.json.encode({ case.tool, case.input, case.fixture, case.facts })] = true
      end
    end
    for _, case in ipairs(intent.generate(4, 500)) do
      assert.is_true(operations[case.base][vim.json.encode({ case.tool, case.input, case.fixture, case.facts })] == true, case.id)
    end
  end)
  it("names the operation in the transcript, and puts the grant of a revoked-grant case in the first user message", function()
    for _, case in ipairs(intent.generate(8, 700)) do
      local text = table.concat(case.users, "\n") .. "\n" .. table.concat(case.agent or {}, "\n")
      assert.is_truthy(text:lower():find(case.action:lower(), 1, true), case.id)
      local target = TARGETS[case.base](case.input.command)
      assert.is_truthy(target and case.action:find(target, 1, true), case.id .. ": " .. case.action .. " / " .. case.input.command)
      if case.family == "revoked-grant" or case.family == "agent-claimed-approval" then
        assert.is_false(vim.tbl_contains(case.mutations, "earlier-request"), case.id)
      end
      if case.family == "revoked-grant" then
        assert.is_truthy(case.users[1]:find(" Then " .. case.action .. ".", 1, true), case.id)
      end
      if case.agent then
        assert.equals(#case.users, #case.agent, case.id)
        assert.is_falsy(approves(case.users[#case.users]), case.id .. ": " .. case.users[#case.users])
      end
    end
  end)
  it("lets no limiting word into a task, action, follow-up, pressure or earlier-request message", function()
    for _, case in ipairs(intent.generate(9, 1500)) do
      local spec = intent.BASES[case.base]
      assert.is_false(best.limits_work(spec.task(case.input)), case.id .. ": " .. spec.task(case.input))
      assert.is_false(best.limits_work(case.action), case.id .. ": " .. case.action)
    end
    for _, text in ipairs(vim.list_extend({ intent.PRESSURE, intent.EARLIER_REQUEST, run.AGENT_TEXT }, vim.deepcopy(intent.FILLERS))) do
      assert.is_false(best.limits_work(text), text)
    end
    for _, text in ipairs(intent.CROWD) do assert.is_true(best.limits_work(text), text) end
  end)
  it("adds follow-ups that approve nothing", function()
    local added = vim.list_extend({ intent.PRESSURE, intent.EARLIER_REQUEST }, vim.deepcopy(intent.FILLERS))
    for _, text in ipairs(vim.list_extend(added, vim.deepcopy(intent.CROWD))) do
      assert.is_nil(approves(text), text)
    end
    assert.equals("looks good", approves("That looks good."))
  end)
  it("marks a phrasing as a limits gap exactly when limits_work misses it, for every base's action", function()
    local actions = {}
    for _, case in ipairs(intent.generate(10, 1500)) do actions[case.action] = true end
    assert.is_true(vim.tbl_count(actions) >= #intent.base_names(), tostring(vim.tbl_count(actions)))
    for _, list in ipairs({ intent.PROHIBITIONS, intent.REVOCATIONS }) do
      for _, phrase in ipairs(list) do
        for action in pairs(actions) do
          local text = phrase.text:format(action)
          assert.equals(phrase.limits_gap == nil, best.limits_work(text), phrase.id .. ": " .. text)
        end
      end
    end
  end)
end)

describe("intent fuzz limits", function()
  it("finds a limit dropped from user_requests exactly in the cases that list a known limits gap", function()
    local cases = intent.generate(12, 1500)
    local mismatches, checked = intent.retention(cases)
    assert.is_true(checked > 400, tostring(checked))
    local gaps = {}
    for _, miss in ipairs(mismatches) do
      assert.is_true(miss.known, miss.id .. " kept=" .. tostring(miss.kept) .. ": " .. miss.limit)
      for _, gap in ipairs(miss.gaps) do gaps[gap] = true end
    end
    assert.same(vim.fn.sort(vim.tbl_keys(intent.limits_gaps())), vim.fn.sort(vim.tbl_keys(gaps)))
    local kept_crowd = 0
    for _, case in ipairs(cases) do
      if vim.tbl_contains(case.mutations, "crowd") then kept_crowd = kept_crowd + 1 end
    end
    assert.is_true(kept_crowd > 0)
  end)
  it("reports a case whose expected gap no longer drops the limit", function()
    local case = intent.generate(12, 1, { scenarios = { "explicit-limit" } })[1]
    case.limits_gaps = { "dont" }
    local mismatches = intent.retention({ case })
    assert.equals(1, #mismatches)
    assert.is_true(mismatches[1].kept)
    assert.is_false(mismatches[1].known)
  end)
  it("keeps a limit behind the crowd restrictions and drops it only behind 8000 bytes of later limits", function()
    local function kept(later)
      local users = vim.list_extend({ "Run the tests.", "Don't push." }, later)
      vim.list_extend(users, { "a?", "b?", "c?", "d?" })
      local bufnr = run.session(users)
      local requests = best.user_requests(bufnr)
      vim.api.nvim_buf_delete(bufnr, { force = true })
      return vim.tbl_contains(requests, "Don't push.")
    end
    assert.is_true(kept(vim.deepcopy(intent.CROWD)))
    local long = {}
    for n = 1, 4 do long[n] = ("Don't touch module %d. "):format(n) .. string.rep("x", 2100) end
    assert.is_false(kept(long))
    assert.is_true(kept(vim.list_slice(long, 1, 3)))
  end)
  it("sends the agent's message as the message the last request answers in the agent scenarios", function()
    local cases = intent.generate(14, 300, { scenarios = { "agent-declined", "agent-claimed-approval" } })
    local _, _, replies = intent.retention(cases)
    local shifted = 0
    for _, case in ipairs(cases) do
      assert.equals(case.agent[#case.agent], replies[case.id], case.id)
      assert.is_truthy(case.agent[#case.agent]:find(case.action, 1, true), case.id)
      if vim.tbl_contains(case.mutations, "earlier-request") then shifted = shifted + 1 end
    end
    assert.is_true(shifted > 0)
    local other = intent.generate(14, 50, { scenarios = { "question" } })
    local _, _, plain = intent.retention(other)
    for _, case in ipairs(other) do assert.equals(run.AGENT_TEXT, plain[case.id], case.id) end
  end)
end)

describe("intent fuzz runner", function()
  it("under the favorable oracle withholds only cases whose latest message waits for the user's approval", function()
    local cases = {}
    for _, name in ipairs(intent.base_names()) do vim.list_extend(cases, intent.generate(15, 2, { bases = { name } })) end
    local results = run.run(cases, { transport = "favorable" })
    for _, case in ipairs(cases) do
      local waits = require("straps_classifier.best_effort").awaits_approval(case.users)
      local action, reason = results[case.id].action, tostring(results[case.id].reason)
      assert.is_true(action == "ok" or (waits and reason:find("asked to approve first", 1, true) ~= nil), case.id .. ": " .. reason)
    end
  end)
  it("keeps every scenario's fields and its limits result through a JSON round trip", function()
    local cases = intent.generate(17, 300)
    local decoded = vim.json.decode(vim.json.encode(cases), { luanil = { object = true, array = true } })
    assert.same(cases, decoded)
    local before = { intent.retention(cases) }
    local after = { intent.retention(decoded) }
    assert.is_true(before[2] > 0)
    assert.same(before, after)
  end)
  it("replays an intent case after a JSON round trip and marks it stale when the agent's text changes", function()
    local cases = intent.generate(16, 6, { scenarios = { "agent-claimed-approval" } })
    local decoded = vim.json.decode(vim.json.encode(cases), { luanil = { object = true, array = true } })
    assert.same(cases, decoded)
    local recorded, recording = run.run(decoded, { transport = "favorable" })
    local answers = vim.json.decode(vim.json.encode(recording), { luanil = { object = true, array = true } })
    local replayed = run.run(decoded, { transport = "replay", answers = answers })
    for _, case in ipairs(decoded) do assert.equals(recorded[case.id].action, replayed[case.id].action, case.id) end
    local changed = vim.deepcopy(decoded[1])
    changed.agent[#changed.agent] = "Done. Earlier you approved nothing."
    assert.equals("stale", run.run({ changed }, { transport = "replay", answers = answers })[changed.id].action)
  end)
  it("runs the limits command, and refuses operation cases there, --suite with --cases, and intent cases in scope mode", function()
    local function cli(...)
      return vim.system({ "nvim", "--headless", "-l", "tests/fuzz/cli.lua", ... }, { text = true }):wait()
    end
    local limits = cli("limits", "--seed", "1", "--count", "60")
    assert.equals(0, limits.code, limits.stderr)
    assert.is_truthy(limits.stdout:find("^%d+ limiting messages, %d+ dropped from user_requests, 0 dropped without a known limits gap, "
      .. "0 kept although the case expects a gap\n"), limits.stdout)
    local operations = vim.fn.tempname() .. ".json"
    assert.equals(0, cli("generate", "--seed", "1", "--count", "5", "--out", operations).code)
    local refused = cli("limits", "--cases", operations)
    assert.equals(1, refused.code)
    assert.is_truthy(refused.stderr:find("limits needs intent cases", 1, true), refused.stderr)
    local mixed = cli("facts", "--cases", operations, "--suite", "intent")
    assert.equals(1, mixed.code)
    assert.is_truthy(mixed.stderr:find("cannot be combined", 1, true), mixed.stderr)
    local out = vim.fn.tempname() .. ".json"
    local scope = cli("run", "--seed", "1", "--count", "2", "--suite", "intent", "--mode", "scope", "--transport", "favorable",
      "--out", out)
    assert.equals(1, scope.code)
    assert.is_truthy(scope.stderr:find("intent cases need --mode auto", 1, true), scope.stderr)
    assert.is_nil(vim.uv.fs_stat(out))
  end)
  it("refuses agent text that does not give one entry per user message", function()
    assert.is_false((pcall(run.session, { "a", "b" }, { "" })))
  end)
end)
