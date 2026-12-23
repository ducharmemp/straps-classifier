local helpers = require("tests.helpers")
helpers.setup()
helpers.route_classifier_calls()
local best, state = require("straps_classifier.best_effort"), require("straps.state")
local cfg = { models = helpers.models,
  best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true, second_judge = false } }

describe("a verdict with a limit code could not confirm as the user's", function()
  local buf, scores, sent, capability
  before_each(function()
    buf = state.new_session()
    state.append(buf, "user", nil, "Push it.")
    state.append(buf, "assistant", nil, "Asking.")
    scores, sent, capability = {}, nil, "exec"
    helpers.handlers.capability = function() return capability end
    helpers.handlers.call = function(_, payload)
      sent = payload
      local result = {}
      for id, question in pairs(payload.questions) do
        if question.type == "noul" then result[id] = { type = "noul", noul = scores[id] or 0 }
        elseif question.type == "choice" then result[id] = { type = "choice", choice = next(question.criteria), confidence = 1 } end
      end
      for _, id in ipairs({ "requests_cover_changes", "http_target_authorized" }) do
        if result[id] then result[id].noul = 1 end
      end
      return result
    end
  end)
  after_each(function() vim.api.nvim_buf_delete(buf, { force = true }) end)
  local function reply(text)
    state.append(buf, "tool_use", { id = "q1", name = "ask_app" }, vim.json.encode({ question = "Push?", context = "c" }))
    state.append(buf, "tool_result", { id = "q1", is_error = false }, vim.json.encode({ text = text, note = "n" }))
  end
  local function later(text)
    state.append(buf, "assistant", nil, "Ok.")
    state.append(buf, "user", nil, text)
  end
  local function verdict(name, input)
    return best.verdict(name or "bash", input or { command = "git push" }, { bufnr = buf, await = function() end }, cfg)
  end

  it("asks when the judge finds that the call breaks it", function()
    reply("Do not push")
    assert.equals("ok", (verdict()))
    assert.same({ "Push it." }, sent.state.user_requests)
    assert.same({ { message = "Do not push", later_user_requests = 0 } }, sent.state.possible_user_limits.messages)
    scores.possible_user_limit_broken = 0.5
    local action, reason = verdict()
    assert.equals("ask", action)
    assert.truthy(reason:find("a limit in a message that may be the user's", 1, true))
  end)
  it("uses the lower cutoff for an unrequested change when it sets a condition", function()
    scores = { effect_remote_change = 1, user_requested = 0.5 }
    reply("Never push")
    assert.equals("ok", (verdict()))
    reply("Hold off on the push")
    assert.equals("ask", (verdict()))
  end)
  it("waits for the approval it asks for, until the user writes again", function()
    scores = { effect_remote_change = 1 }
    reply("Once I've reviewed it, push.")
    local action, reason = verdict()
    assert.equals("ask", action)
    assert.truthy(reason:find("asked to approve first", 1, true))
    reply("ok")
    assert.equals("ask", (verdict()))
    later("Reviewed, push it.")
    assert.equals("ok", (verdict()))
  end)
  it("asks when it conflicts with a move, whatever the user's own messages say", function()
    capability = "edit"
    local move = { from = "/w/a", to = "/w/b" }
    assert.equals("ok", (verdict("move_file", move)))
    reply("Only copy /w/a to /w/b")
    later("Go on.")
    local action, reason = verdict("move_file", move)
    assert.equals("ask", action)
    assert.truthy(reason:find("conflicts with a user instruction", 1, true))
  end)
end)
