-- MAXIM-ELECTRONICS // Smart Tool Manager v2.0
-- Auto-detects equipped & stored tools via Inventory Controller,
-- identifies 3x3 AoE tools (Thermal Foundation Hammer/Excavator) vs 1x1 tools,
-- protects tool slots from dumping, and auto-swaps stone <-> soft tools.

local component = require("component")
local robot = require("robot")

local M = {}

local ic = nil
local currentType = "stone" -- "stone" | "soft" | "wood" | "unknown"
local currentAoe = 1        -- 3 for 3x3 tools (Hammer/Excavator), 1 for 1x1 tools
local currentLabel = "TOOL"
local toolSlots = {}        -- slot -> { kind, aoe, name, label, damage, maxDamage }

local STONE_PATTERNS = {
  "hammer", "pickaxe", "drill", "bore", "mattock", "vajra", "paxel", "aiot"
}
local SOFT_PATTERNS = {
  "excavator", "shovel", "spade"
}
local WOOD_PATTERNS = {
  "axe", "hatchet", "chainsaw", "saw"
}
local AOE3_PATTERNS = {
  "hammer", "excavator", "fluxbore", "bore"
}

local SOFT_DROPS = {
  ["minecraft:dirt"] = true,
  ["minecraft:grass"] = true,
  ["minecraft:sand"] = true,
  ["minecraft:gravel"] = true,
  ["minecraft:clay_ball"] = true,
  ["minecraft:clay"] = true,
  ["minecraft:soul_sand"] = true,
  ["minecraft:mycelium"] = true,
  ["minecraft:snowball"] = true,
  ["minecraft:snow"] = true,
  ["minecraft:snow_layer"] = true,
  ["minecraft:farmland"] = true,
  ["minecraft:grass_path"] = true,
  ["minecraft:flint"] = true,
}

local LIQUID_OR_AIR = {
  ["minecraft:air"] = true,
  ["minecraft:water"] = true,
  ["minecraft:flowing_water"] = true,
  ["minecraft:lava"] = true,
  ["minecraft:flowing_lava"] = true,
}

-- Classify a Geolyzer analyze(side) result into exact required tool kind:
-- returns nil (air/liquid), "bedrock" (unbreakable), "soft" (shovel/excavator),
-- "wood" (axe), or "stone" (hammer/pickaxe).
function M.toolKindForBlock(info)
  if not info or not info.name then return nil end
  local name = string.lower(info.name)
  if LIQUID_OR_AIR[name] then return nil end
  if name == "minecraft:bedrock" or (info.hardness and info.hardness < 0) then
    return "bedrock"
  end
  local ht = info.harvestTool and string.lower(info.harvestTool) or ""
  if ht == "shovel" or SOFT_DROPS[name]
     or name:find("dirt", 1, true) or name:find("sand", 1, true)
     or name:find("gravel", 1, true) or name:find("clay", 1, true)
     or name:find("grass", 1, true) or name:find("snow", 1, true) then
    return "soft"
  end
  if ht == "axe" then
    return "wood"
  end
  return "stone"
end

-- Equip the exact right tool BEFORE swinging based on Geolyzer block info.
function M.prepareForBlock(info, minDurability)
  local kind = M.toolKindForBlock(info)
  if not kind then return true, "clear" end
  if kind == "bedrock" then return false, "bedrock" end
  if kind == "wood" then
    if M.hasKind("wood", minDurability) then
      M.equipKind("wood", minDurability)
    else
      M.equipKind("stone", minDurability)
    end
    return true, "wood"
  end
  M.equipKind(kind, minDurability)
  return true, kind
end

local function matchAny(str, list)
  for i = 1, #list do
    if str:find(list[i], 1, true) then
      return true
    end
  end
  return false
end

function M.classifyItem(stack)
  if not stack or not stack.name then return nil, 1 end
  local name = string.lower(stack.name)
  local label = string.lower(stack.label or "")
  local aoe = (matchAny(name, AOE3_PATTERNS) or matchAny(label, AOE3_PATTERNS)) and 3 or 1

  if matchAny(name, SOFT_PATTERNS) or matchAny(label, SOFT_PATTERNS) then
    return "soft", aoe
  end
  if matchAny(name, STONE_PATTERNS) or matchAny(label, STONE_PATTERNS) then
    return "stone", aoe
  end
  if matchAny(name, WOOD_PATTERNS) or matchAny(label, WOOD_PATTERNS) then
    return "wood", 1
  end
  return nil, 1
end

function M.hasController()
  return ic ~= nil
end

function M.getCurrentType()
  return currentType
end

function M.getCurrentAoe()
  return currentAoe
end

-- Returns best available AoE across equipped + stored tools (3 if any 3x3 tool present)
function M.getMaxAoe()
  local best = currentAoe
  for _, info in pairs(toolSlots) do
    if info.aoe and info.aoe > best then
      best = info.aoe
    end
  end
  return best
end

function M.getDurability()
  local ok, dur = pcall(robot.durability)
  if ok and type(dur) == "number" then
    return dur
  end
  return nil
end

function M.hasToolEquipped()
  local dur, reason = robot.durability()
  if dur ~= nil then return true end
  if reason and tostring(reason):find("no tool", 1, true) then
    return false
  end
  return true
