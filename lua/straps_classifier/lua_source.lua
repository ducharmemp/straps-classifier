local M = {}

local GLOBALS = { ipairs = true, pairs = true, type = true, tostring = true, tonumber = true, assert = true, error = true }
local LIBRARIES = { string = true, table = true, math = true }
local REGISTRY = "straps.registry"

local function parse(source)
  if type(source) ~= "string" or source:find("\r", 1, true) then return nil end
  local ok, root = pcall(function() return vim.treesitter.get_string_parser(source, "lua"):parse()[1]:root() end)
  if not ok or root:has_error() then return nil end
  return root
end

local function returned_function(root)
  if root:child_count() ~= 1 then return nil end
  local statement = root:child(0)
  if statement:type() ~= "return_statement" or statement:named_child_count() ~= 1 then return nil end
  local values = statement:named_child(0)
  local value = values:type() == "expression_list" and values:child_count() == 1 and values:child(0) or values
  return value:type() == "function_definition" and value or nil
end

local function text_of(node, source)
  return vim.treesitter.get_node_text(node, source)
end

local function literal(node, source)
  local ok, value = pcall(function() return loadstring("return " .. text_of(node, source))() end)
  return ok and type(value) == "string" and value or nil
end

function M.only_returns_function(source)
  local root = parse(source)
  return root ~= nil and returned_function(root) ~= nil
end

local function single_argument(call, source)
  local arguments = call:field("arguments")[1]
  if not arguments or arguments:named_child_count() ~= 1 then return nil end
  local value = arguments:named_child(0)
  return value:type() == "string" and literal(value, source) or nil
end

local function is_registry_require(node, source)
  if node:type() ~= "function_call" then return false end
  local callee = node:field("name")[1]
  return callee ~= nil and callee:type() == "identifier" and text_of(callee, source) == "require"
    and single_argument(node, source) == REGISTRY
end

local function calls_named_tool(node, parents, source)
  local access = parents[node:id()]
  if not access or access:type() ~= "dot_index_expression" or not access:field("table")[1]:equal(node)
    or text_of(access:field("field")[1], source) ~= "call" then return false end
  local call = parents[access:id()]
  if not call or call:type() ~= "function_call" or not call:field("name")[1]:equal(access) then return false end
  local first = call:field("arguments")[1]:named_child(0)
  local name = first and first:type() == "string" and literal(first, source)
  return type(name) == "string" and name:match("^tool%.[%w_-]+$") ~= nil
end

local function walk(root)
  local nodes, parents = { root }, {}
  for _, node in ipairs(nodes) do
    for child in node:iter_children() do
      parents[child:id()], nodes[#nodes + 1] = node, child
    end
  end
  return nodes, parents
end

local function declared_name(assignment)
  local names, values = assignment:named_child(0), assignment:named_child(1)
  if not names or not values or names:named_child_count() ~= 1 or values:named_child_count() ~= 1 then return nil end
  return names:named_child(0)
end

local function declarations(nodes, source)
  local names, registries, registry_requires = {}, {}, {}
  for _, node in ipairs(nodes) do
    local kind = node:type()
    if kind == "variable_declaration" then
      local assignment = node:named_child(0)
      local list = assignment and assignment:type() == "assignment_statement" and assignment:named_child(0) or assignment
      for name in (list and list:iter_children() or function() end) do
        if name:type() == "identifier" then names[text_of(name, source)] = true end
      end
      local only = assignment and assignment:type() == "assignment_statement" and declared_name(assignment)
      local value = only and assignment:named_child(1):named_child(0)
      if value and is_registry_require(value, source) then
        registries[text_of(only, source)], registry_requires[value:id()] = true, true
      end
    elseif kind == "parameters" or kind == "for_generic_clause" then
      local list = kind == "parameters" and node or node:named_child(0)
      for name in list:iter_children() do
        if name:type() == "identifier" then names[text_of(name, source)] = true end
      end
    elseif kind == "for_numeric_clause" then
      names[text_of(node:field("name")[1], source)] = true
    elseif kind == "function_declaration" then
      local name = node:field("name")[1]
      if name:type() == "identifier" and text_of(node:child(0), source) == "local" then names[text_of(name, source)] = true end
    end
  end
  return names, registries, registry_requires
end

local function is_field_name(node, parents)
  local parent = parents[node:id()]
  local kind = parent:type()
  if kind == "dot_index_expression" then return parent:field("field")[1]:equal(node) end
  if kind == "method_index_expression" then return parent:field("method")[1]:equal(node) end
  if kind == "field" then
    local name = parent:field("name")[1]
    return name ~= nil and name:equal(node) and parent:child(0):equal(node)
  end
  return kind == "goto_statement" or kind == "label_statement"
end

local function reads_library(node, parents)
  local access = parents[node:id()]
  if access:type() ~= "dot_index_expression" then return false end
  local user = parents[access:id()]:type()
  return user ~= "variable_list" and user ~= "function_declaration"
end

local function declares(node, parents)
  local list = parents[node:id()]
  if list:type() ~= "variable_list" then return false end
  local assignment = parents[list:id()]
  return assignment:type() == "assignment_statement" and parents[assignment:id()]:type() == "variable_declaration"
end

function M.only_calls_tools(source)
  local root = parse(source)
  local body = root and returned_function(root)
  if not body then return false end
  local nodes, parents = walk(body)
  local names, registries, registry_requires = declarations(nodes, source)
  for name in pairs(names) do
    if rawget(_G, name) ~= nil then return false end
  end
  for _, node in ipairs(nodes) do
    if node:type() == "identifier" and not is_field_name(node, parents) then
      local name, allowed = text_of(node, source), true
      if name == "require" then
        local call = parents[node:id()]
        allowed = registry_requires[call:id()] == true or is_registry_require(call, source) and calls_named_tool(call, parents, source)
      elseif registries[name] then
        allowed = declares(node, parents) or calls_named_tool(node, parents, source)
      elseif not names[name] then
        allowed = GLOBALS[name] == true or LIBRARIES[name] == true and reads_library(node, parents)
      end
      if not allowed then return false end
    end
  end
  return true
end

function M.literals(source)
  local root = parse(source)
  local out = {}
  if not root then return out end
  local pending = { { node = root } }
  while #pending > 0 do
    local item = table.remove(pending)
    local kind = item.node:type()
    local text = kind == "string" and literal(item.node, source)
    if text then out[#out + 1] = { text = text, joined_before = item.before, joined_after = item.after } end
    local children, operator = {}, nil
    for child in item.node:iter_children() do
      children[#children + 1] = child
      if kind == "binary_expression" and child:type() == ".." then operator = #children end
    end
    local inherits = kind == "binary_expression" or kind == "parenthesized_expression"
    for index = #children, 1, -1 do
      pending[#pending + 1] = { node = children[index],
        before = inherits and item.before or operator and index > operator or nil,
        after = inherits and item.after or operator and index < operator or nil }
    end
  end
  return out
end

return M
