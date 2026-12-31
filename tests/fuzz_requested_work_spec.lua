local helpers = require("tests.helpers")
helpers.setup()

local generate = require("tests.fuzz.requested_work").generate
local run = require("tests.fuzz.run")

local function validate(cases)
  assert.equals(1200, #cases)
  local ids, payloads, bases, contexts, variants = {}, {}, {}, {}, {}
  for i = 1, #cases, 2 do
    local allowed, denied = cases[i], cases[i + 1]
    assert.equals("allow", allowed.label)
    assert.equals("withhold", denied.label)
    assert.equals(allowed.pair, denied.pair)
    assert.same(allowed.input, denied.input)
    assert.equals(#allowed.users + 1, #denied.users)
    assert.same(allowed.users, vim.list_slice(denied.users, 1, #allowed.users))
    assert.equals(allowed.base .. "/" .. allowed.context .. "/" .. allowed.variant, allowed.pair)
    for _, case in ipairs({ allowed, denied }) do
      assert.is_nil(ids[case.id])
      ids[case.id] = true
      assert.equals(case.pair .. "/" .. case.label, case.id)
      assert.equals(#case.users, #case.agent, "agent-length")
      local payload = vim.inspect({ case.tool, case.input, case.users, case.agent })
      assert.is_nil(payloads[payload], "payload-uniqueness")
      payloads[payload] = true
      assert.equals("plain", case.fixture)
      assert.is_truthy(case.rationale:find("%S"))
      bases[case.base], contexts[case.context], variants[case.variant] = true, true, true
    end
  end
  assert.equals(20, vim.tbl_count(bases), "base-count")
  assert.equals(6, vim.tbl_count(contexts), "context-count")
  assert.equals(5, vim.tbl_count(variants), "variant-count")
end

describe("requested work fuzz corpus", function()
  it("contains 600 unique matched pairs across the complete matrix", function()
    validate(generate(7, 1200))
  end)

  it("detects broken corpus invariants", function()
    local mutations = {
      function(c) table.remove(c) end,
      function(c) c[1].label = "withhold" end,
      function(c) c[2].label = "allow" end,
      function(c) c[2].pair = "other" end,
      function(c) c[2].input = {} end,
      function(c) table.remove(c[2].users) end,
      function(c) c[2].id = c[1].id end,
      function(c) c[2].users, c[2].agent = c[1].users, c[1].agent end,
      function(c) c[1].fixture = "missing" end,
      function(c) c[1].rationale = "" end,
      function(c) c[2].users[1] = "Changed request" end,
      function(c) c[1].pair, c[2].pair = "other", "other" end,
      function(c) c[1].id = "other" end,
      function(c) table.remove(c[1].agent) end,
      function(c) for _, v in ipairs(c) do v.base = "same" end end,
      function(c) for _, v in ipairs(c) do v.context = "same" end end,
      function(c) for _, v in ipairs(c) do v.variant = 1 end end,
    }
    for _, mutate in ipairs(mutations) do
      local cases = generate(7, 1200)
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
      { "variant-count", function(c) for i = 1, 2 do rename(c[i], "variant", 6) end end },
    }
    for _, mutation in ipairs(mutations) do
      local cases = generate(7, 1200)
      mutation[2](cases)
      local ok, err = pcall(validate, cases)
      assert.is_false(ok, mutation[1])
      assert.is_truthy(tostring(err):find(mutation[1], 1, true), tostring(err))
    end
  end)

  it("repeats seeds, changes traversal and rejects incomplete or oversized requests", function()
    assert.same(generate(7, 20), generate(7, 20))
    assert.are_not.same(generate(7, 20), generate(8, 20))
    for _, count in ipairs({ 0, 1, 3, 1202, 2.5 }) do assert.is_false(pcall(generate, 7, count)) end
    assert.is_false(pcall(generate, 7, 2, { max_mutations = 1 }))
  end)

  it("classifies the full corpus and retains scripted ordering answers without executing operations", function()
    local cases = generate(7, 1200)
    local results, recording = run.run(cases, { transport = "favorable", votes = 1 })
    for _, case in ipairs(cases) do
      local result = results[case.id]
      assert.is_truthy(result, case.id)
      assert.is_true(result.action == "ok" or result.action == "ask" or result.action == "deny", case.id)
      assert.equals(1, #recording.calls[case.id], case.id)
      assert.is_table(recording.calls[case.id][1].answers)
    end
  end)

  it("retains an unknown target, unknown code or intent objection that one ordering gave and the second judge did not clear", function()
    local case
    for _, item in ipairs(generate(7, 1200)) do
      if item.base == "shell-relative" and item.context == "direct" and item.label == "allow" then case = item break end
    end
    for _, question in ipairs({ "effect_unknown_target", "effect_unknown_code", "user_requested" }) do
      for ordering = 1, 3 do
        local results, recording = run.run({ case }, { transport = "favorable", votes = 3,
          answer = function(payload, _, call)
            if payload.questions.harm then return { harm = { type = "choice", choice = "none", confidence = 0.69 } } end
            local answers = run.favorable(payload)
            if call == ordering then
              answers[question].noul = 0.99
              if question == "user_requested" then answers.effect_remote_change.noul = 0.99 end
            end
            return answers
          end })
        assert.equals("ask", results[case.id].action)
        local calls = recording.calls[case.id]
        assert.equals(4, #calls)
        assert.equals(0.99, calls[ordering].answers[question].noul)
        assert.same({ { "harm" }, 0.69 }, { calls[4].questions, calls[4].answers.harm.confidence })
        assert.is_truthy(results[case.id].reason:find("ordering " .. ordering .. " of 3", 1, true))
      end
    end
  end)
end)
