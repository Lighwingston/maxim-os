-- MAXIM-ELECTRONICS // Loot Filter v1.0
-- A robot cannot choose what it picks up: every swing collects all drops. So junk is thrown out again in the pit,
-- a whole stack per call (0.5 s), and only when slots run short - far cheaper than carrying it home.
-- Useful = ores, gems, dusts, crystals...; junk = stone, dirt, sand...; anything unknown is KEPT and logged once.

local robot = require("robot")
local component = require("component")
local sides = require("sides")

local M = {}

-- Whole words of the item id / label ("iron_ore" -> iron, ore), so "more" or "forest" never match "ore"
local USEFUL_WORDS = {}
for w in ([[ore ores gem gems dust dusts crystal crystals shard shards ingot ingots nugget nuggets cluster raw
  coal lignite diamond emerald redstone lapis quartz glowstone certus fluix apatite amber ruby sapphire peridot
  uranium iridium draconium]]):gmatch("%S+") do USEFUL_WORDS[w] = true end
-- Parts of the id / label, checked after the useful words
local USEFUL_PARTS = { "sky_stone", "skystone", "sky stone" }
local JUNK_PARTS = {
  "stone", "cobble", "dirt", "gravel", "sand", "clay", "grass", "mycelium", "podzol", "snow", "ice", "mud", "soil", "peat",
  "granite", "diorite", "andesite", "marble", "limestone", "basalt", "slate", "shale", "gneiss", "schist", "chalk", "rock",
  "netherrack", "terracotta", "flint", "sapling", "leaves", "seeds", "flower", "mushroom", "planks", "fence", "torch", "rail",
  "moss", "tuff", "calcite", "azalea", "vine", "roots",
}
local JUNK_WORDS = { log = true, logs = true, wood = true }
local USEFUL_ORES = { "^ore", "^gem", "^dust", "^crystal", "^ingot", "^nugget" }

local cfg, tools, onUnknown = nil, nil, nil
local invSize = 16
local verdicts = {}  -- slot -> true (junk) | false (keep); valid while the slot is not empty
local reported = {}

function M.init(config, toolsMod, unknownFn)
  cfg, tools, onUnknown = config, toolsMod, unknownFn
  invSize = robot.inventorySize() or 16
  verdicts, reported = {}, {}
end

-- "useful" | "junk" | "unknown". config.lua has the last word: keepItems first, then trashItems.
function M.classify(stack)
  local name, label = string.lower(stack.name or ""), string.lower(stack.label or "")
  if cfg.keepItems and (cfg.keepItems[stack.name] or cfg.keepItems[stack.label]) then return "useful" end
  if cfg.trashItems and (cfg.trashItems[stack.name] or cfg.trashItems[stack.label]) then return "junk" end
  for _, ore in pairs(type(stack.oreNames) == "table" and stack.oreNames or {}) do -- only if the server exposes them
    for i = 1, #USEFUL_ORES do if tostring(ore):find(USEFUL_ORES[i]) then return "useful" end end
  end
  local id = name:match(":(.+)$") or name -- the mod's own name must not decide
  local text = id .. " " .. label
  for w in text:gmatch("%a+") do if USEFUL_WORDS[w] then return "useful" end end
  for i = 1, #USEFUL_PARTS do if text:find(USEFUL_PARTS[i], 1, true) then return "useful" end end
  for w in text:gmatch("%a+") do if JUNK_WORDS[w] then return "junk" end end
  for i = 1, #JUNK_PARTS do if text:find(JUNK_PARTS[i], 1, true) then return "junk" end end
  return "unknown"
end

local function isJunk(slot, ic)
  if verdicts[slot] == nil then
    local ok, stack = pcall(ic.getStackInInternalSlot, slot)
    if not ok or type(stack) ~= "table" or not stack.name then return false end
    local v = M.classify(stack)
    if v == "unknown" and not reported[stack.name] then
      reported[stack.name] = true
      if onUnknown then onUnknown(stack.label or stack.name) end
    end
    verdicts[slot] = (v == "junk") and (stack.name) or false
  end
  return verdicts[slot]
end

-- Blocks the robot places itself: as a bridge over a cave, or in the middle of a wall so that a 3x3 swing takes the rest
-- of that kind (miner.lua). { kind, hardness }
local FILLER = { ["minecraft:cobblestone"] = { "stone", 2 }, ["minecraft:stone"] = { "stone", 1.5 }, ["minecraft:netherrack"] = { "stone", 0.4 }, ["minecraft:dirt"] = { "soft", 0.5 } }

-- Slot with a filler block of this kind and its hardness, or nil. Costs a tick only for slots not looked at before.
function M.filler(kind)
  if not component.isAvailable("inventory_controller") then return nil end
  for slot = 1, invSize do
    if robot.count(slot) == 0 then verdicts[slot] = nil
    elseif not tools.isProtectedSlot(slot) then
      local f = FILLER[isJunk(slot, component.inventory_controller)]
      if f and f[1] == kind then return slot, f[2] end
    end
  end
end

-- After placing a block from this slot: is it empty (or was it not what it seemed), look again before the next use.
function M.used(slot, ok) if not ok or robot.count(slot) == 0 then verdicts[slot] = nil end end

-- Throw junk out. all = false: full stacks only (most room per 0.5 s). One stack of filler blocks per kind stays on
-- board. Returns the number of stacks thrown.
function M.dropJunk(all)
  if not component.isAvailable("inventory_controller") then return 0 end
  local ic = component.inventory_controller
  local dropped, prev, keep, most = 0, nil, {}, {}
  for slot = 1, invSize do -- the biggest filler stacks stay
    local n = robot.count(slot)
    if n == 0 then verdicts[slot] = nil
    elseif not tools.isProtectedSlot(slot) then
      local f = FILLER[isJunk(slot, ic)]
      if f and n > (most[f[1]] or 0) then keep[f[1]], most[f[1]] = slot, n end
    end
  end
  M.kept = {}
  for _, slot in pairs(keep) do M.kept[slot] = true end
  for slot = 1, invSize do
    if not M.kept[slot] and robot.count(slot) > 0 and not tools.isProtectedSlot(slot) then
      if isJunk(slot, ic) and (all or robot.space(slot) == 0) then
        prev = prev or robot.select()
        robot.select(slot)
        if robot.dropDown() then dropped = dropped + 1; verdicts[slot] = nil end
      end
    end
  end
  if prev then robot.select(prev) end
  return dropped
end

-- All slots with junk. What was dug on the way home stays on board and is thrown out in the pit, not into the chest.
function M.junk()
  local out, ic = {}, component.isAvailable("inventory_controller") and component.inventory_controller
  for slot = 1, ic and invSize or 0 do
    if robot.count(slot) > 0 and not tools.isProtectedSlot(slot) and isJunk(slot, ic) then out[slot] = true end
  end
  return out
end

M.kept = {} -- slots with filler blocks that stay on board
function M.reset() verdicts, M.kept = {}, {} end

return M
