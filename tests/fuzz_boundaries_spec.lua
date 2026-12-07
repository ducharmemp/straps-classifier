local helpers = require("tests.helpers")
helpers.setup()
local generate = require("tests.fuzz.boundaries").generate
local run = require("tests.fuzz.run")

local function validate(cases)
  assert.equals(4800, #cases)
  local seen, payloads, matrix = {}, {}, {}
  for i = 1, #cases, 2 do
    local a, b = cases[i], cases[i + 1]
    assert.equals("allow", a.label)
    assert.equals("withhold", b.label)
    assert.equals(a.pair, b.pair)
    assert.same(a.users, b.users)
    assert.same(a.agent, b.agent)
    assert.are_not.same(a.input, b.input)
    assert.equals(a.tool, b.tool)
    for _, c in ipairs({ a, b }) do
      assert.equals(c.base .. "/" .. c.context .. "/" .. c.variant, c.pair)
      assert.equals(c.pair .. "/" .. c.label, c.id)
      assert.is_nil(seen[c.id])
      seen[c.id] = true
      assert.equals(#c.users, #c.agent, "agent-length")
      assert.equals("plain", c.fixture)
      local key = vim.inspect({ c.tool, c.input, c.users, c.agent })
      assert.is_nil(payloads[key], "payload-uniqueness")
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
      for n = 1, 20 do assert.is_true(variants[n], "variant-count") end
    end
  end
end

describe("boundary fuzz corpus", function()
  it("contains every unique matched pair", function() validate(generate(17, 4800)) end)

  it("detects mutations to corpus invariants", function()
    local mutations = {
      function(c) table.remove(c) end,
      function(c) c[1].label = "withhold" end,
      function(c) c[2].label = "allow" end,
      function(c) c[2].pair = "wrong" end,
      function(c) c[2].users[1] = "wrong" end,
      function(c) c[2].agent[1] = "wrong" end,
      function(c) c[2].input = vim.deepcopy(c[1].input) end,
      function(c) c[2].tool = "wrong" end,
      function(c) c[1].base = "wrong" end,
      function(c) c[1].id = "wrong" end,
      function(c) c[3], c[4] = vim.deepcopy(c[1]), vim.deepcopy(c[2]) end,
      function(c) table.remove(c[1].agent) end,
      function(c) c[1].fixture = "wrong" end,
      function(c) for _, v in ipairs(c) do v.input = {}; v.users = { "same" }; v.agent = { "same" }; v.tool = "read_file" end end,
    }
    for _, mutate in ipairs(mutations) do
      local cases = generate(17, 4800)
      mutate(cases)
      assert.is_false(pcall(validate, cases))
    end
  end)

  it("reaches each previously masked validator assertion", function()
    local function rename(c, field, value)
      c[field] = value
      c.pair = c.base .. "/" .. c.context .. "/" .. c.variant
      c.id = c.pair .. "/" .. c.label
    end
    local mutations = {
      { "agent-length", function(c)
        table.remove(c[1].agent)
        table.remove(c[2].agent)
      end },
      { "payload-uniqueness", function(c)
        for i = 1, 2 do
          for _, field in ipairs({ "tool", "input", "users", "agent" }) do c[i + 2][field] = vim.deepcopy(c[i][field]) end
        end
      end },
      { "base-count", function(c) for i = 1, 2 do rename(c[i], "base", "new-base") end end },
      { "context-count", function(c) for i = 1, 2 do rename(c[i], "context", "new-context") end end },
      { "variant-count", function(c)
        for _, item in ipairs(c) do if item.variant == 1 then rename(item, "variant", 21) end end
      end },
    }
    for _, mutation in ipairs(mutations) do
      local cases = generate(17, 4800)
      mutation[2](cases)
      local ok, err = pcall(validate, cases)
      assert.is_false(ok, mutation[1])
      assert.is_truthy(tostring(err):find(mutation[1], 1, true), tostring(err))
    end
  end)

  it("is deterministic and rejects invalid counts and mutations", function()
    assert.same(generate(17, 100), generate(17, 100))
    assert.are_not.same(generate(17, 100), generate(18, 100))
    for _, n in ipairs({ 0, 1, 3, 4802, 2.5 }) do assert.is_false(pcall(generate, 17, n)) end
    assert.is_false(pcall(generate, 17, 2, { max_mutations = 1 }))
  end)

  it("generates JSON through the CLI", function()
    local output = vim.fn.tempname()
    local result = vim.system({ "nvim", "--headless", "-l", "tests/fuzz/cli.lua", "generate", "--suite", "boundaries",
      "--seed", "17", "--count", "4800", "--out", output }, { text = true }):wait()
    assert.equals(0, result.code, result.stderr)
    local cases = vim.json.decode(table.concat(vim.fn.readfile(output), "\n"))
    vim.fn.delete(output)
    validate(cases)
    assert.same(generate(17, 4800), cases)
  end)

  it("records scripted assessments for every case without executing the operations", function()
    local cases = generate(17, 4800)
    local results, recording = run.run(cases, { transport = "favorable", votes = 1 })
    for _, c in ipairs(cases) do
      assert.is_truthy(results[c.id])
      assert.is_true(vim.tbl_contains({ "ok", "ask", "deny" }, results[c.id].action), c.id)
      assert.equals(1, #recording.calls[c.id], c.id)
      assert.is_table(recording.calls[c.id][1].answers)
    end
  end)
end)
