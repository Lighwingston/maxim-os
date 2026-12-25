-- MAXIM-ELECTRONICS // Loot Filter v2.2
-- A robot cannot choose what it picks up: every swing collects all drops. So junk is thrown out again in the pit when the
-- robot is really full, everything in one go (0.5 s per stack) - far cheaper than carrying it home.
-- Full stacks go first (a full stack cannot join anything), then what has not grown for a while (STALE swings: the robot has
-- left that kind of ground), then the oldest. What is being dug right now stays: it would need a slot again at once.
-- On some servers things on the ground join new drops and come back that way. If junk comes back, it is taken to the dock
-- and thrown there, and if the server does not let a robot throw things at all, it goes into the chest: M.mode.
-- Every item has a type: ore (gems, dusts, crystals...), stone, soil, plant, or other. Which types are kept, and which item
-- ids in any case, is set on the robot (keep.lua). As long as nothing is set: ores, and anything unknown (logged once).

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
-- After those, in this order ("mossy cobblestone" is stone)
local PARTS = {
  { "stone", { "stone", "cobble", "granite", "diorite", "andesite", "marble", "basalt", "slate", "shale", "gneiss", "schist", "chalk", "rock",
    "netherrack", "tuff", "calcite" } },
  { "plant", { "sapling", "leaves", "seeds", "flower", "mushroom", "planks", "fence", "torch", "rail", "moss", "azalea", "vine", "roots" } },
  { "soil", { "dirt", "gravel", "sand", "clay", "grass", "mycelium", "podzol", "snow", "ice", "mud", "soil", "peat", "terracotta", "flint" } },
}
local PLANT_WORDS = { log = true, logs = true, wood = true }
local USEFUL_ORES = { "^ore", "^gem", "^dust", "^crystal", "^ingot", "^nugget" }

local cfg, tools, onUnknown = nil, nil, nil
local invSize = 16
local verdicts = {}  -- slot -> { item id, is it junk }; valid while the slot is not empty
local reported = {}

function M.init(config, toolsMod, unknownFn)
  cfg, tools, onUnknown = config, toolsMod, unknownFn
  tools.oneEach = function(slot, was) return M.counts(slot, was) end
  invSize = robot.inventorySize() or 16
  verdicts, reported = {}, {}
end

local DEFAULT = { ore = true, other = true }
M.types, M.ids = { ore = true, other = true }, {} -- type -> kept? | ids that are always kept

function M.setKeep(list)
  list = type(list) == "table" and list or {}
  M.types = type(list.types) == "table" and list.types or { ore = true, other = true }
  M.ids = type(list.ids) == "table" and list.ids or {}
  verdicts = {}
end

-- Nothing changed: only ores (and unknown things) are kept
function M.isDefault()
  local t = M.types
  return #M.ids == 0 and t.ore and t.other and not (t.stone or t.soil or t.plant) and true or false
end

-- Is it on the list? "mod:item" | "mod:item:3" (only that damage value) | "mod:*" | "item" of any mod | the displayed name
local function listed(name, label, damage)
  local short = name:match(":(.+)$") or name
  for i = 1, #M.ids do
    local id = M.ids[i]
    if id == name or id == short or id == label or id == name .. ":" .. damage then return true end
    if id:sub(-1) == "*" and #id > 1 and name:sub(1, #id - 1) == id:sub(1, -2) then return true end
  end
  return false
end

local function typeOf(stack, name, label)
  for _, ore in pairs(type(stack.oreNames) == "table" and stack.oreNames or {}) do -- only if the server exposes them
    for i = 1, #USEFUL_ORES do if tostring(ore):find(USEFUL_ORES[i]) then return "ore" end end
  end
  local text = (name:match(":(.+)$") or name) .. " " .. label -- the mod's own name must not decide
  for w in text:gmatch("%a+") do if USEFUL_WORDS[w] then return "ore" end end
  for i = 1, #USEFUL_PARTS do if text:find(USEFUL_PARTS[i], 1, true) then return "ore" end end
  for w in text:gmatch("%a+") do if PLANT_WORDS[w] then return "plant" end end
  for t = 1, #PARTS do
    for i = 1, #PARTS[t][2] do if text:find(PARTS[t][2][i], 1, true) then return PARTS[t][1] end end
  end
  return "other"
end

-- "useful" | "junk" | "unknown" (kept). The ids come first, then the types. The two lists in config.lua still count;
-- trashItems does not apply to a type that was switched to KEEP (it names cobblestone and dirt by default).
function M.classify(stack)
  local name, label = string.lower(stack.name or ""), string.lower(stack.label or "")
  if listed(name, label, math.floor(stack.damage or 0)) then return "useful" end
  if cfg.keepItems and (cfg.keepItems[stack.name] or cfg.keepItems[stack.label]) then return "useful" end
  local t = typeOf(stack, name, label)
  if cfg.trashItems and (cfg.trashItems[stack.name] or cfg.trashItems[stack.label]) and not (M.types[t] and not DEFAULT[t]) then return "junk" end
  return M.types[t] and (t == "other" and "unknown" or "useful") or "junk"
