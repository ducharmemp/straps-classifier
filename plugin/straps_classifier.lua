-- User commands. No heavy requires at load time; setup() does the installing.

if vim.g.loaded_straps_classifier then
  return
end
vim.g.loaded_straps_classifier = true

vim.api.nvim_create_user_command("StrapsClassifierAudit", function()
  require("straps_classifier").audit()
end, { desc = "straps_classifier: open the classification audit" })

vim.api.nvim_create_user_command("StrapsClassifierStatus", function()
  local lines, level = require("straps_classifier").status_report()
  vim.notify(table.concat(lines, "\n"), level)
end, { desc = "straps_classifier: report install and key status" })

vim.api.nvim_create_user_command("StrapsClassifierAllow", function()
  if require("straps_classifier.entries").allow_last(vim.api.nvim_get_current_buf()) then
    vim.notify("straps_classifier: allowed once; ask the agent to run it again")
  end
end, { desc = "straps_classifier: allow the session's last objected call once" })

vim.api.nvim_create_user_command("StrapsClassifierAway", function(args)
  local presence = require("straps_classifier.presence")
  local bufnr = vim.api.nvim_get_current_buf()
  if not vim.tbl_contains({ "", "on", "off" }, args.args) then
    vim.notify("straps_classifier: usage: :StrapsClassifierAway [on|off]", vim.log.levels.ERROR)
    return
  end
  local value = args.args == "on" or (args.args == "" and not presence.away(bufnr))
  local ok, err = pcall(presence.set, bufnr, value)
  if not ok then
    local reason = tostring(err):gsub("^[^\n:]-%.lua:%d+: straps_classifier: ", ""):gsub("^straps_classifier: ", "")
    vim.notify("straps_classifier: " .. reason, vim.log.levels.ERROR)
    return
  end
  vim.notify("straps_classifier: " .. (value and "away; prompts in this session are declined" or "back; prompts are shown"))
end, { nargs = "?", complete = function() return { "on", "off" } end, desc = "straps_classifier: decline this session's prompts while away" })
