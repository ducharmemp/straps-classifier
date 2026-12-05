local bit = require("bit")

local M = {}
M.__index = M

local STEP = bit.tobit(0x9E3779B9)

local function multiply(a, b)
  local a_low, a_high = bit.band(a, 0xFFFF), bit.rshift(a, 16)
  local b_low, b_high = bit.band(b, 0xFFFF), bit.rshift(b, 16)
  return bit.tobit((a_high * b_low + a_low * b_high) % 65536 * 65536 + a_low * b_low)
end

function M.mix(z)
  z = multiply(bit.bxor(z, bit.rshift(z, 16)), bit.tobit(0x85EBCA6B))
  z = multiply(bit.bxor(z, bit.rshift(z, 13)), bit.tobit(0xC2B2AE35))
  return bit.bxor(z, bit.rshift(z, 16))
end

function M.new(seed)
  assert(type(seed) == "number" and seed % 1 == 0 and seed >= 0 and seed < 4294967296,
    "seed must be an integer from 0 to 4294967295, got " .. tostring(seed))
  return setmetatable({ state = bit.tobit(seed) }, M)
end

function M:next()
  self.state = bit.tobit(self.state + STEP)
  return M.mix(self.state) % 4294967296
end

function M:int(low, high)
  return low + self:next() % (high - low + 1)
end

function M:pick(list)
  assert(#list > 0, "pick from an empty list")
  return list[self:int(1, #list)]
end

function M:chance(probability)
  return self:next() / 4294967296 < probability
end

return M