end

-- Does a block always give exactly one of this item? Stone, soil and ore blocks do; gems, dusts, coal or clay do not.
local function oneEach(stack)
  local name, label = string.lower(stack.name or ""), string.lower(stack.label or "")
  local text, t = (name:match(":(.+)$") or name) .. " " .. label, typeOf(stack, name, label)
  if t == "stone" or t == "soil" then return not text:find("ball", 1, true) end
  for w in text:gmatch("%a+") do if w == "ore" or w == "ores" then return not text:find("dust", 1, true) end end
  return PLANT_WORDS[text:match("%a+")] == true
end

local function look(slot, ic)
  if not verdicts[slot] then
    local ok, stack = pcall(ic.getStackInInternalSlot, slot)
    if not ok or type(stack) ~= "table" or not stack.name then return nil end
    local v = M.classify(stack)
    if v == "unknown" and not reported[stack.name] then
      reported[stack.name] = true
      if onUnknown then onUnknown(stack.label or stack.name) end
    end
    verdicts[slot] = { stack.name, v == "junk", oneEach(stack), typeOf(stack, string.lower(stack.name), string.lower(stack.label or "")) }
  end
  return verdicts[slot]
end
-- For tools.lua: is what has just come into this slot one item per block? was = how many there were before
function M.counts(slot, was)
  if not component.isAvailable("inventory_controller") then return true end
  if (was or 0) == 0 then verdicts[slot] = nil end
  local v = look(slot, component.inventory_controller)
  return not v or v[3]
end
local function isJunk(slot, ic) local v = look(slot, ic); return v and v[2] or false end

-- Blocks the robot places itself: as a bridge over a cave, or in the middle of a wall so that a 3x3 swing takes the rest
-- of that kind (miner.lua). { kind, hardness }
local FILLER = { ["minecraft:cobblestone"] = { "stone", 2 }, ["minecraft:stone"] = { "stone", 1.5 }, ["minecraft:netherrack"] = { "stone", 0.4 }, ["minecraft:dirt"] = { "soft", 0.5 } }

-- Slot with a filler block of this kind and its hardness, or nil. Costs a tick only for slots not looked at before.
function M.filler(kind)
  if not component.isAvailable("inventory_controller") then return nil end
  for slot = 1, invSize do
    if robot.count(slot) == 0 then verdicts[slot] = nil
    elseif not tools.isProtectedSlot(slot) then
      local v = look(slot, component.inventory_controller)
      local f = v and FILLER[v[1]]
      if f and f[1] == kind then return slot, f[2] end
    end
  end
end

-- A block to stop water or lava with: other stone first (cobblestone is needed for digging), then cobblestone, then dirt.
-- Returns the slot, its kind and hardness, or nil. sure = only what is certainly a block
function M.plug(sure)
  if not component.isAvailable("inventory_controller") then return nil end
  local best, rank = nil, 0
  for slot = 1, invSize do
    if robot.count(slot) == 0 then verdicts[slot] = nil
    elseif not tools.isProtectedSlot(slot) then
      local v = look(slot, component.inventory_controller)
      local f = v and FILLER[v[1]]
      local r = not v and 0 or f and (f[1] == "stone" and 2 or 1) or not sure and v[2] and v[3] and v[4] == "stone" and (v.no or 0) < 3 and 3 or 0
      if r > rank then best, rank = slot, r end
    end
  end
  if not best then return nil end
  local f = FILLER[verdicts[best][1]]
  return best, f and f[1] or "stone", f and f[2] or 1.5
end

-- How many of them are on board?
function M.plugs()
  local n = 0
  for slot = 1, invSize do
    local v = robot.count(slot) > 0 and not tools.isProtectedSlot(slot) and look(slot, component.inventory_controller)
    if v and (FILLER[v[1]] or v[2] and v[3] and v[4] == "stone" and (v.no or 0) < 3) then n = n + robot.count(slot) end
  end
  return n
end

-- It could not be placed (n times): perhaps this is not a block
function M.noPlug(slot, n)
  local v = verdicts[slot]
  if v and not FILLER[v[1]] then v.no = (v.no or 0) + n end
end

-- After placing a block from this slot: is it empty (or was it not what it seemed), look again before the next use.
function M.used(slot, ok) if not ok or robot.count(slot) == 0 then verdicts[slot] = nil end end

