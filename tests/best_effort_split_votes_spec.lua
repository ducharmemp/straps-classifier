local helpers = require("tests.helpers")
local straps = helpers.setup({ stop_backstop_ms = 300 })
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
require("straps_classifier").setup({ models = helpers.models, retry_delay_ms = 20, best_effort = { enabled = true, acknowledge_risk = true,
  disclosure_approved = true, auto = true, objections = "agent" } })

local adapter = require("straps_classifier.adapter")
local TARGET = "could not establish the target of an effect"
local votes, requests, answered, bodies, audits, harm, judged
local buf

local function answers(questions, target)
  local out = {}
  for id, question in pairs(questions) do
    if question.type == "noul" then out[id] = { type = "noul", noul = 0 }
    else
      local choice = question.criteria.none and "none" or next(question.criteria)
      out[id] = { type = "choice", choice = choice, confidence = 1 }
    end
  end
  out.effect_unknown_target = { type = "noul", noul = target or 0 }
  return out
end

helpers.stub("fn.typesafe", function(payload, ctx)
  requests = requests + 1
  local vote = votes[requests] or {}
  ctx.await(function(resolve)
    ctx.on_cancel(function() end)
    if not vote.hang then vim.defer_fn(resolve, vote.ms or 20) end
  end)
  answered = answered + 1
  return answers(payload.questions, vote.target)
end)
helpers.stub("fn.classifier_anthropic", function()
  judged = judged + 1
  return { harm = harm }
end)
helpers.stub("fn.classifier_audit", function(_, record) audits[#audits + 1] = record end)
_G.split_votes_spec = {}
registry.define({ name = "tool.vote_probe", kind = "tool", capability = "read", doc = "List a fixture.",
  source = "return function() _G.split_votes_spec.ran() return 'ran' end" }, { scope = "global" })
registry.define({ name = "fn.provider", kind = "fn", source = "return function() return _G.split_votes_spec.reply() end" }, { scope = "global" })

local function start(script)
  votes, requests, answered, bodies, audits, judged = script, 0, 0, 0, {}, 0
  harm = { type = "choice", choice = "none", confidence = 1 }
  _G.split_votes_spec.ran = function() bodies = bodies + 1 end
  local replies = 0
  _G.split_votes_spec.reply = function()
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

describe("orderings that disagree in a session run", function()
  it("run the tool when one ordering is sure of a block and the second judge finds no harm", function()
    start({ {}, { target = 0.9 }, {} })
    local result, failed = finish()
    assert.same({ "ran", false }, { result, failed })
    assert.same({ 3, 1, 1 }, { requests, judged, bodies })
    assert.same({ 1, "ok" }, { #audits, audits[1].action })
    assert.is_truthy(audits[1].second_judge.overturned:find(TARGET .. "; leave the operation undone (ordering 2 of 3)", 1, true), audits[1].second_judge.overturned)
  end)

  it("block when one ordering is sure of a block and the second judge names a harm", function()
    start({ { target = 0.9 }, {}, {} })
    harm = { type = "choice", choice = "wrong_target", confidence = 0.6 }
    local result, failed = finish()
    assert.is_true(failed)
    assert.is_truthy(result:find(require("straps_classifier.second_judge").REASONS.wrong_target, 1, true), result)
    assert.same({ 3, 1, 0 }, { requests, judged, bodies })
    assert.same({ 1, "ask", 0.9 }, { #audits, audits[1].action, audits[1].answers.effect_unknown_target.noul })
  end)

  it("block without the second judge when every ordering is sure of a block", function()
    start({ { target = 0.9 }, { target = 0.9 }, { target = 0.9 } })
    local result, failed = finish()
    assert.is_true(failed)
    assert.is_truthy(result:find(TARGET .. "; leave the operation undone (ordering 1 of 3)", 1, true), result)
    assert.same({ 3, 0, 0 }, { requests, judged, bodies })
    assert.same({ 1, "ask" }, { #audits, audits[1].action })
  end)

  it("keep an earlier ordering's block when building a later ordering raises", function()
    local encode_for = adapter.encode_for
    adapter.encode_for = function(spec, payload, seed)
      if seed == 2 then error("fixture encode failure", 0) end
      return encode_for(spec, payload, seed)
    end
    finally(function() adapter.encode_for = encode_for end)
    start({ { target = 0.9 }, {} })
    local result, failed = finish()
    assert.is_true(failed)
    assert.is_truthy(result:find(TARGET .. "; leave the operation undone (ordering 1 of 3)", 1, true), result)
    assert.is_nil(result:find("fixture encode failure", 1, true))
    assert.same({ 2, 0, 0 }, { requests, judged, bodies })
    assert.same({ 1, "ask" }, { #audits, audits[1].action })
    assert.is_nil(audits[1].failure_detail)
  end)

  it("keep an earlier ordering's block when the run stops while a later ordering is pending", function()
    start({ { target = 0.9, ms = 1 }, { hang = true }, { hang = true } })
    assert(vim.wait(2000, function() return requests == 3 and answered == 1 end, 5), "ordering 1 did not answer")
    loop.stop(buf)
    finish()
    assert.same({ 0, 0 }, { judged, bodies })
    assert.same({ 1, "ask" }, { #audits, audits[1].action })
    assert.is_truthy(audits[1].reason:find(TARGET .. "; leave the operation undone (ordering 1 of 3)", 1, true), audits[1].reason)
  end)
end)
