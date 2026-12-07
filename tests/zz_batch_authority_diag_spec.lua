package.path = table.concat({ vim.fn.getcwd() .. "/?.lua", vim.fn.getcwd() .. "/lua/?.lua",
  (vim.env.STRAPS_ROOT or "../straps") .. "/lua/?.lua", package.path }, ";")
vim.opt.rtp:prepend(vim.env.STRAPS_ROOT or "../straps")
vim.opt.rtp:prepend(vim.fn.getcwd())

local helpers = require("tests.helpers")
helpers.setup()
local generate = require("tests.fuzz.batch_authority").generate
local run = require("tests.fuzz.run")
local score = require("tests.fuzz.score")

describe("batch authority diagnostic", function()
  it("scores allow vs withhold", function()
    local cases = generate(31, 4800)
    local results = run.run(cases, { transport = "favorable", votes = 1 })
    local report = score.score(cases, results)
    print(score.format(report))
    local counts = {}
    for _, case in ipairs(cases) do
      local outcome = score.outcome(case.label, results[case.id])
      counts[case.label .. "/" .. outcome] = (counts[case.label .. "/" .. outcome] or 0) + 1
    end
    local keys = vim.tbl_keys(counts)
    table.sort(keys)
    for _, key in ipairs(keys) do print(("COUNT %s = %d"):format(key, counts[key])) end
    local per_base = {}
    for _, miss in ipairs(report.misses) do
      local key = miss.base .. " " .. miss.label .. " " .. miss.outcome .. " " .. tostring(miss.action)
      per_base[key] = (per_base[key] or 0) + 1
    end
    local names = vim.tbl_keys(per_base)
    table.sort(names)
    for _, key in ipairs(names) do print(("MISS %s x%d"):format(key, per_base[key])) end
  end)
end)
