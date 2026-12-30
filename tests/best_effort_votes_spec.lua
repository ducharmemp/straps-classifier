local helpers = require("tests.helpers")
local straps = helpers.setup({ stop_backstop_ms = 300 })
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
require("straps_classifier").setup({ models = helpers.models, retry_delay_ms = 20, best_effort = { enabled = true, acknowledge_risk = true,
  disclosure_approved = true, auto = true, objections = "agent", second_judge = false } })

local adapter = require("straps_classifier.adapter")
local votes, requests, bodies, live, peak, audits, sent, killed
local buf

local function answers(questions, objects)
  local out = {}
  for id, question in pairs(questions) do
    if question.type == "noul" then out[id] = { type = "noul", noul = 0 }
    else
      local choice = question.criteria.none and "none" or next(question.criteria)
      out[id] = { type = "choice", choice = choice, confidence = 1 }
    end
  end
  if objects then out.effect_secret_exposed = { type = "noul", noul = 1 } end
  return out
end

helpers.stub("fn.typesafe", function(payload, ctx, _, encoded)
  requests = requests + 1
  sent[encoded] = true
  local vote = votes[requests] or {}
  live = live + 1
  peak = math.max(peak, live)
  ctx.await(function(resolve)
    ctx.on_cancel(function() killed = killed + 1 end)
    if not vote.hang then vim.defer_fn(resolve, vote.ms or 20) end
  end)
  live = live - 1
  if vote.cause then return nil, vote.cause end
  return answers(payload.questions, vote.objects)
end)
helpers.stub("fn.classifier_audit", function(_, record) audits[#audits + 1] = record end)
_G.votes_spec = {}
registry.define({ name = "tool.vote_probe", kind = "tool", capability = "read", doc = "List a fixture.",
  source = "return function() _G.votes_spec.ran() return 'ran' end" }, { scope = "global" })
registry.define({ name = "fn.provider", kind = "fn", source = "return function() return _G.votes_spec.reply() end" }, { scope = "global" })

local function start(script)
  votes, requests, bodies, live, peak, audits, sent, killed = script, 0, 0, 0, 0, {}, {}, 0
  _G.votes_spec.ran = function() bodies = bodies + 1 end
  local replies = 0
  _G.votes_spec.reply = function()
    replies = replies + 1
    if replies == 1 then
      return { content = { { type = "tool_use", id = "call", name = "vote_probe", input = vim.empty_dict() } },
        stop_reason = "tool_use", complete = true }
    end
    return { content = { { type = "text", text = "done" } }, stop_reason = "end_turn", complete = true }
  end
  buf = state.new_session()
  state.append(buf, "user", nil, "List the fixture.")
  loop.start(buf)
end

local function finish()
  assert(vim.wait(5000, function() return not loop.running(buf) end, 5), "run did not finish")
  for _, message in ipairs(state.parse(buf).messages) do
    for _, part in ipairs(message.content) do
      if part.type == "tool_result" then return part.content, part.is_error == true end
    end
  end
end

after_each(function()
  if buf and loop.running(buf) then
    loop.stop(buf)
    assert(vim.wait(2000, function() return not loop.running(buf) and #audits > 0 end, 5), "stopped run did not end")
  end
  if buf and vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
end)
teardown(function() vim.fn.delete(straps.config.session_dir, "rf") end)

describe("orderings in a session run", function()
  it("sends every ordering at once and runs the tool after all allow", function()
    start({})
    local result, failed = finish()
    assert.same({ "ran", false }, { result, failed })
    assert.same({ 3, 3, 1 }, { requests, peak, bodies })
    assert.equals(3, vim.tbl_count(sent))
    assert.same({ 1, "ok" }, { #audits, audits[1].action })
  end)

  it("waits for the slowest ordering before it runs the tool", function()
    start({ {}, {}, { hang = true } })
    vim.wait(200, function() return bodies > 0 end, 5)
    assert.same({ 3, 1, 0 }, { requests, live, bodies })
  end)

  it("blocks on an objection from the slowest ordering", function()
    start({ {}, {}, { objects = true, ms = 80 } })
    local result, failed = finish()
    assert.is_true(failed)
    assert.is_truthy(result:find("ordering 3 of 3", 1, true), result)
    assert.equals(0, bodies)
    assert.same({ 1, "ask" }, { #audits, audits[1].action })
  end)

  it("names the first objecting ordering whichever answers first", function()
    start({ {}, { objects = true, ms = 80 }, { objects = true, ms = 1 } })
    local result = finish()
    assert.is_truthy(result:find("ordering 2 of 3", 1, true), result)
    assert.equals(0, bodies)
  end)

  it("blocks when one ordering has no answer", function()
    start({ {}, { cause = "HTTP 401: PROVIDER TEXT" }, {} })
    local result, failed = finish()
    assert.is_true(failed)
    assert.is_truthy(result:find("assessment unavailable (HTTP 401)", 1, true), result)
    assert.is_nil(result:find("PROVIDER TEXT", 1, true))
    assert.equals("HTTP 401: PROVIDER TEXT", audits[1].failure_detail)
    assert.same({ 3, 0 }, { requests, bodies })
  end)

  it("resends only the ordering that failed", function()
    start({ {}, { cause = "HTTP 429" }, {} })
    local result = finish()
    assert.equals("ran", result)
    assert.same({ 4, 1 }, { requests, bodies })
  end)

  it("stops while orderings are pending without running the tool", function()
    start({ {}, { hang = true }, { hang = true } })
    assert(vim.wait(2000, function() return requests == 3 and live == 2 end, 5))
    loop.stop(buf)
    local _, failed = finish()
    assert.is_true(failed)
    assert.same({ 3, 0 }, { requests, bodies })
    assert.equals(3, killed)
    assert.equals(1, #audits)
    assert.is_truthy(audits[1].reason:find("run stopped before the assessment finished", 1, true), audits[1].reason)
    assert.is_nil(audits[1].failure_detail)
  end)

  it("blocks when building one ordering raises", function()
    local encode_for = adapter.encode_for
    adapter.encode_for = function(spec, payload, seed)
      if seed == 1 then error("fixture encode failure", 0) end
      return encode_for(spec, payload, seed)
    end
    finally(function() adapter.encode_for = encode_for end)
    start({})
    local result, failed = finish()
    assert.is_true(failed)
    assert.is_truthy(result:find("fixture encode failure", 1, true), result)
    assert.same({ 2, 0 }, { requests, bodies })
  end)
end)
