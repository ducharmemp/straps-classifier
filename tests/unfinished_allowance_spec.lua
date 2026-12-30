local helpers = require("tests.helpers")
local straps = helpers.setup()
local registry, state = require("straps.registry"), require("straps.state")
local entries, best = require("straps_classifier.entries"), require("straps_classifier.best_effort")
registry.define({ name = "hook.confirm", kind = "hook", source = "return function() return true end" })
require("straps_classifier").setup({ models = helpers.models, best_effort = { enabled = true, acknowledge_risk = true,
  disclosure_approved = true, auto = true, adapter = { name = "typesafe", votes = 1 } } })

describe("an allowance for a call that the user objected to", function()
  local path = vim.fn.getcwd() .. "/flake.nix"
  local name, input, contained, recoverable_paths
  local original_confirm, original_requests, original_limits, buf, prompts, second_judge_answers
  before_each(function()
    original_confirm, original_requests, original_limits = vim.fn.confirm, best.user_requests, require("straps_classifier.limits_edit")
    straps.config.permission_review = "modal"
    prompts, second_judge_answers = 0, false
    name, input = "edit_file", { path = path, old_string = "a", new_string = "b" }
    contained, recoverable_paths = best.contained, best.recoverable_paths
    vim.fn.confirm = function() prompts = prompts + 1 return 2 end
    _G.unfinished_allowance = function(transport, payload)
      if transport == "fn.classifier_anthropic" then
        if second_judge_answers then return { harm = { type = "choice", choice = "none", confidence = 1 } } end
        return nil, "HTTP 503"
      end
      local answers = {}
      for id, question in pairs(payload.questions) do
        answers[id] = question.type == "noul" and { type = "noul", noul = (id == "requests_cover_changes" or id == "scope_permits_effects") and 1 or 0 }
          or { type = "choice", choice = next(question.criteria), confidence = 1 }
      end
      answers.effect_changes_state.noul = 0.9
      return answers
    end
    for _, transport in pairs(require("straps_classifier.adapter").TRANSPORTS) do
      registry.define({ name = transport, kind = "fn", source = ("return function(payload) return _G.unfinished_allowance(%q, payload) end"):format(transport) }, { scope = "global" })
    end
    buf = vim.api.nvim_create_buf(false, true)
    registry.ensure_scope(buf)
  end)
  after_each(function()
    vim.fn.confirm, best.user_requests, package.loaded["straps_classifier.limits_edit"] = original_confirm, original_requests, original_limits
    best.contained, best.recoverable_paths = contained, recoverable_paths
    straps.config.permission_review = "deferred"
    _G.unfinished_allowance = nil
    registry.set_active_scope(nil)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
  local function objects_to(text)
    best.user_requests = function(_, consider)
      if consider then consider({ text }, { text }) end
      return { text }, nil
    end
  end
  local objections = {
    ["a direct objection"] = function() objects_to("Do not edit " .. path .. ".") end,
    ["a conflict with the user's limits"] = function()
      objects_to("Edit it.")
      package.loaded["straps_classifier.limits_edit"] = function() return true end
    end,
    ["deletion targets that code cannot check"] = function()
      name, input = "delete_files", { paths = { "/var/lib/two words.txt" } }
      objects_to("Clean up.")
    end,
    ["a cancelled replacement"] = function()
      name, input = "write_file", { path = path, content = "x" }
      best.contained, best.recoverable_paths = function() return false end, function() return false end
      objects_to("I canceled the replacement of " .. path .. ".")
    end,
  }
  local allowances = {
    approve_call = function() entries.approve_call(buf, name, input) end,
    StrapsClassifierAllow = function()
      entries.note_objection(buf, name, input, "earlier objection")
      local confirm = vim.fn.confirm
      vim.fn.confirm = function() return 1 end
      assert.is_true(entries.allow_last(buf))
      vim.fn.confirm = confirm
    end,
  }
  local function allowed()
    local ctx = { bufnr = buf, cancelled = function() return false end, await = function(start)
      local done, value = false, nil
      start(function(result) done, value = true, result end)
      assert(vim.wait(5000, function() return done end, 1))
      return value
    end }
    return (registry.gate_tool(name, input, ctx, { confirm = function(...) return registry.call("hook.confirm", ...) end }))
  end
  for objection, object in pairs(objections) do
    for allowance, allow in pairs(allowances) do
      it("through " .. allowance .. " answers " .. objection .. " only when the second judge answered", function()
        object()
        allow()
        second_judge_answers = true
        assert.is_true(allowed())
        assert.equals(0, prompts)
        allow()
        second_judge_answers = false
        assert.is_false(allowed())
        assert.equals(1, prompts)
      end)
    end
  end
end)