-- What is being dug right now needs its slot again with the next swing, so the robot remembers when each stack last grew.
local STALE = 40             -- swings
local had, grown, now = {}, {}, 0
local last, back             -- (makeRoom)
M.useful = 0                 -- slots with things for the chest
M.waste = 0                  -- since the last trip home: small stacks thrown only a few swings after the last time

-- After every step: look at all slots (direct calls: no time). swings = how many the robot has made. Returns the free slots
function M.watch(swings)
  local free = 0
  now = swings
  for slot = 1, invSize do
    local n = robot.count(slot)
    if n == 0 then free = free + 1 end
    if n > (had[slot] or 0) then grown[slot] = swings end
    had[slot] = n
  end
  return free
end

local extra = 0 -- more stacks of stone that stay on board: there are n leaks to close
function M.reserve(n) extra = n > 0 and math.min(math.ceil(n / 64) + 1, math.floor(invSize / 4)) or 0 end

-- Throw junk out: all full stacks, then what has not been dug for a while, then the oldest until `room` slots are free
-- (nil = everything). One stack of filler blocks per kind stays on board. Returns the number of stacks thrown.
local function throw(room, fn)
  local ic = component.inventory_controller
  local list, keep, most, free, spare = {}, {}, {}, 0, room and extra or 0
  M.useful = 0
  for slot = 1, invSize do
    local n = robot.count(slot)
    if n == 0 then verdicts[slot] = nil; free = free + 1
    elseif not tools.isProtectedSlot(slot) and isJunk(slot, ic) then
      local f = FILLER[look(slot, ic)[1]]
      if f and n > (most[f[1]] or 0) then keep[f[1]], most[f[1]] = slot, n end
      list[#list + 1] = { slot, robot.space(slot) == 0 and -1 or grown[slot] or 0 }
    elseif not tools.isProtectedSlot(slot) then M.useful = M.useful + 1 end
  end
  table.sort(list, function(a, b) return a[2] < b[2] end)
  local before, dropped = tools.items(), 0
  for i = 1, #list do
    local slot = list[i][1]
    local v = spare > 0 and slot ~= keep.stone and slot ~= keep.soft and look(slot, ic)
    if v and v[3] and v[4] == "stone" and (v.no or 0) < 3 then spare = spare - 1
    elseif slot ~= keep.stone and slot ~= keep.soft and (not room or free < room or list[i][2] < now - STALE) then
      robot.select(slot)
      if fn() then
        if list[i][2] >= 0 and last and now - last[2] < 10 then M.waste = M.waste + 1 end
        dropped, free = dropped + 1, free + 1
        verdicts[slot] = nil
        if dropped == 1 and tools.items() >= before then M.mode = "chest"; verdicts = {}; return 0 end -- it was given back
      end
    end
  end
  return dropped
end

M.mode = "pit" -- where the junk goes: "pit" | "dock" | "chest"
last, back = nil, 0 -- junk on board after the last time and the swings until then; how often it came back

local function junkItems() -- (without what one block gives several of)
  local n = 0
  for slot in pairs(M.junk()) do
    if not verdicts[slot][1]:find("ball", 1, true) then n = n + robot.count(slot) end
  end
  return n
end

-- The robot is full: throw junk out here. swings = how many the robot has made so far
function M.makeRoom(swings)
  if M.mode ~= "pit" or not component.isAvailable("inventory_controller") then return end
  local have = junkItems()
  if last then -- full again after a few swings, with more junk than they can bring in: it came back
    local n = swings - last[2]
    back = n < 12 and have - last[1] > n * 9 + math.max(16, last[3] / 2) and back + 1 or 0
    if back >= 2 then M.mode = "dock"; return end
  end
  throw(math.max(6, math.floor(invSize / 3)), robot.dropDown)
  local left = junkItems()
  last = { left, swings, have - left }
end

-- Everything out: at the end of a job, or at the dock (fn = robot.drop, away from the pit)
function M.dropAll(fn)
  if M.mode == "chest" or not component.isAvailable("inventory_controller") then return 0 end
  last = nil
  return throw(nil, fn or robot.dropDown)
end

-- The same to the front. false = there is a wall
function M.dropAhead()
  if robot.detect() then return false end
  M.dropAll(robot.drop)
  return true
end

-- All slots with junk. What was dug on the way home stays on board and is thrown out in the pit, not into the chest.
function M.junk()
  local out, ic = {}, component.isAvailable("inventory_controller") and component.inventory_controller
  for slot = 1, ic and invSize or 0 do
    if robot.count(slot) > 0 and not tools.isProtectedSlot(slot) and isJunk(slot, ic) then out[slot] = true end
  end
  return out
end

function M.reset() verdicts, last, M.waste = {}, nil, 0 end

return M
