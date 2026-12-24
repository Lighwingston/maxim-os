-- MAXIM-ELECTRONICS // Smart Tool Manager (Thermal Foundation 3x3 + Vanilla/IC2)
-- Uses Inventory Controller to auto-classify, protect, and swap Hammer <-> Excavator.

local component = require("component")
local robot = require("robot")

local M = {}

local ic = nil
local currentType = "stone" -- "stone" | "soft" | "unknown"
local currentLabel = "TOOL"
local toolSlots = {}        -- slot -> toolType ("stone" | "soft" | "wood")

local STONE_PATTERNS = {
  "hammer", "pickaxe", "drill", "bore", "mattock", "vajra", "paxel", "aiot"
}
local SOFT_PATTERNS = {
  "excavator", "shovel", "spade"
}
local WOOD_PATTERNS = {
  "axe", "hatchet", "chainsaw", "saw"
}

local SOFT_BLOCKS = {
  ["minecraft:dirt"] = true,
  ["minecraft:grass"] = true,
  ["minecraft:sand"] = true,
  ["minecraft:gravel"] = true,
  ["minecraft:clay"] = true,
  ["minecraft:soul_sand"] = true,
  ["minecraft:mycelium"] = true,
  ["minecraft:snow"] = true,
  ["minecraft:snow_layer"] = true,
  ["minecraft:farmland"] = true,
}

local function matchAny(str, list)
  for i = 1, #list do
    if str:find(list[i], 1, true) then
      return true
    end
  end
  return false
end

function M.classifyItem(stack)
  if not stack or not stack.name then return nil end
  local name = string.lower(stack.name)
  local label = string.lower(stack.label or "")
  -- Check soft before stone (in case a name has overlapping words)
  if matchAny(name, SOFT_PATTERNS) or matchAny(label, SOFT_PATTERNS) then
    return "soft"
  end
  if matchAny(name, STONE_PATTERNS) or matchAny(label, STONE_PATTERNS) then
    return "stone"
  end
  if matchAny(name, WOOD_PATTERNS) or matchAny(label, WOOD_PATTERNS) then
    return "wood"
  end
  return nil
end

function M.isSoftDrop(itemName)
  if not itemName then return false end
  return SOFT_BLOCKS[string.lower(itemName)] == true
end

function M.isHammer(stack)
  if not stack or not stack.name then return false end
  local s = string.lower(stack.name .. " " .. (stack.label or ""))
  return s:find("hammer", 1, true) ~= nil or s:find("excavator", 1, true) ~= nil
end

function M.init()
  if component.isAvailable("inventory_controller") then
    ic = component.inventory_controller
  else
    ic = nil
  end
  M.scanInventory()
  return ic ~= nil
end

function M.hasController()
  return ic ~= nil
end

-- Scan internal inventory to locate all tools and protect them from dumping
function M.scanInventory()
  toolSlots = {}
  if not ic then return toolSlots end
  local size = robot.inventorySize()
  for slot = 1, size do
    local ok, stack = pcall(ic.getStackInInternalSlot, slot)
    if ok and stack then
      local kind = M.classifyItem(stack)
      if kind then
        toolSlots[slot] = {
          kind = kind,
          name = stack.name,
          label = stack.label or stack.name,
          damage = stack.damage or 0,
          maxDamage = stack.maxDamage or 0,
        }
      end
    end
  end
  return toolSlots
end

function M.isProtectedSlot(slot)
  return toolSlots[slot] ~= nil
end

function M.getCurrentType()
  return currentType
end

function M.getDurability()
  local ok, dur = pcall(robot.durability)
  if ok and type(dur) == "number" then
    return dur
  end
  return nil
end

-- Find a usable tool of targetKind in inventory (ignoring broken tools)
local function findToolSlot(targetKind, minDurability)
  M.scanInventory()
  minDurability = minDurability or 0.04
  for slot, info in pairs(toolSlots) do
    if info.kind == targetKind then
      if info.maxDamage and info.maxDamage > 0 then
        local rem = 1.0 - (info.damage / info.maxDamage)
        if rem > minDurability then
          return slot, info
        end
      else
        -- Electric / indestructible tool (no vanilla damage bar)
        return slot, info
      end
    end
  end
  return nil, nil
end

-- Equip a tool of kind ("stone" | "soft") if available
function M.equipKind(targetKind, minDurability)
  if not ic then return false end
  if currentType == targetKind then
    local dur = M.getDurability()
    if dur == nil or dur > (minDurability or 0.04) then
      return true
    end
  end
  local slot, info = findToolSlot(targetKind, minDurability)
  if not slot then
    return false
  end
  local prevSlot = robot.select()
  robot.select(slot)
  local ok, swapped = pcall(ic.equip)
  if ok and swapped then
    currentType = targetKind
    currentLabel = info.label or targetKind
    M.scanInventory()
    robot.select(prevSlot)
    return true
  end
  robot.select(prevSlot)
  return false
end

-- Toggle between stone (Hammer/Pick) and soft (Excavator/Shovel)
function M.swapAlternate(minDurability)
  local alt = (currentType == "stone") and "soft" or "stone"
  return M.equipKind(alt, minDurability)
end

-- Ensure held tool is healthy; returns true if OK, false if out of usable tools
function M.ensureHealthy(minDurability)
  minDurability = minDurability or 0.04
  local dur = M.getDurability()
  if dur == nil then
    -- Either electric tool with no vanilla durability, or empty hand.
    -- If we have a stone tool in inventory and empty hand, equip it.
    if ic and not M.hasToolEquipped() then
      return M.equipKind("stone", minDurability) or M.equipKind("soft", minDurability)
    end
    return true
  end
  if dur > minDurability then
    return true
  end
  -- Current tool is low -> try swapping to a fresh one of same kind
  if M.equipKind(currentType, minDurability) then
    return true
  end
  return false
end

-- Best-effort check: if robot.durability() returns nil AND reason == "no tool equipped"
function M.hasToolEquipped()
  local dur, reason = robot.durability()
  if dur ~= nil then return true end
  if reason and tostring(reason):find("no tool", 1, true) then
    return false
  end
  -- Tool exists (e.g., indestructible/electric tool)
  return true
end

function M.statusText()
  local tag = (currentType == "soft") and "SHOVEL" or "HAMMER"
  local dur = M.getDurability()
  if dur then
    return string.format("%s %3d%%", tag, math.floor(dur * 100 + 0.5))
  end
  if M.hasToolEquipped() then
    return tag .. " OK"
  end
  return "NO TOOL!"
end

return M
