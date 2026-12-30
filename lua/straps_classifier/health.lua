local M = {}

function M.check()
  local health = vim.health
  local plugin = require("straps_classifier")
  local s = plugin.status()

  health.start("straps_classifier: install")
  if not s.setup_ran then
    health.error("setup() has not run; tool calls are NOT classified")
  elseif s.installed then
    health.ok("guard installed")
  else
    health.error("guard not installed: " .. tostring(s.install_error) .. "; tool calls are NOT classified")
  end

  health.start("straps_classifier: api key")
  health.info("adapter: " .. s.adapter .. " (" .. (s.model or "missing model") .. ")")
  if not s.model then health.warn("Set models." .. s.adapter .. "; calls requiring an assessment are denied") end
  if s.api_key then
    local resolves = { anthropic = "straps Anthropic provider key resolves", openai = "straps OpenAI provider key resolves" }
    health.ok(resolves[s.adapter] or "fn.typesafe_api_key resolves")
  else
    health.warn("no key; calls requiring an assessment are denied: " .. tostring(s.api_key_error))
  end
  local judge = s.second_judge
  if judge and not judge.model then
    health.warn("second judge: " .. judge.error .. "; " .. require("straps_classifier.second_judge").WITHOUT_ANSWER)
  elseif judge and judge.api_key then
    health.ok("second judge: " .. judge.name .. " (" .. judge.model .. ")")
  elseif judge then
    health.warn("second judge: no " .. judge.name .. " login; " .. require("straps_classifier.second_judge").WITHOUT_ANSWER
      .. ". Log in with :StrapsLogin " .. judge.name
      .. " or set best_effort.second_judge = false")
  end

  health.start("straps_classifier: audit")
  local total, causes = require("straps_classifier.audit").counts()
  health.info(("allows: %d, asks: %d (approved %d, declined %d, prompt failed %d, returned to the agent %d), denies: %d"):format(
    total.allow or 0, total.ask or 0, total.approved or 0, total.declined or 0, total.prompt_failed or 0, total.returned_to_agent or 0, total.deny or 0))
  local names = vim.tbl_keys(causes)
  table.sort(names)
  for _, cause in ipairs(names) do
    health.info(("failure %s: %d"):format(cause, causes[cause]))
  end

  health.start("straps_classifier: prompt log")
  local log = require("straps_classifier.prompt_log")
  if not log.enabled() then
    health.info("off (prompt_log = false)")
  elseif not require("straps_classifier").effective().best_effort then
    health.info("strict mode opens no prompts and writes no prompt log")
  elseif not (require("straps.registry").is_default("fn.classifier_audit") and require("straps.registry").is_default("fn.classifier_audit_decide")) then
    health.info("fn.classifier_audit or fn.classifier_audit_decide is redefined; it may write no prompt log")
  elseif log.last_error() then
    health.warn("last write to " .. log.path() .. " failed: " .. log.last_error())
  else
    health.ok("prompts are saved in " .. log.path())
  end
end

return M
