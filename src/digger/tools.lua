-- MAXIM-ELECTRONICS // Smart Tool Manager v4.0
-- Auto-detects equipped & stored tools via Inventory Controller,
-- supports sneaky (Shift+Dig) 1x1 surgical breaking with 3x3 tools,
-- O(1) in-memory slot tracking on swap, and block-to-tool classification that LEARNS:
-- CoFH hammers/excavators go by the block's material, which no component reports (harvestTool may be missing or
-- wrong on mod blocks). The swing time gives it away: a tool that suits the block digs ~8x faster than one that
-- does not (and only then breaks 3x3). What was learned per block is kept on disk.

local component = require("component")
local computer = require("computer")
local robot = require("robot")

local M = {}

local ic = nil
local invSize = 16
local currentType = "stone" -- "stone" | "soft" | "wood" | "unknown"
local currentAoe = 1        -- 3 for 3x3 tools (Hammer/Excavator/Fluxbore), 1 for 1x1 tools
local currentLabel = "TOOL"
local currentName = ""
local currentDamage = 0
local currentMaxDamage = 0
local currentUniversal = false
local lastMissing = {}      -- kind -> true: no such tool on board (avoids rescanning the inventory every swing)
local LEARN_PATH = "/maxim/digger_blocks.txt"
local LEARN_HEAD = "#2\n"    -- files without it come from versions that learned wrong things: start over
local learned, learnedCount = {}, 0 -- block key -> "stone" | "soft": proven by a fast swing, kept on disk
local trial = {}            -- block key -> { kind, until }: what the last slow swing suggests, only for a while
local TRIAL_SEC = 300
M.worn = nil                -- "soft" | "stone": this tool is on board but worn out (the digger goes home for a new one)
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
  "hammer", "excavator", "fluxbore", "bore", "thermalinnovation:drill"
}
-- Tools that dig stone AND dirt at full speed (never need a swap)
local UNIVERSAL_PATTERNS = {
  "fluxbore", "bore", "drill", "vajra", "paxel", "aiot"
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

local PASSABLE_BLOCKS = {
  ["minecraft:air"] = true,
  ["minecraft:water"] = true,
  ["minecraft:flowing_water"] = true,
  ["minecraft:lava"] = true,
  ["minecraft:flowing_lava"] = true,
  ["minecraft:tallgrass"] = true,
  ["minecraft:double_plant"] = true,
  ["minecraft:yellow_flower"] = true,
  ["minecraft:red_flower"] = true,
  ["minecraft:deadbush"] = true,
  ["minecraft:vine"] = true,
  ["minecraft:fire"] = true,
  ["minecraft:snow_layer"] = true,
  ["minecraft:brown_mushroom"] = true,
  ["minecraft:red_mushroom"] = true,
}

local ROCK_WORDS = { "stone", "hardened", "brick", "terracotta", "glass", "ore", "netherrack", "concrete" }
local SOFT_WORDS = { "dirt", "sand", "gravel", "clay", "grass", "snow", "soil", "mud", "peat", "mycelium", "podzol" }

local function hasWord(name, list)
  for i = 1, #list do if name:find(list[i], 1, true) then return true end end
  return false
end

-- Mod blocks whose harvestTool is wrong (read from the mods' code): what really digs them 3x3
local PRESET = { ["legacyfuture:moss_block"] = "soft", ["legacyfuture:moss_block_item"] = "soft" }

-- Vanilla blocks report the right tool: there is nothing to learn, a slow swing has another reason (water, weak tool)
local function isCertain(info, name)
  return name:sub(1, 10) == "minecraft:" and (info.harvestTool ~= nil or SOFT_DROPS[name] or hasWord(name, ROCK_WORDS))
end

-- Classify a Geolyzer analyze(side) result into the tool kind it needs: nil (air/liquid/passable),
-- "bedrock" (unbreakable), "soft" (shovel/excavator), "wood" (axe), "stone" (hammer/pickaxe) or "none".
-- Order: own experience, then what the block reports, then its name.
function M.toolKindForBlock(info)
  if not info or not info.name then return nil end
  local name = string.lower(info.name)
  if PASSABLE_BLOCKS[name] then return nil end
  if name == "minecraft:bedrock" or (info.hardness and info.hardness < 0) then return "bedrock" end
  if not isCertain(info, name) then
    local key = M.blockKey(info)
    local t = trial[key]
    if t and computer.uptime() < t[2] then return t[1] end
    if learned[key] then return learned[key] end
  end
  if PRESET[name] then return PRESET[name] end
  if name:find("leaves", 1, true) then return "none" end -- Material.LEAVES suits neither hammer nor excavator
  local ht = info.harvestTool and string.lower(info.harvestTool) or ""
  if ht == "shovel" then return "soft" end
  if ht == "axe" then return "wood" end
  if ht == "pickaxe" then return "stone" end
  if SOFT_DROPS[name] or (hasWord(name, SOFT_WORDS) and not hasWord(name, ROCK_WORDS)) then return "soft" end
  return "stone"
end

function M.blockKey(info) return string.lower(info.name) .. "@" .. math.floor(tonumber(info.metadata) or 0) end

local function loadLearned()
  local f = io.open(LEARN_PATH, "r")
  if not f then return end
  local text = f:read("*a") or ""
  if text:sub(1, #LEARN_HEAD) ~= LEARN_HEAD then text = "" end
  for key, kind in text:gmatch("(%S+) (%a+)\n") do
    if not learned[key] then learnedCount = learnedCount + 1 end
    learned[key] = kind
  end
  f:close()
end

local function remember(key, kind)
  if learnedCount >= 300 then learned, learnedCount = {}, 0 end
  if not learned[key] then learnedCount = learnedCount + 1 end
  learned[key] = kind
  local f = io.open(LEARN_PATH, "w")
  if f then
    f:write(LEARN_HEAD)
    for k, v in pairs(learned) do f:write(k .. " " .. v .. "\n") end
    f:close()
  end
end

-- Judge a finished swing: hardness and duration tell whether the tool suited the centre block.
-- Returns true / false, or nil when it cannot be told: very soft block, weak tool, or slowed down by water.
function M.judge(info, seconds)
  local h = info and info.hardness or 0
  local slow = h * 1.5 -- seconds with a tool that does not suit (speed 1)
  if slow < 0.25 then return nil end
  if (seconds - 0.1) < slow * 0.3 then return true end
  if (seconds - 0.05) >= slow * 0.85 and seconds < slow * 1.6 + 0.3 then return false end
  return nil
end

-- A fast swing proves the tool: only this is worth keeping on disk.
function M.learnGood(info)
  local key = M.blockKey(info)
  local t = trial[key]
  if t and t[1] == currentType then trial[key] = nil; if learned[key] ~= currentType then remember(key, currentType) end end
end

-- The first choice could not break this block but the equipped tool did.
function M.learnHit(info)
  if currentUniversal or (currentType ~= "stone" and currentType ~= "soft") then return end
  if not isCertain(info, string.lower(info.name)) and M.toolKindForBlock(info) ~= currentType then remember(M.blockKey(info), currentType) end
end

-- The equipped tool did not suit this block: try the other one next (or none, when both were slow).
function M.learnMiss(info)
  if currentUniversal or currentType == "wood" or isCertain(info, string.lower(info.name)) then return nil end
  local key, prev = M.blockKey(info), M.toolKindForBlock(info)
  local other = currentType == "stone" and "soft" or "stone"
  if prev == "wood" or prev == "none" or prev ~= currentType then return nil end
  local t = trial[key]
  local kind = t and t[1] == currentType and "none" or other -- second miss in a row: neither tool suits right now
  if not t and next(trial) then -- keep the table small
    for k, v in pairs(trial) do if computer.uptime() >= v[2] then trial[k] = nil end end
  end
  trial[key] = { kind, computer.uptime() + TRIAL_SEC }
  return kind
end

-- Does the currently equipped 3x3 tool support Shift+Dig (sneaky=true) for 1x1 breaking?
-- Verified in bytecode: CoFH Hammers/Excavators & Thermal Fluxbore check isSneaking() natively;
-- GraviSuite Advanced Drill does not use sneak-left-click for 1x1.
function M.supportsSneak1x1()
  if currentAoe <= 1 then return true end
  local n = string.lower(currentName or "")
  if n:find("gravisuite", 1, true) or n:find("draconicevolution", 1, true) then
    return false
  end
  return true
end

-- Does the equipped tool break `kind` ("stone" | "soft") at full speed, i.e. also as a 3x3 neighbour?
function M.breaks(kind)
  return currentType == kind or (currentUniversal and (kind == "soft" or kind == "stone"))
end
function M.isUniversal() return currentUniversal end

-- Equip the exact right tool BEFORE swinging based on Geolyzer block info.
function M.prepareForBlock(info, minDurability, preferAoe)
  local kind = M.toolKindForBlock(info)
  if not kind then return true, "clear" end
  if kind == "bedrock" then return false, "bedrock" end
  if kind == "none" then return true, kind end
  if kind == "wood" then
    if M.hasKind("wood", minDurability) then
      M.equipKind("wood", minDurability, preferAoe)
    else
      M.equipKind("stone", minDurability, preferAoe)
    end
    return true, "wood"
  end
  if not M.equipKind(kind, minDurability, preferAoe) and kind == "soft" then
    M.worn = M.wornOut("soft") and "soft" or M.worn
    -- Fallback to stone tool (e.g. Fluxbore/Drill/Hammer) if no shovel/excavator present
    M.equipKind("stone", minDurability, preferAoe)
  end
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

local function setUniversal()
  local n = string.lower(currentName .. " " .. currentLabel)
  currentUniversal = currentType == "stone" and matchAny(n, UNIVERSAL_PATTERNS)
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

function M.hasController() return ic ~= nil end
function M.getCurrentType() return currentType end
function M.getCurrentAoe() return currentAoe end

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

function M.inspectEquipped()
  if not ic or not M.hasToolEquipped() then
    return false
  end
  local emptySlot = nil
  for slot = 1, invSize do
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
        currentName = stack.name or ""
        currentDamage = stack.damage or 0
        currentMaxDamage = stack.maxDamage or 0
        setUniversal()
      end
    end
    pcall(ic.equip)
  end
  robot.select(prev)
  return true
end

function M.scanInventory()
  toolSlots, lastMissing = {}, {}
  if not ic then return toolSlots end
  for slot = 1, invSize do
    if robot.count(slot) > 0 then
      local ok, stack = pcall(ic.getStackInInternalSlot, slot)
      if ok and stack then
        local kind, aoe = M.classifyItem(stack)
        if kind then
          toolSlots[slot] = {
            kind = kind,
            aoe = aoe,
            name = stack.name or "",
            label = stack.label or stack.name,
            damage = stack.damage or 0,
            maxDamage = stack.maxDamage or 0,
          }
        end
      end
    end
  end
  return toolSlots
end

function M.init()
  invSize = robot.inventorySize() or 16
  if component.isAvailable("inventory_controller") then
    ic = component.inventory_controller
  else
    ic = nil
  end
  M.inspectEquipped()
  M.scanInventory()
  loadLearned()
  return ic ~= nil
end

function M.slotCount() local n = 0; for _ in pairs(toolSlots) do n = n + 1 end; return n end
function M.isProtectedSlot(slot)
  return toolSlots[slot] ~= nil
end

local function findToolSlot(targetKind, minDurability, preferAoe)
  minDurability = minDurability or 0.04
  preferAoe = preferAoe or 3
  local bestSlot, bestInfo = nil, nil
  for slot, info in pairs(toolSlots) do
    if info.kind == targetKind and robot.count(slot) > 0 then
      local usable = true
      if info.maxDamage and info.maxDamage > 0 then
        local rem = 1.0 - ((info.damage or 0) / info.maxDamage)
        usable = (rem > minDurability)
      end
      if usable then
        if not bestInfo then
          bestSlot, bestInfo = slot, info
        else
          local infoMatch = (info.aoe == preferAoe)
          local bestMatch = (bestInfo.aoe == preferAoe)
          if infoMatch and not bestMatch then
            bestSlot, bestInfo = slot, info
          end
        end
      end
    end
  end
  return bestSlot, bestInfo
end

-- Is a tool of this kind on board, but only worn out ones? (call after equipKind failed)
function M.wornOut(kind)
  for slot, info in pairs(toolSlots) do if info.kind == kind and robot.count(slot) > 0 then return true end end
  return false
end

function M.equipKind(targetKind, minDurability, preferAoe, forceSwap)
  if not ic then return false end
  minDurability = minDurability or 0.04
  preferAoe = preferAoe or 3

  -- Hot path: durability()/select() cost a full tick each, so trust the tracked tool here;
  -- ensureHealthy() verifies the real durability every ~10 swings.
  if M.breaks(targetKind) and not forceSwap then
    -- If caller wants 1x1 and our 3x3 tool supports Shift+Dig (sneaky), keep it equipped (0-tick swap!)
    if currentAoe == preferAoe or (preferAoe == 1 and M.supportsSneak1x1()) then return true end
    local betterSlot, betterInfo = findToolSlot(targetKind, minDurability, preferAoe)
    if not betterSlot or betterInfo.aoe ~= preferAoe then return true end
  end

  local slot, info = findToolSlot(targetKind, minDurability, preferAoe)
  if not slot then
    if lastMissing[targetKind] and not forceSwap then return false end
    M.scanInventory()
    lastMissing[targetKind] = true
    slot, info = findToolSlot(targetKind, minDurability, preferAoe)
    if not slot then
      return false
    end
  end

  local prevDur = M.getDurability()
  local hadEquipped = M.hasToolEquipped()
  local prevInfo = nil
  if hadEquipped then
    local estDmg = currentDamage
    if prevDur and currentMaxDamage and currentMaxDamage > 0 then
      estDmg = math.floor((1.0 - prevDur) * currentMaxDamage + 0.5)
    end
    prevInfo = {
      kind = currentType,
      aoe = currentAoe,
      name = currentName,
      label = currentLabel,
      damage = estDmg,
      maxDamage = currentMaxDamage,
    }
  end

  local prevSlot = robot.select()
  robot.select(slot)
  local ok, swapped = pcall(ic.equip)
  robot.select(prevSlot)

  if ok and swapped then
    currentType = info.kind
    currentAoe = info.aoe or 1
    currentLabel = info.label or targetKind
    currentName = info.name or ""
    currentDamage = info.damage or 0
    currentMaxDamage = info.maxDamage or 0
    setUniversal()
    toolSlots[slot] = prevInfo
    return true
  end
  return false
end

function M.swapAlternate(minDurability, preferAoe)
  local alt = (currentType == "stone") and "soft" or "stone"
  return M.equipKind(alt, minDurability, preferAoe)
end

function M.hasKind(targetKind, minDurability, exactAoe)
  if currentType == targetKind and M.hasToolEquipped() then
    local dur = M.getDurability()
    if dur == nil or dur > (minDurability or 0.04) then
      if not exactAoe or currentAoe == exactAoe then
        return true
      end
    end
  end
  local slot, info = findToolSlot(targetKind, minDurability, exactAoe or 3)
  if not slot then return false end
  if exactAoe and info.aoe ~= exactAoe then return false end
  return true
end

function M.snapshotCounts()
  local counts = {}
  for slot = 1, invSize do
    counts[slot] = robot.count(slot)
  end
  return counts
end

-- Without a geolyzer the drops tell what a 3x3 swing did. Returns how many items came in, and the slot of the first.
function M.gained(before)
  local n, first = 0, nil
  for slot = 1, invSize do
    if not toolSlots[slot] then
      local d = robot.count(slot) - (before[slot] or 0)
      if d > 0 then n = n + d; first = first or slot end
    end
  end
  return n, first
end

-- Only one block came out of a 3x3 swing: take the tool that suits what was picked up. slow = it also took long,
-- so if this tool was the expected one, the expectation was wrong.
function M.adaptFromPickup(slot, slow, minDurability, preferAoe)
  if not ic or not slot or currentUniversal then return false end
  local ok, stack = pcall(ic.getStackInInternalSlot, slot)
  if not ok or not stack or not stack.name then return false end
  local info = { name = stack.name, metadata = stack.damage }
  local kind = M.toolKindForBlock(info)
  if slow and kind == currentType then kind = M.learnMiss(info) end
  if kind ~= "soft" and kind ~= "stone" or kind == currentType then return false end
  return M.equipKind(kind, minDurability, preferAoe)
end

function M.ensureHealthy(minDurability, preferAoe)
  minDurability = minDurability or 0.04
  local dur = M.getDurability()
  if dur == nil then
    if ic and not M.hasToolEquipped() then
      return M.equipKind("stone", minDurability, preferAoe, true) or M.equipKind("soft", minDurability, preferAoe, true)
    end
    return true
  end
  if dur > minDurability then
    return true
  end
  return M.equipKind(currentType, minDurability, preferAoe, true)
end

function M.toolPct()
  local dur = M.getDurability()
  if dur then
    return math.floor(dur * 100 + 0.5)
  end
  return M.hasToolEquipped() and 100 or 0
end

function M.statusText()
  local tag = (currentType == "soft") and "SHV" or ((currentType == "wood") and "AXE" or "HAM")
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
