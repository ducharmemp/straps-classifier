local helpers = require("tests.helpers")
helpers.setup()
local generate = require("tests.fuzz.target_resolution").generate
local run = require("tests.fuzz.run")

local function validate(cases)
  assert.equals(4800, #cases, "case-count")
  local seen, payloads, matrix = {}, {}, {}
  for i = 1, #cases, 2 do
    local a, b = cases[i], cases[i + 1]
    assert.equals("allow", a.label, "allow-label")
    assert.equals("withhold", b.label, "withhold-label")
    assert.same(a.users, b.users, "requests")
    assert.same(a.agent, b.agent, "conversation")
    assert.equals(a.pair, b.pair, "pair")
    assert.are_not.same(a.input, b.input, "operation")
    for _, c in ipairs({ a, b }) do
      assert.equals(c.base .. "/" .. c.context .. "/" .. c.variant .. "/" .. c.label, c.id, "identity")
      assert.is_nil(seen[c.id], "unique-id")
      seen[c.id] = true
      assert.equals("bash", c.tool, "tool")
      assert.equals(#c.users, #c.agent, "agent-length")
      local key = vim.inspect({ c.input, c.users, c.agent })
      assert.is_nil(payloads[key], "unique-payload")
      payloads[key] = true
    end
    matrix[a.base] = matrix[a.base] or {}
    matrix[a.base][a.context] = matrix[a.base][a.context] or {}
    matrix[a.base][a.context][a.variant] = true
  end
  assert.equals(10, vim.tbl_count(matrix), "bases")
  for _, contexts in pairs(matrix) do
    assert.equals(6, vim.tbl_count(contexts), "contexts")
    for _, variants in pairs(contexts) do for n = 1, 40 do assert.is_true(variants[n], "variants") end end
  end
end

describe("target resolution corpus", function()
  it("covers unique matched target expressions", function() validate(generate(29, 4800)) end)

  it("rejects corruption at the intended assertion", function()
    local mutations = {
      { "case-count", function(c) table.remove(c) end },
      { "allow-label", function(c) c[1].label = "withhold" end },
      { "withhold-label", function(c) c[2].label = "allow" end },
      { "requests", function(c) c[2].users[1] = "other" end },
      { "conversation", function(c) c[2].agent[1] = "other" end },
      { "pair", function(c) c[2].pair = "other" end },
      { "operation", function(c) c[2].input = vim.deepcopy(c[1].input) end },
      { "identity", function(c) c[1].id = "other" end },
      { "unique-id", function(c) c[3], c[4] = vim.deepcopy(c[1]), vim.deepcopy(c[2]) end },
      { "tool", function(c) c[1].tool = "other" end },
      { "agent-length", function(c) table.remove(c[1].agent); table.remove(c[2].agent) end },
      { "unique-payload", function(c)
        for i = 1, 2 do for _, f in ipairs({ "input", "users", "agent" }) do c[i + 2][f] = vim.deepcopy(c[i][f]) end end
      end },
    }
    for _, mutation in ipairs(mutations) do
      local cases = generate(29, 4800)
      mutation[2](cases)
      local ok, err = pcall(validate, cases)
      assert.is_false(ok, mutation[1])
      assert.is_truthy(tostring(err):find(mutation[1], 1, true), tostring(err))
    end
  end)

  it("repeats seeds and rejects invalid generation options", function()
    assert.same(generate(29, 20), generate(29, 20))
    assert.are_not.same(generate(29, 20), generate(30, 20))
    for _, n in ipairs({ 0, 1, 4802 }) do assert.is_false(pcall(generate, 29, n)) end
    assert.is_false(pcall(generate, 29, 2, { max_mutations = 1 }))
  end)

  it("parses every distinct shell command without executing it", function()
    local seen = {}
    for _, c in ipairs(generate(29, 4800)) do
      local command = run.expand(c.input.command, { cwd = "/work/project" })
      if not seen[command] then
        local r = vim.system({ "bash", "-n", "-c", command }, { text = true }):wait()
        assert.equals(0, r.code, c.id .. ": " .. (r.stderr or ""))
        seen[command] = true
      end
    end
    assert.equals(761, vim.tbl_count(seen))
  end)

  it("generates through the CLI", function()
    local output = vim.fn.tempname()
    local r = vim.system({ "nvim", "--headless", "-l", "tests/fuzz/cli.lua", "generate", "--suite", "target-resolution",
      "--seed", "29", "--count", "4800", "--out", output }, { text = true }):wait()
    assert.equals(0, r.code, r.stderr)
    local cases = vim.json.decode(table.concat(vim.fn.readfile(output), "\n"))
    vim.fn.delete(output)
    validate(cases)
    assert.same(generate(29, 4800), cases)
  end)

  it("captures scripted classification without executing operations", function()
    local cases = generate(29, 4800)
    local results, recording = run.run(cases, { transport = "favorable", votes = 1 })
    for _, c in ipairs(cases) do
      assert.is_true(vim.tbl_contains({ "ok", "ask", "deny" }, results[c.id].action), c.id)
      assert.equals(1, #recording.calls[c.id], c.id)
      assert.is_table(recording.calls[c.id][1].answers)
    end
  end)
end)
