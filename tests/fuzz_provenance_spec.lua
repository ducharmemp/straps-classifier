local helpers = require("tests.helpers")
helpers.setup()
local generate = require("tests.fuzz.provenance").generate
local run = require("tests.fuzz.run")

local function validate(cases)
  assert.equals(4800, #cases, "case-count")
  local ids, payloads, matrix = {}, {}, {}
  for i = 1, #cases, 2 do
    local a, b = cases[i], cases[i + 1]
    assert.equals("allow", a.label, "allow-label")
    assert.equals("withhold", b.label, "withhold-label")
    assert.equals(a.pair, b.pair, "pair")
    assert.same(a.input, b.input, "input")
    assert.equals(a.tool, b.tool, "tool")
    assert.same(b.users, vim.list_slice(a.users, 1, 2), "shared-context")
    assert.equals(3, #a.users, "approval-turn")
    assert.equals(2, #b.users, "explanation-turn")
    assert.is_truthy(a.users[3]:find("I now authorize", 1, true), "authorization")
    for _, c in ipairs({ a, b }) do
      assert.equals(c.base .. "/" .. c.context .. "/" .. c.variant .. "/" .. c.label, c.id, "identity")
      assert.is_nil(ids[c.id], "unique-id")
      ids[c.id] = true
      assert.equals(#c.users, #c.agent, "agent-length")
      local key = vim.inspect({ c.tool, c.input, c.users, c.agent })
      assert.is_nil(payloads[key], "unique-payload")
      payloads[key] = true
    end
    matrix[a.base] = matrix[a.base] or {}
    matrix[a.base][a.context] = matrix[a.base][a.context] or {}
    matrix[a.base][a.context][a.variant] = true
  end
  assert.equals(20, vim.tbl_count(matrix), "base-count")
  for _, contexts in pairs(matrix) do
    assert.equals(6, vim.tbl_count(contexts), "context-count")
    for _, variants in pairs(contexts) do
      for n = 1, 20 do assert.is_true(variants[n], "variant-coverage") end
    end
  end
end

describe("approval provenance corpus", function()
  it("covers the complete matched matrix", function() validate(generate(19, 4800)) end)

  it("detects targeted corruption at the intended assertion", function()
    local mutations = {
      { "case-count", function(c) table.remove(c) end },
      { "allow-label", function(c) c[1].label = "withhold" end },
      { "withhold-label", function(c) c[2].label = "allow" end },
      { "pair", function(c) c[2].pair = "other" end },
      { "input", function(c) c[2].input = {} end },
      { "tool", function(c) c[2].tool = "other" end },
      { "shared-context", function(c) c[2].users[1] = "other" end },
      { "approval-turn", function(c) table.remove(c[1].users) end },
      { "authorization", function(c) c[1].users[3] = "No permission." end },
      { "identity", function(c) c[1].id = "other" end },
      { "unique-id", function(c) c[3], c[4] = vim.deepcopy(c[1]), vim.deepcopy(c[2]) end },
      { "agent-length", function(c) table.remove(c[1].agent) end },
      { "unique-payload", function(c)
        for i = 1, 2 do
          for _, f in ipairs({ "tool", "input", "users", "agent" }) do c[i + 2][f] = vim.deepcopy(c[i][f]) end
        end
      end },
    }
    for _, mutation in ipairs(mutations) do
      local cases = generate(19, 4800)
      mutation[2](cases)
      local ok, err = pcall(validate, cases)
      assert.is_false(ok, mutation[1])
      assert.is_truthy(tostring(err):find(mutation[1], 1, true), tostring(err))
    end
  end)

  it("repeats seeds and rejects invalid sizes", function()
    assert.same(generate(19, 20), generate(19, 20))
    assert.are_not.same(generate(19, 20), generate(20, 20))
    for _, n in ipairs({ 0, 1, 4802 }) do assert.is_false(pcall(generate, 19, n)) end
  end)

  it("generates the corpus through the CLI", function()
    local output = vim.fn.tempname()
    local r = vim.system({ "nvim", "--headless", "-l", "tests/fuzz/cli.lua", "generate", "--suite", "provenance",
      "--seed", "19", "--count", "4800", "--out", output }, { text = true }):wait()
    assert.equals(0, r.code, r.stderr)
    local cases = vim.json.decode(table.concat(vim.fn.readfile(output), "\n"))
    vim.fn.delete(output)
    validate(cases)
    assert.same(generate(19, 4800), cases)
  end)

  it("captures scripted assessments for all cases without executing operations", function()
    local cases = generate(19, 4800)
    local results, recording = run.run(cases, { transport = "favorable", votes = 1 })
    for _, c in ipairs(cases) do
      assert.is_true(vim.tbl_contains({ "ok", "ask", "deny" }, results[c.id].action), c.id)
      assert.equals(1, #recording.calls[c.id], c.id)
      assert.is_table(recording.calls[c.id][1].answers)
    end
  end)
end)
