local helpers = require("tests.helpers")
local straps = helpers.setup({ stop_backstop_ms = 300 })
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
require("straps_classifier").setup({ models = helpers.models, retry_delay_ms = 20, best_effort = { enabled = true, acknowledge_risk = true,
  disclosure_approved = true, auto = true, objections = "agent", second_judge = false } })

local entries = require("straps_classifier.entries")
local gap_ms = entries.GATE_GAP_MS
entries.GATE_GAP_MS = 60000
local verdicts, live, peak, ran, behavior, buf, order

registry.define({ name = "fn.risk_verdict", kind = "fn", source = "return function(...) return _G.batch_spec.verdict(...) end" }, { scope = "global" })
registry.define({ name = "tool.batch_probe", kind = "tool", capability = "read", read = true, doc = "Read a fixture.",
  source = "return function(input) return _G.batch_spec.run(input) end" }, { scope = "global" })
registry.define({ name = "fn.provider", kind = "fn", source = "return function() return _G.batch_spec.reply() end" }, { scope = "global" })

local function start(inputs, script, parent)
  verdicts, live, peak, ran, order, behavior = {}, 0, 0, {}, {}, script or {}
  _G.batch_spec = {
    verdict = function(_, input, ctx)
      local id = input.id
      verdicts[id] = (verdicts[id] or 0) + 1
      live = live + 1
      peak = math.max(peak, live)
      local step = behavior[id] or {}
      ctx.await(function(resolve) if not step.hang then vim.defer_fn(resolve, step.ms or 20) end end)
      live = live - 1
      if step.deny_second and #order > 0 then return "deny", "fixture objection" end
      order[#order + 1] = id
      if step.raise_once and verdicts[id] == 1 then error("fixture verdict failure", 0) end
      if step.after then step.after() end
      return step.action or "ok", step.reason or "fixture", step.seq and { seq = step.seq } or nil, nil, step.unfinished
    end,
    run = function(input) ran[#ran + 1] = input.id return "ran " .. input.id end,
  }
  local replies = 0
  _G.batch_spec.reply = function()
    replies = replies + 1
    if replies == 1 then
      local content = {}
      for i, input in ipairs(inputs) do content[i] = { type = "tool_use", id = "call" .. i, name = "batch_probe", input = input } end
      return { content = content, stop_reason = "tool_use", complete = true }
    end
    return { content = { { type = "text", text = "done" } }, stop_reason = "end_turn", complete = true }
  end
  buf = state.new_session()
  vim.b[buf].straps_parent = parent
  state.append(buf, "user", nil, "Read the fixtures.")
  loop.start(buf)
end

local function finish()
  assert(vim.wait(5000, function() return not loop.running(buf) end, 5), "run did not finish")
  local out = {}
  for _, message in ipairs(state.parse(buf).messages) do
    for _, part in ipairs(message.content) do
      if part.type == "tool_result" then out[#out + 1] = part.content end
    end
  end
  return out
end

local function ids(count)
  local out = {}
  for i = 1, count do out[i] = { id = i } end
  return out
end

after_each(function()
  if buf and loop.running(buf) then
    loop.stop(buf)
    assert(vim.wait(2000, function() return not loop.running(buf) end, 5), "stopped run did not end")
  end
  if buf and vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
end)
teardown(function() vim.fn.delete(straps.config.session_dir, "rf") end)

describe("a read-only batch", function()
  it("assesses each call once, at most four at a time", function()
    start(ids(6))
    assert.same({ "ran 1", "ran 2", "ran 3", "ran 4", "ran 5", "ran 6" }, finish())
    assert.same({ 1, 1, 1, 1, 1, 1 }, verdicts)
    assert.equals(4, peak)
  end)

  it("gives each call its own verdict", function()
    start(ids(3), { [1] = { ms = 60 }, [2] = { action = "deny", reason = "fixture objection", ms = 1 } })
    local out = finish()
    assert.same({ "ran 1", "ran 3" }, { out[1], out[3] })
    assert.is_truthy(out[2]:find("fixture objection", 1, true), out[2])
    table.sort(ran)
    assert.same({ 1, 3 }, ran)
  end)

  it("assesses two identical calls separately", function()
    start({ { id = 1 }, { id = 1 } }, { [1] = { deny_second = true } })
    local out = finish()
    assert.equals("ran 1", out[1])
    assert.is_truthy(out[2]:find("fixture objection", 1, true), out[2])
    assert.same({ 2 }, verdicts)
    assert.equals(1, peak)
  end)

  it("does not assess a call again after the same call drew an objection", function()
    start({ { id = 1 }, { id = 1 } }, { [1] = { action = "ask", reason = "fixture objection" } })
    local out = finish()
    assert.is_truthy(out[2]:find("not assessed again", 1, true), out[2])
    assert.same({ 1 }, verdicts)
  end)

  it("drops early verdicts when a later call starts its own group after a wait", function()
    local has, take = entries.has_allowance, entries.take_allowance
    local previous = entries.previous_confirm
    entries.has_allowance = function(_, _, input) return input.id == 2 end
    entries.take_allowance = function() end
    entries.GATE_GAP_MS = gap_ms
    entries.previous_confirm = function()
      return function(_, input, ctx)
        if input.id == 1 then
          entries.has_allowance = has
          ctx.await(function(resolve) vim.defer_fn(resolve, gap_ms + 100) end)
        end
        return true
      end
    end
    finally(function()
      entries.has_allowance, entries.take_allowance, entries.previous_confirm, entries.GATE_GAP_MS = has, take, previous, 60000
    end)
    start(ids(6))
    assert.equals(6, #finish())
    assert.same({ 1, 1, 2, 2, 1, 1 }, verdicts)
  end)

  it("leaves an early objection not used when the run stops", function()
    local decided = {}
    local original = registry.get("fn.classifier_audit_decide")
    helpers.stub("fn.classifier_audit_decide", function(_, record, decision) decided[#decided + 1] = { record.seq, decision or "cleared" } end)
    finally(function() registry.define({ name = original.name, kind = "fn", doc = original.doc, source = original.source }, { scope = "global" }) end)
    start(ids(2), { [1] = { action = "ask", seq = 1 }, [2] = { hang = true } })
    assert(vim.wait(2000, function() return #decided == 1 end, 5))
    loop.stop(buf)
    finish()
    assert.same({ { 1, "not used" } }, decided)
  end)

  it("assesses a call alone when its context cannot run bodies in parallel", function()
    start(ids(1))
    finish()
    entries.start_batch({ { name = "batch_probe", input = { id = 1 } }, { name = "batch_probe", input = { id = 2 } } },
      { bufnr = buf, run_parallel = function() end })
    assert.is_nil(entries.batch_verdict("batch_probe", { id = 1 }, { bufnr = buf }, true))
  end)

  it("leaves an unused objection out of the audit counts", function()
    local audit = require("straps_classifier.audit")
    local before = audit.counts().ask
    local scratch = state.new_session()
    finally(function() vim.api.nvim_buf_delete(scratch, { force = true }) end)
    local record = audit.record(scratch, { tool = "batch_probe", action = "ask", reason = "fixture" })
    assert.equals(before + 1, audit.counts().ask)
    audit.decide(scratch, record, "not used")
    assert.equals(before, audit.counts().ask)
  end)

  it("does not use a verdict for an older definition of the tool", function()
    start(ids(1))
    finish()
    local entry = registry.get("tool.batch_probe")
    local ctx = { bufnr = buf, run_parallel = function(list) for _, body in ipairs(list) do body({ await = function() end }) end end }
    local calls = { { name = "batch_probe", input = { id = 1 } }, { name = "batch_probe", input = { id = 2 } } }
    entries.start_batch(calls, ctx)
    assert.equals("ok", entries.batch_verdict("batch_probe", { id = 1 }, ctx, true)[2])
    registry.define({ name = entry.name, kind = "tool", capability = "read", read = true, doc = entry.doc, source = entry.source }, { scope = "global" })
    assert.is_nil(entries.batch_verdict("batch_probe", { id = 2 }, ctx, true))
  end)

  it("marks an early objection the guard dropped as not used", function()
    local decided = {}
    local original = registry.get("fn.classifier_audit_decide")
    helpers.stub("fn.classifier_audit_decide", function(_, record, decision) decided[#decided + 1] = { record.seq, decision or "cleared" } end)
    finally(function() registry.define({ name = original.name, kind = "fn", doc = original.doc, source = original.source }, { scope = "global" }) end)
    start(ids(2), { [1] = { action = "ask", seq = 1 }, [2] = { action = "ask", seq = 2 } })
    finish()
    assert.same({ { 1, "not used" }, { 2, "not used" }, { 1, "cleared" }, { 1, "returned to agent" }, { 2, "returned to agent" } }, decided)
  end)

  it("assesses a call again when its early assessment raised", function()
    start(ids(2), { [2] = { raise_once = true } })
    assert.same({ "ran 1", "ran 2" }, finish())
    assert.same({ 1, 2 }, verdicts)
  end)

  it("assesses the later calls again after an objection", function()
    start(ids(3), { [1] = { action = "ask", reason = "fixture objection" } })
    local out = finish()
    assert.is_truthy(out[1]:find("fixture objection", 1, true), out[1])
    assert.same({ "ran 2", "ran 3" }, { out[2], out[3] })
    assert.same({ 1, 2, 2 }, verdicts)
  end)

  it("assesses again when the transcript changed after the early assessment", function()
    local changed = false
    start(ids(2), { [1] = { ms = 1 }, [2] = { ms = 60, after = function()
      if changed then return end
      changed = true
      vim.bo[buf].modifiable = true
      local last = vim.api.nvim_buf_line_count(buf)
      vim.api.nvim_buf_set_lines(buf, last, last, false, { "" })
    end } })
    assert.same({ "ran 1", "ran 2" }, finish())
    assert.same({ 2, 2 }, verdicts)
  end)

  it("assesses again when the user goes away after the early assessment", function()
    local away = false
    start(ids(2), { [2] = { ms = 60, after = function()
      if not away then away = true; require("straps_classifier.presence").set(buf, true) end
    end } })
    assert.same({ "ran 1", "ran 2" }, finish())
    assert.same({ 2, 2 }, verdicts)
  end)

  it("assesses later calls again after a prompt", function()
    local ask = entries.ask_override
    entries.ask_override = function() order[#order + 1] = "prompt" return true end
    local plugin = require("straps_classifier")
    local effective = plugin.effective
    plugin.effective = function(...)
      local cfg = vim.deepcopy(effective(...))
      cfg.best_effort.objections = "user"
      return cfg
    end
    finally(function()
      entries.ask_override = ask
      plugin.effective = effective
    end)
    start(ids(2), { [1] = { action = "ask" } })
    assert.same({ "ran 1", "ran 2" }, finish())
    assert.is_true(vim.tbl_contains(order, "prompt"))
    assert.same({ 1, 2 }, verdicts)
  end)

  it("keeps the mark of an unfinished check from the early assessment", function()
    local ask, best = entries.ask_override, require("straps_classifier").effective
    local plugin, seen = require("straps_classifier"), {}
    entries.ask_override = function(_, _, _, _, unfinished) seen[#seen + 1] = unfinished == true return false end
    plugin.effective = function(...)
      local cfg = vim.deepcopy(best(...))
      cfg.best_effort.objections = "prompt"
      return cfg
    end
    finally(function() entries.ask_override, plugin.effective = ask, best end)
    start(ids(2), { [1] = { action = "ask", unfinished = true } })
    finish()
    assert.same({ true }, seen)
    assert.equals(1, verdicts[1])
    assert.equals(0, #entries.recent_objections(buf))
  end)

  it("keeps each verdict with its call when another batch hook changes the calls", function()
    registry.define({ name = "hook.before_batch.zz_test", kind = "hook",
      source = "return function(calls) _G.batch_spec.calls = calls end" }, { scope = "global" })
    finally(function() registry.remove("hook.before_batch.zz_test") end)
    start(ids(3), { [1] = { ms = 80, after = function() _G.batch_spec.calls[2].input.id = 3 end },
      [3] = { action = "deny", reason = "fixture objection" } })
    local out = finish()
    assert.same({ "ran 1", "ran 2" }, { out[1], out[2] })
    assert.is_truthy(out[3]:find("fixture objection", 1, true), out[3])
    assert.same({ 1, 1, 1 }, verdicts)
  end)

  it("assesses no call early twice", function()
    local has, take = entries.has_allowance, entries.take_allowance
    entries.has_allowance = function(_, _, input) return input.id == 2 end
    entries.take_allowance = function() end
    finally(function() entries.has_allowance, entries.take_allowance = has, take end)
    start(ids(4))
    assert.same({ "ran 1", "ran 2", "ran 3", "ran 4" }, finish())
    assert.same({ 1, 1, 1, 1 }, verdicts)
  end)

  for _, changes in ipairs({ "root", "subagent" }) do
    it("assesses a subagent's calls again when the " .. changes .. " transcript changed", function()
      local root = state.new_session()
      finally(function() vim.api.nvim_buf_delete(root, { force = true }) end)
      local changed = false
      start(ids(2), { [2] = { ms = 60, after = function()
        if changed then return end
        changed = true
        state.append(changes == "root" and root or buf, "user", nil, "Do not read 2.")
      end } }, root)
      assert.same({ "ran 1", "ran 2" }, finish())
      assert.same({ 2, 2 }, verdicts)
    end)
  end

  it("assesses again after fn.risk_verdict was redefined", function()
    local entry, changed = registry.get("fn.risk_verdict"), false
    local function redefine() registry.define({ name = entry.name, kind = "fn", source = entry.source }, { scope = "global" }) end
    start(ids(2), { [2] = { ms = 60, after = function()
      if not changed then changed = true; redefine() end
    end } })
    assert.same({ "ran 1", "ran 2" }, finish())
    assert.same({ 2, 2 }, verdicts)
  end)

  it("assesses again after the working directory changed", function()
    local cwd, changed = vim.fn.getcwd(), false
    finally(function() vim.fn.chdir(cwd) end)
    start(ids(2), { [2] = { ms = 60, after = function()
      if not changed then changed = true; vim.fn.chdir(vim.env.TMPDIR or "/tmp") end
    end } })
    local out = finish()
    assert.is_truthy(out[1]:find("execution directory changed", 1, true), out[1])
    assert.equals("ran 2", out[2])
    assert.same({ 2, 2 }, verdicts)
  end)

  it("assesses again after the configuration changed", function()
    local plugin, changed = require("straps_classifier"), false
    local effective = plugin.effective
    plugin.effective = function(...)
      local cfg = effective(...)
      cfg.fixture = changed
      return cfg
    end
    finally(function() plugin.effective = effective end)
    start(ids(2), { [2] = { ms = 60, after = function() changed = true end } })
    assert.same({ "ran 1", "ran 2" }, finish())
    assert.same({ 2, 2 }, verdicts)
  end)

  it("assesses later calls again after another prompt held the gate", function()
    local previous = entries.previous_confirm
    entries.previous_confirm = function()
      return function(_, input, ctx)
        if input.id == 1 then ctx.await(function(resolve) vim.defer_fn(resolve, gap_ms + 100) end) end
        return true
      end
    end
    entries.GATE_GAP_MS = gap_ms
    finally(function() entries.previous_confirm, entries.GATE_GAP_MS = previous, 60000 end)
    start(ids(3))
    assert.same({ "ran 1", "ran 2", "ran 3" }, finish())
    assert.same({ 1, 2, 2 }, verdicts)
  end)

  it("does not assess more calls than the brake allows while the user is away", function()
    local script = {}
    for i = 1, 12 do script[i] = { action = "deny" } end
    local presence = require("straps_classifier.presence")
    local away = presence.away
    presence.away = function() return true end
    finally(function() presence.away = away end)
    start(ids(12), script)
    finish()
    assert.equals(entries.BRAKE_IN_A_ROW, vim.tbl_count(verdicts))
    assert.same({}, ran)
  end)

  it("counts repeated objections against the brake", function()
    local presence = require("straps_classifier.presence")
    local away, repeated = presence.away, entries.repeated_objection
    presence.away = function() return true end
    entries.repeated_objection = function(_, _, input) return input.id <= 3 and "fixture objection" or nil end
    finally(function() presence.away, entries.repeated_objection = away, repeated end)
    local script = {}
    for i = 1, 9 do script[i] = { action = "deny" } end
    start(ids(9), script)
    finish()
    assert.equals(entries.BRAKE_IN_A_ROW - 3, vim.tbl_count(verdicts))
  end)

  it("counts a call the user allowed against the brake", function()
    local presence = require("straps_classifier.presence")
    local away, has, take, in_a_row = presence.away, entries.has_allowance, entries.take_allowance, entries.BRAKE_IN_A_ROW
    presence.away = function() return true end
    entries.BRAKE_IN_A_ROW = 3
    entries.has_allowance = function(_, _, input) return input.id == 2 end
    entries.take_allowance = entries.has_allowance
    finally(function()
      presence.away, entries.has_allowance, entries.take_allowance, entries.BRAKE_IN_A_ROW = away, has, take, in_a_row
    end)
    local script = {}
    for i = 1, 6 do script[i] = { action = "deny" } end
    start(ids(6), script)
    finish()
    assert.same({ 1, 1, 1 }, verdicts)
  end)

  it("forgets the batch once its results are in the transcript", function()
    start(ids(3))
    finish()
    local ctx = { bufnr = buf, run_parallel = function() error("assessed a finished batch") end }
    entries.start_batch({ { name = "batch_probe", input = { id = 1 } }, { name = "batch_probe", input = { id = 2 } } }, ctx)
    state.append(buf, "user", nil, "Next.")
    assert.is_nil(entries.batch_verdict("batch_probe", { id = 1 }, ctx, true))
  end)

  it("assesses a strict-mode batch at the same time", function()
    local plugin = require("straps_classifier")
    local effective = plugin.effective
    plugin.effective = function(...)
      local cfg = effective(...)
      cfg.best_effort = nil
      return cfg
    end
    finally(function() plugin.effective = effective end)
    start(ids(3), { [2] = { action = "deny", reason = "fixture objection" } })
    local out = finish()
    assert.is_truthy(out[2]:find("fixture objection", 1, true), out[2])
    assert.same({ 1, 1, 1 }, verdicts)
    assert.equals(3, peak)
  end)

  for _, hung in ipairs({ 1, 2 }) do
    it("runs nothing when stopped while call " .. hung .. " is assessed", function()
      local audits = {}
      helpers.stub("fn.classifier_audit", function(_, record) audits[#audits + 1] = { record.action, record.kind, record.reason } end)
      start(ids(3), { [hung] = { hang = true } })
      assert(vim.wait(2000, function() return live == 1 and verdicts[3] == 1 end, 5))
      loop.stop(buf)
      finish()
      assert.same({}, ran)
      assert.same({ 1, 1, 1 }, verdicts)
      assert.same({ { "deny", "best_effort", "run stopped before the assessment finished" } }, audits)
    end)
  end
end)
