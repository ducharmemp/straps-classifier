local helpers = require("tests.helpers")
local straps = helpers.setup()
local registry, state = require("straps.registry"), require("straps.state")
local audit, log = require("straps_classifier.audit"), require("straps_classifier.prompt_log")
local entries, presence = require("straps_classifier.entries"), require("straps_classifier.presence")
local best, plugin = require("straps_classifier.best_effort"), require("straps_classifier")
registry.define({ name = "hook.confirm", kind = "hook", source = "return function() return true end" })
plugin.setup({ models = helpers.models, best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true } })

helpers.tool("log_probe", "return function() return 'ran' end")

local function lines(path)
  if not vim.uv.fs_stat(path or log.path()) then return {} end
  return vim.tbl_map(vim.json.decode, vim.fn.readfile(path or log.path()))
end

describe("the prompt log", function()
  local buf, verdict, confirm, path, effective
  before_each(function()
    buf, verdict, confirm, path, effective = state.new_session(), best.verdict, vim.fn.confirm, log.path, plugin.effective
    registry.ensure_scope(buf)
    vim.fn.delete(vim.fs.dirname(log.path()), "rf")
    straps.config.permission_review = "modal"
  end)
  after_each(function()
    best.verdict, vim.fn.confirm, log.path, plugin.effective = verdict, confirm, path, effective
    straps.config.permission_review = "deferred"
    registry.set_active_scope(nil)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
  local function ask(extra)
    return audit.record(buf, vim.tbl_extend("force", { tool = "bash", kind = "best_effort", capability = "exec", action = "ask", reason = "why",
      digest = "SECRET_INPUT", answers = { effect_deletes = { noul = 0.7 } }, second_judge = { model = "m", choice = "none" } }, extra or {}))
  end

  it("holds one line for each final decision and none for the others", function()
    for _, decision in ipairs({ "approved", "approved before the call", "declined", "returned to agent", "prompt failed" }) do
      audit.decide(buf, ask(), decision, decision == "approved")
    end
    audit.decide(buf, ask(), "not used")
    audit.decide(buf, ask(), nil)
    audit.decide(buf, ask({ action = "ok" }), "approved")
    local found = lines()
    assert.equals(5, #found)
    assert.truthy(found[1].time:find("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$"))
    found[1].time = nil
    assert.same({ session = vim.api.nvim_buf_get_name(buf), tool = "bash", capability = "exec", action = "ask", reason = "why",
      decision = "approved", prompted = true, scores = { effect_deletes = 0.7 }, second_judge = { model = "m", choice = "none" } }, found[1])
    assert.is_false(found[2].prompted)
    assert.is_nil(table.concat(vim.fn.readfile(log.path())):find("SECRET_INPUT", 1, true))
  end)
  it("holds a decision made after the audit was cleared", function()
    local record = ask()
    audit.clear()
    audit.decide(buf, record, "approved", true)
    assert.equals(1, #lines())
  end)
  it("holds a best-effort denial that carries the provider's text, and no other denial", function()
    ask({ action = "deny", failure_detail = "HTTP 400: bad schema" })
    ask({ action = "deny" })
    ask({ action = "deny", kind = "exec", failure_detail = "HTTP 400: bad schema" })
    local found = lines()
    assert.equals(1, #found)
    assert.same({ "deny", "HTTP 400: bad schema", false }, { found[1].action, found[1].failure_detail, found[1].prompted })
    assert.is_nil(found[1].decision)
  end)
  it("writes one line for an unfinished check, and leaves out an unknown prompted value", function()
    audit.decide(buf, ask({ failure_detail = "HTTP 503" }), "approved", true)
    audit.decide(buf, ask(), "approved")
    assert.equals(2, #lines())
    assert.same({ "ask", "HTTP 503", true }, { lines()[1].action, lines()[1].failure_detail, lines()[1].prompted })
    assert.is_nil(lines()[2].prompted)
  end)
  it("narrows the modes of a directory and a file that exist", function()
    vim.fn.mkdir(vim.fs.dirname(log.path()), "p")
    vim.fn.writefile({}, log.path())
    vim.uv.fs_chmod(vim.fs.dirname(log.path()), 493)
    vim.uv.fs_chmod(log.path(), 420)
    audit.decide(buf, ask(), "approved", true)
    assert.equals(448, vim.uv.fs_stat(vim.fs.dirname(log.path())).mode % 4096)
    assert.equals(384, vim.uv.fs_stat(log.path()).mode % 4096)
  end)
  it("does not rotate while another process does, unless that process left its lock", function()
    audit.decide(buf, ask(), "approved", true)
    vim.fn.writefile({ vim.json.encode({ tool = ("x"):rep(log.MAX_BYTES) }) }, log.path())
    local lock = log.path() .. ".lock"
    vim.fn.writefile({}, lock)
    audit.decide(buf, ask(), "approved", true)
    assert.equals(2, #lines())
    assert.is_nil(vim.uv.fs_stat(log.path() .. ".1"))
    vim.uv.fs_utime(lock, os.time() - 60, os.time() - 60)
    audit.decide(buf, ask(), "approved", true)
    assert.equals(1, #lines())
    assert.equals(2, #lines(log.path() .. ".1"))
    assert.is_nil(vim.uv.fs_stat(lock))
  end)
  it("is private, and starts a new file after 1 MiB", function()
    audit.decide(buf, ask(), "approved", true)
    assert.equals(448, vim.uv.fs_stat(vim.fs.dirname(log.path())).mode % 4096)
    assert.equals(384, vim.uv.fs_stat(log.path()).mode % 4096)
    vim.fn.writefile({ vim.json.encode({ tool = ("x"):rep(log.MAX_BYTES) }) }, log.path())
    audit.decide(buf, ask(), "declined", true)
    assert.equals(1, #lines())
    assert.equals("declined", lines()[1].decision)
    assert.equals(1, #lines(log.path() .. ".1"))
    assert.equals(384, vim.uv.fs_stat(log.path()).mode % 4096)
  end)
  it("keeps the line when another process rotated the file first", function()
    audit.decide(buf, ask(), "approved", true)
    vim.fn.writefile({ vim.json.encode({ tool = ("x"):rep(log.MAX_BYTES) }) }, log.path())
    local rename = vim.uv.fs_rename
    finally(function() vim.uv.fs_rename = rename end)
    vim.uv.fs_rename = function(from, to)
      assert(rename(from, to))
      return rename(from, to)
    end
    audit.decide(buf, ask(), "declined", true)
    assert.equals("declined", lines()[1].decision)
    assert.is_nil(log.last_error())
    vim.fn.writefile({ vim.json.encode({ tool = ("x"):rep(log.MAX_BYTES) }) }, log.path())
    vim.uv.fs_rename = function() return nil, "EACCES: permission denied" end
    audit.decide(buf, ask(), "declined", true)
    assert.truthy(log.last_error():find("EACCES", 1, true))
  end)
  it("writes nothing when the option is false", function()
    local config = vim.tbl_extend("force", effective(), { prompt_log = false })
    plugin.effective = function() return config end
    audit.decide(buf, ask(), "approved", true)
    assert.is_nil(vim.uv.fs_stat(log.path()))
    assert.is_true(effective().prompt_log)
  end)

  local function invoke(input, from)
    local ctx = { bufnr = from or buf, cancelled = function() return false end, await = function(start)
      local done, value = false, nil
      start(function(result) done, value = true, result end)
      assert(vim.wait(2000, function() return done end, 1))
      return value
    end }
    best.verdict = function(name)
      return "ask", "why", registry.call("fn.classifier_audit", buf, { tool = name, kind = "best_effort", action = "ask", reason = "why" })
    end
    return (registry.gate_tool("log_probe", input, ctx, { confirm = function(...) return registry.call("hook.confirm", ...) end }))
  end
  it("says through the real guard whether the user saw a prompt", function()
    local answer = 1
    vim.fn.confirm = function() return answer end
    assert.is_true(invoke({ n = 1 }))
    answer = 2
    assert.is_false(invoke({ n = 2 }))
    answer = 1
    assert.is_true(entries.allow_last(buf))
    assert.is_true(invoke({ n = 2 }))
    local plain = vim.api.nvim_create_buf(false, true)
    finally(function() vim.api.nvim_buf_delete(plain, { force = true }) end)
    registry.ensure_scope(plain)
    entries.approve_call(plain, "log_probe", { n = 5 })
    assert.is_true(invoke({ n = 5 }, plain))
    straps.config.permission_review = "deferred"
    presence.set(buf, true)
    assert.is_false(invoke({ n = 3 }))
    presence.set(buf, false)
    local ask_override = entries.ask_override
    finally(function() entries.ask_override = ask_override end)
    entries.ask_override = function() return false, false, true end
    assert.is_false(invoke({ n = 6 }))
    assert.same({ { "approved", true }, { "declined", true }, { "approved", false }, { "approved before the call", false },
      { "returned to agent", false } },
      vim.tbl_map(function(line) return { line.decision, line.prompted } end, lines()))
  end)
  it("leaves the decision unchanged when it cannot write, and says so in checkhealth", function()
    local blocked = vim.fn.tempname()
    vim.fn.writefile({ "file" }, blocked)
    log.path = function() return blocked .. "/prompts.jsonl" end
    vim.fn.confirm = function() return 1 end
    assert.is_true(invoke({ n = 4 }))
    local said = {}
    local health = vim.health
    finally(function() vim.health = health end)
    vim.health = setmetatable({}, { __index = function() return function(text) said[#said + 1] = text end end })
    require("straps_classifier.health").check()
    assert.truthy(table.concat(said, "\n"):find("last write to " .. blocked .. "/prompts.jsonl failed: ", 1, true))
    log.path, said = path, {}
    audit.decide(buf, ask(), "approved", true)
    require("straps_classifier.health").check()
    assert.is_nil(table.concat(said, "\n"):find("last write to", 1, true))
    assert.truthy(table.concat(said, "\n"):find("prompts are saved in " .. path(), 1, true))
    local original = registry.get("fn.classifier_audit_decide")
    finally(function() registry.define({ name = original.name, kind = "fn", doc = original.doc, source = original.source }, { scope = "global" }) end)
    registry.define({ name = original.name, kind = "fn", source = "return function() end" }, { scope = "global" })
    said = {}
    require("straps_classifier.health").check()
    assert.truthy(table.concat(said, "\n"):find("is redefined; it may write no prompt log", 1, true))
    said = {}
    local config = vim.tbl_extend("force", effective(), { prompt_log = false })
    plugin.effective = function() return config end
    require("straps_classifier.health").check()
    assert.truthy(table.concat(said, "\n"):find("off (prompt_log = false)", 1, true))
    config, said = vim.tbl_extend("force", effective(), { best_effort = false }), {}
    require("straps_classifier.health").check()
    assert.truthy(table.concat(said, "\n"):find("strict mode opens no prompts and writes no prompt log", 1, true))
    assert.is_nil(table.concat(said, "\n"):find("prompts are saved in", 1, true))
  end)
end)
