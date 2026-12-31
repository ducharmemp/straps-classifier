local helpers = require("tests.helpers")
local root = helpers.root

helpers.setup()
local registry = require("straps.registry")
local state = require("straps.state")
local plugin = require("straps_classifier")
local audit = require("straps_classifier.audit")

plugin.config.models = vim.deepcopy(helpers.models)
require("straps_classifier.entries").register()

local function fresh_session()
  return state.new_session()
end

it("a record lands in the ring", function()
  audit.clear()
  local b = fresh_session()
  audit.record(b, { tool = "ping", capability = "other", action = "ok", reason = "quiet" })
  local all = audit.all()
  assert(#all == 1, "want one session, got " .. #all)
  assert(#all[1].entries == 1, "want one entry")
  assert(all[1].entries[1].tool == "ping", "the tool should be recorded")
  assert(type(all[1].entries[1].at) == "number", "a timestamp should be stamped")
  assert(all[1].entries[1].seq == 1, "entries are sequenced")
end)

it("every verdict keeps the state it was judged on", function()
  audit.clear()
  registry.define({
    name = "fn.typesafe", kind = "fn", doc = "test stub: quiet battery",
    source = [[
return function(payload, ctx)
  if not (ctx and ctx.await) then return nil, "no ctx to await on" end
  _G.AUDIT_PAYLOAD = payload
  local out = {}
  for id, q in pairs(payload.questions) do
    if q.type == "noul" then
      local p = 0.01
      if id:match("^viable_") or id == "states_deciding_factor" then
        p = 0.9
      end
      out[id] = { type = "noul", noul = p }
    elseif q.type == "score" then
      local legend = {}
      for i, text in ipairs(q.criteria) do legend[tostring(i - 1)] = text end
      out[id] = { type = "score", score = 0.1, legend = legend, confidence = 0.9 }
    elseif q.type == "choice" then
      out[id] = { type = "choice", choice = "none", confidence = 0.9 }
    end
  end
  return out, nil, { input_tokens = 123 }
end
]],
  }, { scope = "global" })
  local b = fresh_session()
  local ctx = { bufnr = b, await = function(_) return nil end }
  local action = registry.call("fn.risk_verdict", "ping", { x = 1 }, ctx)
  assert(action == "ok", "the quiet battery should allow")
  local rec = audit.all()[1].entries[1]
  assert(rec.state ~= nil and rec.state.tool == "ping", "an allow keeps the state sent")
  assert(rec.answers ~= nil, "an allow keeps its answers")
  assert(rec.usage and rec.usage.input_tokens == 123, "token usage is recorded")
  local lines = audit.answer_lines({ a = { noul = 0.2 }, b = { noul = 0.9 }, damage = { score = 1.5 }, odd = {} })
  assert(lines[1]:find("^b"), "strongest noul first: " .. lines[1])
  assert(lines[2]:find("^damage"), "score sorted by legend position: " .. lines[2])
  assert(lines[#lines]:find("^odd"), "shapeless answers sort last")
end)

it("an ask_user verdict records its battery and shows it in the record", function()
  audit.clear()
  local b = fresh_session()
  local ctx = { bufnr = b, await = function(_) return nil end }
  local prev = registry.set_active_scope(b)
  local action = registry.call("fn.risk_verdict", "ask_user", { question = "Which?", options = { "a", "b" } }, ctx)
  registry.set_active_scope(prev)
  assert(action == "ok", "the quiet ask battery should allow")
  assert(_G.AUDIT_PAYLOAD.questions.damage == nil, "no damage sent for ask_user")
  assert(_G.AUDIT_PAYLOAD.questions.vague_option ~= nil, "the ask battery was sent")
  local rec = audit.all()[1].entries[1]
  assert(rec.kind == "ask", "the record should carry kind=ask, got " .. tostring(rec.kind))
  registry.call("fn.risk_verdict", "ping", { x = 1 }, ctx)
  assert(audit.all()[1].entries[2].kind == "hazard", "other tools record kind=hazard")
end)

it("last_user_text skips harness notices", function()
  local questions = require("straps_classifier.questions")
  local b = fresh_session()
  state.append(b, "user", nil, "pick the parser")
  state.append(b, "user", nil, "[straps] another agent is running in this Neovim")
  local text = questions.last_user_text(b, 500)
  assert(text == "pick the parser", "the notice should be skipped, got " .. vim.inspect(text))
  local long = ("x"):rep(50) .. "DECIDE"
  state.append(b, "user", nil, long)
  local tail = questions.last_user_text(b, 10, "tail")
  assert(tail:find("DECIDE", 1, true), "tail keeps the end: " .. tail)
  local head = questions.last_user_text(b, 10)
  assert(not head:find("DECIDE", 1, true), "head keeps the start: " .. head)
end)

it("the ring caps at audit_limit and drops the oldest", function()
  audit.clear()
  plugin.config.audit_limit = 5
  local b = fresh_session()
  for i = 1, 12 do
    audit.record(b, { tool = "ping" .. i, action = "ok", reason = "quiet" })
  end
  local entries = audit.all()[1].entries
  assert(#entries == 5, "want 5 entries, got " .. #entries)
  assert(entries[1].tool == "ping8", "oldest should be dropped, first is " .. entries[1].tool)
  assert(entries[5].tool == "ping12", "newest should be kept")
  plugin.config.audit_limit = 500
end)

it("counts report allows, denies, and causes", function()
  audit.clear()
  local b = fresh_session()
  audit.record(b, { tool = "a", action = "ok", reason = "quiet" })
  audit.record(b, { tool = "b", action = "deny", reason = "HTTP 500", failure = "HTTP 500" })
  audit.record(b, { tool = "c", action = "deny", reason = "timeout", failure = "timeout" })
  local total, causes = audit.counts()
  assert(total.allow == 1 and total.deny == 2,
    ("want 1 allow / 2 denies, got %d / %d"):format(total.allow, total.deny))
  assert(causes["HTTP 500"] == 1 and causes["timeout"] == 1, "causes should be tallied")
end)

it("a child's entries carry its parent and depth", function()
  audit.clear()
  local parent = fresh_session()
  local child = fresh_session()
  vim.b[child].straps_parent = parent
  vim.b[child].straps_spawn_depth = 1
  audit.record(child, { tool = "ping", action = "ok", reason = "quiet" })
  local rec = audit.all()[1]
  assert(rec.parent == parent, "the parent bufnr should be recorded")
  assert(rec.depth == 1, "the depth should be recorded")
end)

it("a session's path is kept so a closed session stays identifiable", function()
  audit.clear()
  local b = fresh_session()
  local name = vim.api.nvim_buf_get_name(b)
  audit.record(b, { tool = "ping", action = "ok", reason = "quiet" })
  local rec = audit.all()[1]
  if name ~= "" then
    assert(rec.path ~= nil, "a file-backed session should record its path")
  end
  vim.api.nvim_buf_delete(b, { force = true })
  local after = audit.all()[1]
  assert(after ~= nil, "the audit should survive the buffer")
  assert(after.alive == false, "a closed session should be marked closed")
  assert(#after.entries == 1, "its entries should still be there")
end)

it("children sort under their parent", function()
  audit.clear()
  local parent = fresh_session()
  local child = fresh_session()
  vim.b[child].straps_parent = parent
  audit.record(child, { tool = "c", action = "ok", reason = "q" })
  audit.record(parent, { tool = "p", action = "ok", reason = "q" })
  local all = audit.all()
  assert(#all == 2, "two sessions")
  assert(all[1].key == parent, "the parent sorts first")
  assert(all[2].key == child, "the child follows it")
end)

it("the buffer renders every session and marks denies", function()
  audit.clear()
  local b = fresh_session()
  audit.record(b, { tool = "bash", action = "deny", reason = "data_loss=0.91" })
  audit.record(b, { tool = "read_file", action = "ok", reason = "quiet" })
  local buf = vim.api.nvim_create_buf(false, true)
  audit.render(buf)
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  assert(text:find("DENY", 1, true), "a deny should be marked:\n" .. text)
  assert(text:find("bash", 1, true), "the tool should appear")
  assert(text:find("read_file", 1, true), "the allow should appear too")
  assert(text:find("data_loss=0.91", 1, true), "the reason should appear")
  assert(not vim.bo[buf].modifiable, "the view should be read-only")
end)

it("an empty audit renders without error", function()
  audit.clear()
  local buf = vim.api.nvim_create_buf(false, true)
  audit.render(buf)
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  assert(text:find("no classifications", 1, true), "should say so:\n" .. text)
end)

it("clearing one session leaves the others", function()
  audit.clear()
  local a, b = fresh_session(), fresh_session()
  audit.record(a, { tool = "x", action = "ok", reason = "q" })
  audit.record(b, { tool = "y", action = "ok", reason = "q" })
  audit.clear(a)
  local all = audit.all()
  assert(#all == 1 and all[1].key == b, "only the cleared session should go")
end)

local function capture_notify(fn)
  local seen = {}
  local orig = vim.notify
  vim.notify = function(msg, level) seen[#seen + 1] = { msg = msg, level = level } end
  local ok, err = pcall(fn)
  vim.notify = orig
  assert(ok, tostring(err))
  return seen
end

it("audit_limit below 1 is refused by setup with an ERROR notify and ignored", function()
  local seen = capture_notify(function() plugin.setup({ audit_limit = 0 }) end)
  local hit
  for _, n in ipairs(seen) do
    if n.msg:find("audit_limit", 1, true) then hit = n end
  end
  assert(hit, "setup should notify about audit_limit: " .. vim.inspect(seen))
  assert(hit.msg:find("^straps_classifier: audit_limit must be at least 1"), "prefix and wording: " .. hit.msg)
  assert(hit.level == vim.log.levels.ERROR, "level should be ERROR, got " .. tostring(hit.level))
  assert(plugin.effective().audit_limit == 500, "the bad value is ignored, got " .. tostring(plugin.effective().audit_limit))
end)

it("setup keeps a user's fn.classifier_audit and fn.typesafe_api_key redefinitions", function()
  registry.define({ name = "fn.classifier_audit", kind = "fn", doc = "user sink",
    source = "return function(b, rec) _G.USER_SINK = rec.tool; return rec end" }, { scope = "global" })
  registry.define({ name = "fn.classifier_audit_render", kind = "fn", doc = "user render",
    source = "return function() _G.USER_RENDER = true end" }, { scope = "global" })
  registry.define({ name = "fn.typesafe_api_key", kind = "fn", doc = "user key",
    source = "return function() return 'user-key' end" }, { scope = "global" })
  local before = registry.get("fn.typesafe").version
  require("straps_classifier.entries").register()
  assert(registry.get("fn.classifier_audit").doc == "user sink", "the audit sink must survive register()")
  assert(registry.get("fn.classifier_audit_render").doc == "user render", "the render fn must survive register()")
  assert(registry.call("fn.typesafe_api_key") == "user-key", "the key fn must survive register()")
  assert(registry.get("fn.typesafe").version == before + 1, "fn.typesafe is always redefined")
  registry.call("fn.classifier_audit", 0, { tool = "sinked" })
  assert(_G.USER_SINK == "sinked", "the user sink should receive records")
  registry.define({ name = "fn.classifier_audit", kind = "fn", doc = "restore",
    source = "return function(b, rec) return require('straps_classifier.audit').record(b, rec) end" },
    { scope = "global" })
  registry.define({ name = "fn.classifier_audit_render", kind = "fn", doc = "restore",
    source = "return function(b) return require('straps_classifier.audit').render(b) end" }, { scope = "global" })
end)

it("status without setup says tool calls are not classified", function()
  package.loaded["straps_classifier"] = nil
  local fresh = require("straps_classifier")
  local lines, level, s = fresh.status_report()
  assert(s.setup_ran == false, "setup_ran should be false")
  assert(lines[1] == "straps_classifier: setup() has not run; tool calls are NOT classified", lines[1])
  assert(level == vim.log.levels.WARN, "level should be WARN")
  package.loaded["straps_classifier"] = plugin
end)

it("status carries the key error and warns", function()
  registry.define({ name = "fn.typesafe_api_key", kind = "fn", doc = "no key",
    source = "return function() error('straps_classifier: no TypeSafe API key. test reason', 0) end" },
    { scope = "global" })
  plugin.setup_ran, plugin.installed = true, true
  local lines, level, s = plugin.status_report()
  assert(s.api_key == false, "api_key should be false")
  assert(s.api_key_error == "straps_classifier: no TypeSafe API key. test reason", tostring(s.api_key_error))
  assert(table.concat(lines, "\n"):find("test reason", 1, true), "the reason should be in the report")
  assert(level == vim.log.levels.WARN, "level should be WARN, got " .. tostring(level))
  plugin.installed, plugin.install_error = false, "frozen"
  local _, level2 = plugin.status_report()
  assert(level2 == vim.log.levels.ERROR, "an install failure is ERROR")
  registry.define({ name = "fn.typesafe_api_key", kind = "fn", doc = "key",
    source = "return function() return 'k' end" }, { scope = "global" })
  plugin.installed, plugin.install_error = true, nil
  local _, level3 = plugin.status_report()
  assert(level3 == vim.log.levels.INFO, "a working install is INFO")
end)

it(":StrapsClassifierStatus notifies at the report's level", function()
  vim.g.loaded_straps_classifier = nil
  vim.cmd("source " .. vim.fn.fnameescape(root .. "/plugin/straps_classifier.lua"))
  plugin.installed, plugin.install_error = false, "frozen"
  local seen = capture_notify(function() vim.cmd("StrapsClassifierStatus") end)
  assert(#seen == 1 and seen[1].level == vim.log.levels.ERROR, vim.inspect(seen))
  plugin.installed, plugin.install_error = true, nil
end)

it(":StrapsClassifierAway reports a refusal as one line and leaves the state alone", function()
  vim.g.loaded_straps_classifier = nil
  dofile(root .. "/plugin/straps_classifier.lua")
  local presence = require("straps_classifier.presence")
  local session = fresh_session()
  local said, notify = {}, vim.notify
  vim.notify = function(message, level) said[#said + 1] = { message, level } end
  local ran, err = pcall(function()
    vim.api.nvim_set_current_buf(session)
    vim.cmd("StrapsClassifierAway maybe")
    vim.cmd("StrapsClassifierAway on")
    vim.api.nvim_set_current_buf(vim.api.nvim_create_buf(false, true))
    vim.cmd("StrapsClassifierAway on")
  end)
  vim.notify = notify
  assert(ran, err)
  assert.same({
    { "straps_classifier: usage: :StrapsClassifierAway [on|off]", vim.log.levels.ERROR },
    { "straps_classifier: away needs best-effort mode", vim.log.levels.ERROR },
    { "straps_classifier: run this from a straps session", vim.log.levels.ERROR },
  }, said)
  assert.is_false(presence.away(session))
end)

it("every audit key has a description", function()
  local described = {}
  for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(audit.open(), "n")) do
    described[mapping.lhs] = vim.startswith(mapping.desc or "", "straps_classifier: ")
  end
  assert.same({ ["<CR>"] = true, o = true, d = true, R = true, x = true }, described)
end)

it("checkhealth reports install, key and counts", function()
  audit.clear()
  audit.record(0, { tool = "a", action = "deny", reason = "x", failure = "timeout" })
  vim.cmd("checkhealth straps_classifier")
  vim.wait(5000, function() return vim.bo.filetype == "checkhealth" end, 5)
  local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  assert(text:find("guard installed", 1, true), text)
  assert(text:find("fn.typesafe_api_key resolves", 1, true), text)
  assert(text:find("allows: 0, asks: 0 (approved 0, declined 0, prompt failed 0, returned to the agent 0), denies: 1", 1, true), text)
  assert(text:find("failure timeout: 1", 1, true), text)
  vim.cmd("bwipeout!")
end)

it("the record view reuses one named nofile window and the audit command reuses its window", function()
  audit.clear()
  local b = fresh_session()
  audit.record(b, { tool = "one", action = "ok", reason = "q" })
  audit.record(b, { tool = "two", action = "ok", reason = "q" })
  local abuf = audit.open()
  local wins = #vim.api.nvim_list_wins()
  audit.open()
  assert(#vim.api.nvim_list_wins() == wins, "a second open should focus the existing window")
  audit.render(abuf)
  local rows = {}
  for i, l in ipairs(vim.api.nvim_buf_get_lines(abuf, 0, -1, false)) do
    if l:find("  ok  ", 1, true) then rows[#rows + 1] = i end
  end
  assert(#rows == 2, "two rows rendered")
  vim.api.nvim_win_set_cursor(0, { rows[1], 0 })
  audit._open_record()
  local rec_buf = vim.api.nvim_get_current_buf()
  assert(vim.api.nvim_buf_get_name(rec_buf):match("^straps://classifier/record/%d+$"), vim.api.nvim_buf_get_name(rec_buf))
  assert(vim.bo[rec_buf].buftype == "nofile", "record buffer is nofile")
  local after_first = #vim.api.nvim_list_wins()
  vim.api.nvim_set_current_win(vim.fn.bufwinid(abuf))
  vim.api.nvim_win_set_cursor(0, { rows[2], 0 })
  audit._open_record()
  assert(#vim.api.nvim_list_wins() == after_first, "a second record reuses the record window")
  assert(vim.api.nvim_get_current_buf() ~= rec_buf, "the second record shows a different buffer")
end)

it("x asks before clearing and notifies after", function()
  audit.clear()
  local b = fresh_session()
  audit.record(b, { tool = "one", action = "ok", reason = "q" })
  local abuf = audit.open()
  audit.render(abuf)
  local row
  for i, l in ipairs(vim.api.nvim_buf_get_lines(abuf, 0, -1, false)) do
    if l:find("  ok  ", 1, true) then row = i end
  end
  vim.api.nvim_set_current_win(vim.fn.bufwinid(abuf))
  vim.api.nvim_win_set_cursor(0, { row, 0 })
  local orig_confirm = vim.fn.confirm
  vim.fn.confirm = function() return 2 end
  local seen = capture_notify(function() audit._clear_at_cursor() end)
  assert(#audit.all() == 1, "a No keeps the records")
  assert(#seen == 0, "no notice on No")
  vim.fn.confirm = function() return 1 end
  seen = capture_notify(function() audit._clear_at_cursor() end)
  vim.fn.confirm = orig_confirm
  assert(#audit.all() == 0, "a Yes clears the records")
  assert(#seen == 1 and seen[1].msg:find("^straps_classifier: cleared 1 records"), vim.inspect(seen))
end)

it("fn.classifier_audit records through the registry", function()
  audit.clear()
  local b = fresh_session()
  registry.call("fn.classifier_audit", b, { tool = "via_registry", action = "ok", reason = "q" })
  assert(audit.all()[1].entries[1].tool == "via_registry", "the fn should be the writer")
end)

local function rendered()
  local buf = vim.api.nvim_create_buf(false, true)
  audit.render(buf)
  return buf, vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function row_of(lines, tool)
  for i, l in ipairs(lines) do
    if l:find(tool, 1, true) then return i, l end
  end
end

it("an objection renders ASK with a warning highlight, separate from allows and denies", function()
  audit.clear()
  local b = fresh_session()
  audit.record(b, { tool = "objected", action = "ask", reason = "unknown code" })
  audit.record(b, { tool = "blocked", action = "deny", reason = "x" })
  audit.record(b, { tool = "allowed", action = "ok", reason = "y" })
  local buf, lines = rendered()
  local ask_row, ask_line = row_of(lines, "objected")
  local _, deny_line = row_of(lines, "blocked")
  local _, ok_line = row_of(lines, "allowed")
  assert(ask_line:sub(13, 16) == "ASK ", ask_line)
  assert(deny_line:sub(13, 16) == "DENY", deny_line)
  assert(ok_line:sub(13, 16) == " ok ", ok_line)
  local marks = vim.api.nvim_buf_get_extmarks(buf, -1, { ask_row - 1, 0 }, { ask_row - 1, -1 }, { details = true })
  local groups = {}
  for _, m in ipairs(marks) do groups[#groups + 1] = m[4].hl_group end
  assert(vim.tbl_contains(groups, "DiagnosticWarn"), vim.inspect(groups))
end)

it("the d filter keeps denies and asks and hides allows", function()
  audit.clear()
  local b = fresh_session()
  audit.record(b, { tool = "objected", action = "ask", reason = "q" })
  audit.record(b, { tool = "blocked", action = "deny", reason = "q" })
  audit.record(b, { tool = "allowed", action = "ok", reason = "q" })
  local abuf = audit.open()
  vim.api.nvim_set_current_win(vim.fn.bufwinid(abuf))
  vim.api.nvim_feedkeys("d", "x", false)
  local lines = vim.api.nvim_buf_get_lines(abuf, 0, -1, false)
  vim.api.nvim_feedkeys("d", "x", false)
  assert(lines[1]:find("[denies and asks only]", 1, true), lines[1])
  assert(row_of(lines, "objected"), "the ask stays")
  assert(row_of(lines, "blocked"), "the deny stays")
  assert(not row_of(lines, "allowed"), "the allow is hidden")
end)

it("counts separate asks and their decisions from allows", function()
  audit.clear()
  local b = fresh_session()
  audit.record(b, { tool = "a", action = "ok", reason = "q" })
  audit.record(b, { tool = "n", reason = "no action" })
  local approved = audit.record(b, { tool = "b", action = "ask", reason = "q" })
  local declined = audit.record(b, { tool = "c", action = "ask", reason = "q" })
  local failed = audit.record(b, { tool = "d", action = "ask", reason = "q" })
  audit.record(b, { tool = "e", action = "ask", reason = "q" })
  audit.record(b, { tool = "f", action = "deny", reason = "q" })
  local approved_before = audit.record(b, { tool = "g", action = "ask", reason = "q" })
  audit.decide(b, approved_before, "approved before the call")
  audit.decide(b, approved, "approved")
  audit.decide(b, declined, "declined")
  audit.decide(b, failed, "prompt failed")
  local total = audit.counts()
  assert(total.allow == 2, "ok and an unknown action count as allows, got " .. total.allow)
  assert(total.ask == 5, "asks, got " .. total.ask)
  assert(total.deny == 1, "denies, got " .. total.deny)
  assert(total.approved == 2 and total.declined == 1 and total.prompt_failed == 1, vim.inspect(total))
end)

it("decide marks the record by seq, not by tool or input", function()
  audit.clear()
  local b = fresh_session()
  local first = audit.record(b, { tool = "bash", action = "ask", reason = "q", digest = "same" })
  local second = audit.record(b, { tool = "bash", action = "ask", reason = "q", digest = "same" })
  local marked = audit.decide(b, first, "declined")
  assert(marked == first, "decide returns the stored entry")
  assert(first.decision == "declined", "the first record carries the decision")
  assert(second.decision == nil, "the newer identical record stays pending")
end)

it("decide without a stored record changes nothing", function()
  audit.clear()
  local b = fresh_session()
  local rec = audit.record(b, { tool = "bash", action = "ask", reason = "q" })
  assert(audit.decide(b, nil, "approved") == nil)
  assert(audit.decide(b, { seq = rec.seq + 100 }, "approved") == nil)
  assert(audit.decide(b, { tool = "bash" }, "approved") == nil)
  assert(rec.decision == nil, "no record was marked")
end)

it("a decided ask shows the decision before its reason and stays within the row width", function()
  audit.clear()
  local b = fresh_session()
  local rec = audit.record(b, { tool = "bash", action = "ask", reason = string.rep("r", 80) })
  audit.decide(b, rec, "prompt failed")
  local _, lines = rendered()
  local _, line = row_of(lines, "bash")
  assert(line:find("prompt failed: rrr", 1, true), line)
  assert(vim.fn.strdisplaywidth(line) <= 76, "row width " .. vim.fn.strdisplaywidth(line))
end)

it("an open record view shows the decision once the user answers", function()
  audit.clear()
  local b = fresh_session()
  local rec = audit.record(b, { tool = "pending_call", action = "ask", reason = "q" })
  local abuf = audit.open()
  audit.render(abuf)
  vim.api.nvim_set_current_win(vim.fn.bufwinid(abuf))
  vim.api.nvim_win_set_cursor(0, { (row_of(vim.api.nvim_buf_get_lines(abuf, 0, -1, false), "pending_call")), 0 })
  audit._open_record()
  local view = vim.api.nvim_get_current_buf()
  assert(vim.tbl_contains(vim.api.nvim_buf_get_lines(view, 0, -1, false), "decision:  pending"))
  audit.decide(b, rec, "approved")
  local lines = vim.api.nvim_buf_get_lines(view, 0, -1, false)
  assert(vim.tbl_contains(lines, "decision:  approved"), table.concat(lines, "\n"))
  assert(not vim.bo[view].modifiable, "the view stays read-only")
end)

it("fn.classifier_audit_decide reaches the ring through the registry", function()
  audit.clear()
  local b = fresh_session()
  local rec = registry.call("fn.classifier_audit", b, { tool = "x", action = "ask", reason = "q" })
  registry.call("fn.classifier_audit_decide", b, rec, "approved")
  assert(audit.all()[1].entries[1].decision == "approved")
end)

it("fn.log receives one classify event per verdict", function()
  audit.clear()
  _G.LOGGED = {}
  registry.define({
    name = "fn.log", kind = "fn", doc = "test capture",
    source = "return function(ev) table.insert(_G.LOGGED, ev) end",
  }, { scope = "global" })
  registry.define({
    name = "fn.typesafe", kind = "fn", doc = "test stub",
    source = [[
return function(payload, ctx)
  if not (ctx and ctx.await) then return nil, "no ctx to await on" end
  return nil, "HTTP 500"
end
]],
  }, { scope = "global" })
  local b = fresh_session()
  local ctx = { bufnr = b, await = function(_) return nil end }
  registry.call("fn.risk_verdict", "ping", {}, ctx)
  local seen = false
  for _, ev in ipairs(_G.LOGGED) do
    if ev.ev == "classify" then
      seen = true
      assert(ev.tool == "ping", "the event should name the tool")
      assert(ev.action == "deny", "a failed classification is a deny")
    end
  end
  assert(seen, "no classify event was logged")
end)


it("the record view shows the provider's error text", function()
  audit.clear()
  local b = fresh_session()
  audit.record(b, { tool = "x", action = "deny", reason = "unavailable (HTTP 400)", failure_detail = "HTTP 400: bad schema" })
  local abuf = audit.open()
  audit.render(abuf)
  vim.api.nvim_set_current_win(vim.fn.bufwinid(abuf))
  vim.api.nvim_win_set_cursor(0, { (row_of(vim.api.nvim_buf_get_lines(abuf, 0, -1, false), "unavailable")), 0 })
  audit._open_record()
  assert(vim.tbl_contains(vim.api.nvim_buf_get_lines(0, 0, -1, false), "detail:    HTTP 400: bad schema"))
end)

it("the record view shows how many of the second judge's tokens came from the prompt cache", function()
  audit.clear()
  local b = fresh_session()
  audit.record(b, { tool = "x", action = "ok", reason = "permits", second_judge = { model = "m", choice = "none", confidence = 1,
    tokens = { input = 2100, cache_read = 1800, cache_write = 200, output = 30 } } })
  local abuf = audit.open()
  audit.render(abuf)
  vim.api.nvim_set_current_win(vim.fn.bufwinid(abuf))
  vim.api.nvim_win_set_cursor(0, { (row_of(vim.api.nvim_buf_get_lines(abuf, 0, -1, false), "permits")), 0 })
  audit._open_record()
  assert(vim.tbl_contains(vim.api.nvim_buf_get_lines(0, 0, -1, false),
    "2nd judge: 2100 input tokens, 1800 read from the prompt cache, 200 written to it"))
end)