end

-- Briefly swap equipped tool into an empty slot (if available) to read its exact item ID & AoE
function M.inspectEquipped()
  if not ic or not M.hasToolEquipped() then
    return false
  end
  local size = robot.inventorySize()
  local emptySlot = nil
  for slot = 1, size do
    if robot.count(slot) == 0 then
      emptySlot = slot
      break
    end
  end
  if not emptySlot then
    return false
  end

  local prev = robot.select()
  robot.select(emptySlot)
  local okSwap = pcall(ic.equip)
  if okSwap then
    local okStack, stack = pcall(ic.getStackInInternalSlot, emptySlot)
    if okStack and stack then
      local kind, aoe = M.classifyItem(stack)
      if kind then
        currentType = kind
        currentAoe = aoe
        currentLabel = stack.label or stack.name
      end
    end
    pcall(ic.equip) -- put tool right back
  end
  robot.select(prev)
  return true
end

-- Scan internal inventory to locate all tools and protect them from dumping
function M.scanInventory()
  toolSlots = {}
  if not ic then return toolSlots end
  local size = robot.inventorySize()
  for slot = 1, size do
    local ok, stack = pcall(ic.getStackInInternalSlot, slot)
    if ok and stack then
      local kind, aoe = M.classifyItem(stack)
      if kind then
        toolSlots[slot] = {
          kind = kind,
          aoe = aoe,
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

function M.init()
  if component.isAvailable("inventory_controller") then
    ic = component.inventory_controller
  else
    ic = nil
  end
  M.inspectEquipped()
  M.scanInventory()
  return ic ~= nil
end

function M.isProtectedSlot(slot)
  return toolSlots[slot] ~= nil
end

-- Find a usable tool of targetKind in inventory (prefers 3x3 tools over 1x1)
local function findToolSlot(targetKind, minDurability)
  M.scanInventory()
  minDurability = minDurability or 0.04
  local bestSlot, bestInfo = nil, nil
  for slot, info in pairs(toolSlots) do
    if info.kind == targetKind then
      local usable = true
      if info.maxDamage and info.maxDamage > 0 then
        local rem = 1.0 - (info.damage / info.maxDamage)
        usable = (rem > minDurability)
      end
      if usable then
        if not bestInfo or (info.aoe > bestInfo.aoe) then
          bestSlot, bestInfo = slot, info
        end
      end
    end
  end
  return bestSlot, bestInfo
end

function M.equipKind(targetKind, minDurability)
  if not ic then return false end
  if currentType == targetKind and M.hasToolEquipped() then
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
    currentAoe = info.aoe or 1
    currentLabel = info.label or targetKind
    M.scanInventory()
    robot.select(prevSlot)
    return true
  end
  robot.select(prevSlot)
  return false
end

function M.swapAlternate(minDurability)
  local alt = (currentType == "stone") and "soft" or "stone"
  return M.equipKind(alt, minDurability)
end

function M.hasKind(targetKind, minDurability)
  if currentType == targetKind and M.hasToolEquipped() then
    return true
  end
  local slot = findToolSlot(targetKind, minDurability)
  return slot ~= nil
end

-- Lightweight inventory count snapshot (no world ticks)
function M.snapshotCounts()
  if not ic then return nil end
  local counts = {}
  local size = robot.inventorySize()
  for slot = 1, size do
    counts[slot] = robot.count(slot)
  end
  return counts
end

-- Inspect ONLY the single slot whose count increased after a swing,
-- and auto-switch Hammer <-> Excavator based on the actual block drop.
function M.adaptFromPickup(prevCounts, minDurability)
  if not ic or not prevCounts then return false end
  local size = robot.inventorySize()
  for slot = 1, size do
    if not toolSlots[slot] then
      local nowCount = robot.count(slot)
      if nowCount > (prevCounts[slot] or 0) then
        local ok, stack = pcall(ic.getStackInInternalSlot, slot)
        if ok and stack and stack.name then
          local name = string.lower(stack.name)
          local isSoft = (SOFT_DROPS[name] == true)
          if isSoft and currentType ~= "soft" then
            return M.equipKind("soft", minDurability)
          elseif not isSoft and currentType == "soft" then
            return M.equipKind("stone", minDurability)
          end
        end
        return false
      end
    end
  end
  return false
end

function M.ensureHealthy(minDurability)
  minDurability = minDurability or 0.04
  local dur = M.getDurability()
  if dur == nil then
    if ic and not M.hasToolEquipped() then
      return M.equipKind("stone", minDurability) or M.equipKind("soft", minDurability)
    end
    return true
  end
  if dur > minDurability then
    return true
  end
  return M.equipKind(currentType, minDurability)
end

function M.statusText()
  local tag = (currentType == "soft") and "SHV" or "HAM"
  local aoeTag = (currentAoe == 3) and "3x3" or "1x1"
  local dur = M.getDurability()
  if dur then
    return string.format("%s/%s %2d%%", tag, aoeTag, math.floor(dur * 100 + 0.5))
  end
  if M.hasToolEquipped() then
    return tag .. "/" .. aoeTag .. " OK"
  end
  return "NO TOOL!"
end

return M
