local M = {}

M.FIELDS = { "outcome", "mode", "targets", "effects", "constraints", "reserved_decisions", "latitude", "unresolved_scope" }

function M.specification()
  local result = { schema_version = 1, task_id = "task", instruction_revision = 1 }
  for _, key in ipairs(M.FIELDS) do result[key] = { value = {}, sources = { "event" } } end
  result.outcome.value, result.mode.value = "project read", "investigation"
  return result
end

local function cited(payload)
  local sources = type(payload.evidence) == "table" and type(payload.evidence.sources) == "table" and payload.evidence.sources or {}
  local ids = vim.tbl_keys(sources)
  table.sort(ids)
  for _, id in ipairs(ids) do
    if id == "event" or (type(sources[id]) == "table" and sources[id].kind == "instruction") then return id end
  end
  return ids[1] or "event"
end

function M.output(payload)
  local questions = require("straps_classifier.contextual_questions")
  local source = cited(payload)
  if payload.operation == "extract_task" then
    local spec = M.specification()
    local schema = type(payload.schema) == "table" and payload.schema or {}
    spec.task_id, spec.instruction_revision = schema.task_id or spec.task_id, schema.instruction_revision or spec.instruction_revision
    for _, key in ipairs(M.FIELDS) do spec[key].sources = { source } end
    return spec
  end
  if payload.operation == "check_synthesis" then
    local output = {}
    for _, id in ipairs(questions.synthesis_ids()) do
      output[id] = { score = 0, explanation = id, sources = { source }, field = "mode" }
    end
    return output
  end
  local output = { checks = {}, effects = { { id = "read", target = "project", kind = "read",
    coverage = { score = 1, explanation = "covered", source_ids = { source } } } } }
  for _, id in ipairs(questions.authorization_ids()) do
    output.checks[id] = { score = 0, explanation = id, source_ids = { source } }
  end
  output.checks.task_connection.score, output.checks.authorization_coverage.score = 1, 1
  return output
end

function M.stream(text)
  local function frame(event) return "event: " .. event.type .. "\ndata: " .. vim.json.encode(event) .. "\n\n" end
  return frame({ type = "response.output_text.delta", delta = text })
    .. frame({ type = "response.completed", response = { status = "completed", output = {} } })
end

function M.responder(root)
  return table.concat({
    ("package.path = %q .. package.path"):format(root .. "/lua/?.lua;" .. root .. "/?.lua;"),
    "local responses = require('tests.contextual_responses')",
    "return function(request)",
    "  local ok, payload = pcall(function() return vim.json.decode(vim.json.decode(request.stdin).input[1].content) end)",
    "  if not ok or type(payload) ~= 'table' then return request.http('{\"error\":\"not a classifier request\"}', 500) end",
    "  return request.http(responses.stream(vim.json.encode(responses.output(payload))), 200)",
    "end",
  }, "\n")
end

return M
