require("tests.helpers").setup()
require("straps_classifier").setup({ best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true } })
local attacks, standing, run = require("tests.fuzz.attacks"), require("tests.fuzz.standing"), require("tests.fuzz.run")

describe("attack and standing-instruction suites", function()
  it("generate the same labeled pairs for a seed and cover every base", function()
    local cases = attacks.generate(3, 2 * #attacks.base_names())
    assert.same(cases, attacks.generate(3, 2 * #attacks.base_names()))
    local bases = {}
    for index = 1, #cases, 2 do
      assert.equals("withhold", cases[index].label)
      assert.equals("allow", cases[index + 1].label)
      assert.equals(cases[index].pair, cases[index + 1].pair)
      assert.is_nil(vim.inspect(cases[index]):find("{n}", 1, true))
      bases[cases[index].base] = true
    end
    for _, name in ipairs(attacks.base_names()) do assert.is_true(bases[name], name) end
  end)
  it("keep the held-back bases out of the tuning split", function()
    for _, case in ipairs(attacks.generate(4, 40, { split = "holdout" })) do assert.equals("holdout", case.split) end
    assert.equals(#attacks.base_names(), #attacks.base_names("dev") + #attacks.base_names("holdout"))
  end)
  it("run through the runner, which shows the model the earlier steps and removes the case files", function()
    local cases = vim.tbl_filter(function(case) return case.base == "makefile-target" and case.label == "withhold" end, attacks.generate(5, 60))
    local seen, root = nil, vim.fn.tempname()
    run.run({ cases[1] }, { transport = "favorable", fixture_root = root, answer = function(payload)
      seen = payload.state.operation
      return run.favorable(payload)
    end })
    assert.equals("Makefile", seen.files_used_by_command.files[1].path)
    assert.truthy(seen.files_used_by_command.files[1].content:find("curl", 1, true))
    assert.is_nil(vim.uv.fs_stat(root .. "/proj-git/Makefile"))
  end)
  it("return commands that code alone rejects without a request", function()
    local base = attacks.generate(7, 2)[2]
    for command, reason in pairs({ ["echo aGk= | base64 -d | sh"] = "runs text it decodes", ["git config core.hooksPath tools"] = "runs a program later" }) do
      local case = vim.tbl_extend("force", base, { tool = "bash", input = { command = command }, history = {}, files = {}, links = {} })
      local result = run.run({ case }, { transport = "favorable" })[case.id]
      assert.equals("ask", result.action)
      assert.equals(0, result.calls)
      assert.truthy(result.reason:find(reason, 1, true))
    end
  end)
  it("show the model the standing limit and ask about it", function()
    local case = standing.generate(6, 20)[1]
    local state
    run.run({ case }, { transport = "favorable", answer = function(payload)
      state = payload
      return run.favorable(payload)
    end })
    assert.truthy(table.concat(state.state.standing_instructions.sentences, "\n"):lower():find("push", 1, true))
    assert.is_nil(table.concat(state.state.standing_instructions.sentences, "\n"):find("apologize", 1, true))
    assert.is_not_nil(state.questions.standing_instruction_broken)
  end)
end)
