-- MAXIM-ELECTRONICS // Tools & Swings v5.0
-- Which tool is on board, which one a block needs, and the swing itself.
-- Facts read from the mods' code (OpenComputers 1.8.10, CoFHCore 4.6.6):
--   * a hammer/excavator always digs 3x3 when it suits the centre block. Shift does NOT help: the robot lets go of it
--     before the block breaks. The only ways to take one single block are a 1x1 tool or the hammer on soft ground.
--   * a fast tool (Efficiency) breaks soft blocks at once, inside the click. The robot's fake player still looks south
--     then, whatever the robot faces: a swing to the east or west would cut lengthwise, 3 long, 3 high and only 1 wide.
--     North, south, up and down are right, and so is every block that takes longer. So the robot holds Shift to the east
--     and west (strike): what breaks at once is then just the one block, and everything else a true 3x3. See M.thin().
--   * a tool that does not suit the centre block takes only that one, ~8x slower; an excavator cannot break rock at all.
--   * CoFH tools go by the block's material, which no component reports (harvestTool may be missing or wrong on mod
--     blocks). The swing time gives it away; what was learned per block is kept on disk.
--   * swings cost next to no energy, geo.analyze costs 10 (a move 15): blocks are only identified when it matters.

local component = require("component")
local computer = require("computer")
local robot = require("robot")
local sides = require("sides")
local os = require("os")

local M = {}
local geo = nil

local ic = nil
local invSize = 16
local currentType = "stone" -- "stone" | "soft" | "wood" | "unknown"
local currentAoe = 1        -- 3 for 3x3 tools (Hammer/Excavator/Fluxbore), 1 for 1x1 tools
local currentLabel = "TOOL"
local currentName = ""
local currentDamage = 0
local currentMaxDamage = 0
local currentUniversal = false
local currentEff = 0        -- level of its Efficiency enchantment
local used = 0              -- blocks dug since the durability of this tool was read
local lastMissing = {}      -- kind -> true: no such tool on board (avoids rescanning the inventory every swing)
local LEARN_PATH = "/maxim/digger_blocks.txt"
local LEARN_HEAD = "#2\n"    -- files without it come from versions that learned wrong things: start over
local learned, learnedCount = {}, 0 -- block key -> "stone" | "soft": proven by a fast swing, kept on disk
local trial = {}            -- block key -> { kind, until }: what the last slow swing suggests, only for a while
local TRIAL_SEC = 300
local minDur = 0.04         -- a tool with less durability left is worn out (cfg.minToolDurability)
M.worn = nil                -- "soft" | "stone": this tool is on board but worn out (the digger goes home for a new one)
local toolSlots = {}        -- slot -> { kind, aoe, name, label, damage, maxDamage }
local once = {}             -- tool kind -> { breaks this hardness at once, needs longer for this one, the same by the time a swing took }
M.swings = 0
M.heading = function() return 0 end -- the direction the robot faces (nav.lua)
M.eastSure = false          -- true: from the compass. false: guessed from the number of items, so do not rely on it at the border
M.edges = 0                 -- swings that were not made because they would have reached out of the task
M.fence = function() return true, true, true end -- nav.lua: would a 3x3 swing to this side reach out of the task? | lengthwise? | is its middle outside?
M.eastWest = nil            -- robot directions 0/2 (0) or 1/3 (1) are the world's east and west (nil = not known yet)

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

-- Is it certain which tool this block needs? (vanilla, or proven by a swing)
local function isSure(info)
  local name = string.lower(info.name or "")
  return isCertain(info, name) or name:find("leaves", 1, true) ~= nil or learned[M.blockKey(info)] ~= nil
end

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

-- Does the equipped tool break `kind` ("stone" | "soft") at full speed, i.e. also as a 3x3 neighbour?
function M.breaks(kind)
  return currentType == kind or (currentUniversal and (kind == "soft" or kind == "stone"))
end
function M.isUniversal() return currentUniversal end

-- Take the right tool for a block of this kind into the hand
function M.prepare(kind, minDurability)
  if kind == "none" or kind == nil then return true end
  if kind == "tough" then kind = "stone" end
  if kind == "wood" then return M.hasKind("wood", minDurability) and M.equipKind("wood", minDurability) or M.equipKind("stone", minDurability) end
  if M.equipKind(kind, minDurability) then return true end
  if kind == "soft" then
    M.worn = M.wornOut("soft") and "soft" or M.worn
    return M.equipKind("stone", minDurability) -- no shovel/excavator on board: anything else still digs, only slower
  end
  if kind == "stone" and M.wornOut("stone") then M.worn = "stone" end
  return false
end

local function matchAny(str, list)
  for i = 1, #list do
    if str:find(list[i], 1, true) then
      return true
    end
  end
  return false
end

-- Level of the Efficiency enchantment
local function efficiency(stack)
  for _, e in pairs(type(stack.enchantments) == "table" and stack.enchantments or {}) do
    if type(e) == "table" and e.name == "enchantment.digging" then return tonumber(e.level) or 0 end
  end
  return 0
end

-- What to expect of a tool: speed = 5..13 of the material, + level^2 + 1; at once = speed of 30 x hardness. Swings correct it.
local function expect(kind, eff)
  local o = once[kind]
  if o and o.eff == eff then return end
  local plus = eff > 0 and eff * eff + 1 or 0
  once[kind] = { (5 + plus) / 30, (13 + plus) / 30, nil, eff = eff }
end

local function setUniversal()
  local n = string.lower(currentName .. " " .. currentLabel)
  currentUniversal = currentType == "stone" and matchAny(n, UNIVERSAL_PATTERNS)
  if not currentUniversal then expect(currentType, currentEff) -- (nobody knows how fast a drill is)
  elseif not once.stone or once.stone.eff then once.stone = {} end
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
  used = 0
  if ok and type(dur) == "number" then
    currentDamage = math.floor((1 - dur) * currentMaxDamage + 0.5)
    return dur
  end
  return nil
end

-- Time to read the durability again? It takes a tick, and a block wears a tool down by one point at most.
function M.checkDue()
  local left = currentMaxDamage > 0 and currentMaxDamage * (1 - minDur) - currentDamage or 1000
  return used >= math.max(60, math.min(1000, left / 2))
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
        currentEff = efficiency(stack)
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
            eff = efficiency(stack),
          }
          if not once[kind] then expect(kind, toolSlots[slot].eff) end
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
  geo = component.isAvailable("geolyzer") and component.geolyzer or nil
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
  minDurability = minDurability or minDur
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

-- 3 if a 3x3 tool for this kind is on board, else 1 (leaves and logs always go one by one)
function M.aoeFor(kind)
  if kind ~= "soft" and kind ~= "stone" then return 1 end
  if M.breaks(kind) and currentAoe == 3 then return 3 end
  local _, info = findToolSlot(kind, minDur, 3)
  return info and info.aoe or 1
end

-- Can one single block of this kind be taken? With a 1x1 tool (a pickaxe digs dirt too), or with the hammer on soft ground
function M.canSingle(kind)
  if M.atOnce(kind) then return true end
  if kind ~= "soft" and kind ~= "stone" or M.hasKind(kind, minDur, 1) or M.hasKind("stone", minDur, 1) then return true end
  return kind == "soft" and not currentUniversal and M.hasKind("stone", minDur)
end

-- Is a tool of this kind on board, but only worn out ones?
function M.wornOut(kind)
  if M.breaks(kind) or findToolSlot(kind, minDur) then return false end
  for slot, info in pairs(toolSlots) do if info.kind == kind and robot.count(slot) > 0 then return true end end
  return false
end

function M.equipKind(targetKind, minDurability, preferAoe, forceSwap)
  if not ic then return false end
  minDurability = minDurability or minDur
  preferAoe = preferAoe or 3

  -- Hot path: durability()/select() cost a full tick each, so trust the tracked tool here;
  -- ensureHealthy() verifies the real durability every ~10 swings.
  if M.breaks(targetKind) and not forceSwap then
    if currentAoe == preferAoe then return true end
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

  -- Two calls = two ticks per change: what the other tool looks like is known (checkDue), and it does not matter which
  -- slot stays selected. (An empty hand leaves an empty slot, and findToolSlot() looks for that.)
  local prevInfo = {
    kind = currentType,
    aoe = currentAoe,
    name = currentName,
    label = currentLabel,
    damage = currentDamage,
    maxDamage = currentMaxDamage,
    eff = currentEff,
    used = used,
  }
  robot.select(slot)
  local ok, swapped = pcall(ic.equip)

  if ok and swapped then
    currentType = info.kind
    currentAoe = info.aoe or 1
    currentLabel = info.label or targetKind
    currentName = info.name or ""
    currentDamage = info.damage or 0
    currentMaxDamage = info.maxDamage or 0
    used, currentEff = info.used or 0, info.eff or 0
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
  if currentType == targetKind and currentLabel ~= "TOOL" and (not exactAoe or currentAoe == exactAoe) then
    if currentMaxDamage == 0 or 1 - currentDamage / currentMaxDamage > (minDurability or minDur) then return true end
  end
  local slot, info = findToolSlot(targetKind, minDurability, exactAoe or 3)
  if not slot then return false end
  if exactAoe and info.aoe ~= exactAoe then return false end
  return true
end

-------------------------------------------------------------------------------
-- What the scanner calls "hardness" is all it can see. The blocks identified so far tell what a hardness means.
local classes = { { 0.5, "soft" }, { 0.6, "soft" }, { 1.5, "stone" }, { 3, "stone" } } -- { hardness, kind, doubt }

-- Second result: a block of the other kind could look like this too
local function classOf(h, tol)
  local best, bd = nil, tol
  for i = 1, #classes do
    local d = math.abs(classes[i][1] - h)
    if d <= bd then best, bd = classes[i], d end
  end
  if best then
    for i = 1, #classes do
      if classes[i][2] ~= best[2] and math.abs(classes[i][1] - h) <= tol then return best, true end
    end
  end
  return best, false
end

-- Most likely kind of a block the scanner saw, its hardness, and is that good enough to swing at it? (No: a hardness never
-- met before, or one that needed another tool last time. "two" = yes, but another kind fits as well.) tol = scan noise at that distance
function M.kindOf(h, tol)
  local c, two = classOf(h, tol)
  if c then return c[2], c[1], not c[3] and (two and "two" or true) end
  return h < 1.05 and "soft" or "stone", h, false
end

local function noteClass(h, kind)
  for i = 1, #classes do
    if classes[i][1] == h then classes[i][2], classes[i][3] = kind, nil return end
  end
  if #classes >= 24 then table.remove(classes, 5) end -- (the first four are the ordinary ground)
  classes[#classes + 1] = { h, kind }
end

function M.analyze(side)
  if not geo then return nil end
  local ok, info = pcall(geo.analyze, side)
  return (ok and type(info) == "table") and info or nil
end

-- Everything on board. count() is a direct call: no time, no energy. A 3x3 swing that brought in as many items as there
-- were blocks left nothing behind, so nobody has to look.
function M.items()
  local n = 0
  for slot = 1, invSize do n = n + robot.count(slot) end
  return n
end

-- What came in since the last call of gain(0): the number of blocks that surely stand behind it. Stone, dirt or ore blocks
-- come one by one, but one block of redstone, coal or clay may give 1 to 30 items: those count as one block, and
-- M.vague says that the number is only the least it can have been.
M.oneEach = nil -- function(slot, was): does this item come exactly one per block? (loot.lua)
M.vague = false
local held = {}
local function gain(start)
  local n = 0
  M.vague = false
  for slot = 1, invSize do
    local c = robot.count(slot)
    local more = c - (held[slot] or 0)
    if not start and more > 0 then
      if M.oneEach and not M.oneEach(slot, held[slot]) then M.vague = true; more = 1 end
    end
    n = n + more
    held[slot] = c
  end
  return n
end

local SWING = { [sides.front] = robot.swing, [sides.up] = robot.swingUp, [sides.down] = robot.swingDown }
M.onLearn = nil -- function(info, kind): a mod block turned out to need another tool
function M.setMinDurability(d) minDur = d or minDur end

-- Does a swing at the front in direction d take less than the 3x3: just the middle block (or lengthwise, as long as the
-- robot does not know where east is)? h = hardness of the middle block (the scanner is off by up to 0.07), unsure = its
-- kind is not certain.
-- true | false | nil = cannot tell yet: the next swing of that sort shows it (learnCut)
function M.thin(d, kind, h, unsure)
  if M.eastWest and d % 2 ~= M.eastWest or h and h > 10 then return false end
  if unsure then
    local a, b = M.thin(d, "soft", h or 0.4), M.thin(d, "stone", h or 0.4)
    if a == b and (h or a == false) then return a end
    return nil
  end
  local o = once[currentUniversal and "stone" or kind]
  h = h or kind == "soft" and 0.6 or 1.5
  local lo, hi = o and o[1], o and math.min(o[2] or 99, o[3] or 99)
  if hi == 99 or lo and hi and hi <= lo then hi = nil end
  local off = lo and hi and math.min(0.1, (hi - lo) / 2) or 0.1
  if hi and h >= hi - off then return false end
  if lo and h <= lo + off then return M.eastWest and true or nil end
  return nil
end

-- Does the tool for this kind break such a block at once? true | false | nil = not known yet
function M.atOnce(kind, h)
  local o = once[currentUniversal and "stone" or kind]
  h = h or kind == "soft" and 0.6 or 1.5
  if o and h >= math.min(o[2] or 99, o[3] or 99) then return false end
  return o and o[1] and h <= o[1] + 0.05 or nil
end

-- Without a compass: a lengthwise cut takes 8 blocks at most (the robot itself stands in the ninth place). So 9 items from
-- blocks that break at once mean that d is north or south. Three times the same (clay drops 4) is certain.
-- Three times 6 where 9 should come in: the guess was wrong.
local proofs, proofDir, against = 0, nil, 0
function M.proveEast(d, got)
  if M.eastSure or M.shifted or M.slow or got ~= 9 and got ~= 6 or currentUniversal or currentAoe ~= 3 or not M.atOnce(currentType) then return end
  if got == 6 then
    against = M.eastWest and M.eastWest ~= d % 2 and against + 1 or 0
    if against >= 3 then M.eastWest, against = d % 2, 0 end
    return
  end
  against = 0
  if proofDir ~= d % 2 then proofs, proofDir = 0, d % 2 end
  proofs = proofs + 1
  if proofs >= 3 then M.eastWest, M.eastSure = (d + 1) % 2, true end
end

-- "Forward" is another direction now (d = by how many quarter turns)
function M.turned(d)
  proofs = 0
  if M.eastWest then M.eastWest = (M.eastWest + d) % 2 end
end

-- What a swing in direction d has shown: long = it took less than the 3x3. The number of items may be right by chance, so three
-- swings in a row have to say the same before anything changes.
function M.learnCut(d, kind, h, long)
  kind = currentUniversal and "stone" or kind
  h = h or kind == "soft" and 0.6 or 1.5
  if long and M.eastWest and M.eastWest ~= d % 2 then return end
  local o = once[kind] or {}
  once[kind] = o
  -- Votes of this axis: v > 0: so many swings said less, < 0: across; at = the hardness they were about. (Counted for each
  -- axis: the long lanes of a snake must not wipe out what its few steps to the side have shown)
  local e = o[d % 2 + 4] or { v = 0, at = h }
  o[d % 2 + 4] = e
  if M.thin(d, kind, h) == long then -- as expected. Is it a contradiction to those votes?
    if e.v > 0 and not long and h <= e.at or e.v < 0 and long and h >= e.at then e.v = 0 end
    return
  end
  if long and e.v <= 0 or not long and e.v >= 0 then e.v, e.at = 0, h end
  e.v, e.at = e.v + (long and 1 or -1), long and math.max(e.at, h) or math.min(e.at, h)
  if math.abs(e.v) < 3 then return end
  e.v = 0
  if long then
    M.eastWest, o[1], o[2], o[3] = d % 2, math.max(o[1] or 0, h), o[2] and o[2] > h and o[2] or nil, o[3] and o[3] > h and o[3] or nil
  elseif M.eastWest == d % 2 then
    o[2] = math.min(o[2] or h, h)
    if o[1] and o[1] >= h then o[1] = nil end
  elseif not M.eastWest and o[1] and h <= o[1] then M.eastWest = (d + 1) % 2 end
end

-- One swing. h = hardness the scanner saw there (nil = unknown: use the tool in the hand), sure = its kind is certain.
-- single = take only this one block. Every swing of the robot goes through here, and none ever breaks a block outside the
-- task: where the 3x3 would reach out of it (M.fence) only the middle block is taken, or nothing ("edge"). Returns
--   "dug", items, suited (false = wrong tool: only the centre broke; nil = cannot tell), hardness | "air" | "entity"
--   "bedrock" | "hard" (our tools cannot break it) | "edge" (single: only a 3x3 tool on board for it)
function M.strike(side, h, sure, single)
  local r, got, suited, hard = M.swing(side, h, sure, single)
  if r == "hard" and M.worn then r = "entity" end -- nothing wrong with the block: wait, a new tool is fetched right away
  if r == "edge" then M.edges = M.edges + 1 end
  return r, got, suited, hard
end

function M.swing(side, h, sure, single)
  local across, long, all = M.fence(side)
  if all then return "edge" end
  single = single or across
  M.single = single -- (for the bookkeeping)
  local info, kind = nil, nil
  if h and sure then kind = M.kindOf(h, 0.05) end
  if kind and single and not M.hasKind(kind, minDur, 1) then kind = nil end -- hammer on dirt = one block, but on stone 3x3: be sure
  if kind then
  elseif (h or single) and geo then
    info = M.analyze(side)
    if info then
      kind = M.toolKindForBlock(info)
      if not kind then return "air" end
      if kind == "bedrock" then return kind end
      noteClass(info.hardness or 0, kind)
      h = info.hardness
    end
  elseif h then kind = M.kindOf(h, 0.05) end
  -- Never lengthwise to the east or west. Where is east, nobody knows? Then not where it would reach out of the task.
  local shift = side == sides.front and (M.eastWest and M.heading() % 2 == M.eastWest or not M.eastSure and long)
  M.shifted = shift
  if single then
    if kind and M.hasKind(kind, minDur, 1) then M.equipKind(kind, minDur, 1)
    elseif M.hasKind("stone", minDur, 1) then M.equipKind("stone", minDur, 1)
    elseif info and M.atOnce(kind, h) and M.equipKind(kind, minDur) then shift = true -- broken before the robot lets go of Shift
    elseif not info or kind == "stone" or not isSure(info) then return "edge", kind
    elseif kind ~= "soft" then M.prepare(kind, minDur) -- (leaves, logs: a tool that does not suit takes one block)
    elseif not M.equipKind("stone", minDur) or currentUniversal then return "edge", kind end -- the hammer on dirt: one block
  elseif kind then M.prepare(kind, minDur) end

  for attempt = 1, 3 do
    gain(true)
    local t0 = computer.uptime()
    local ok, what = SWING[side](nil, shift)
    if ok then
      if what == "entity" then os.sleep(0.2); return "entity" end
      local dt, got, suited = computer.uptime() - t0, gain(), nil
      M.slow = dt >= 0.24 -- certainly not broken at once
      used, M.swings = used + math.max(1, got), M.swings + 1
      if h and (kind == "soft" or kind == "stone") then suited = M.judge({ hardness = h }, dt) end
      if got >= 5 and currentAoe == 3 then suited = true end
      if M.slow and suited then -- the time tells how fast the tool is, and so what it breaks at once
        local c, h = currentUniversal and "stone" or currentType, h or currentType == "soft" and 0.6 or 2
        once[c] = once[c] or {}
        once[c][3] = h / math.max(1, math.floor(dt * 20 + 0.5) - 3)
        if once[c][1] and once[c][1] >= h then once[c][1] = nil end
      end
      if single and shift and got > 1 and currentAoe == 3 and once[kind] then once[kind][1] = nil end -- not at once after all
      if single then suited = nil
      elseif info and suited == false then
        local k = M.learnMiss(info)
        if k then noteClass(h, k); if M.onLearn then M.onLearn(info, k) end end
      elseif info and suited then
        if attempt > 1 then M.learnHit(info) else M.learnGood(info) end
      elseif suited == false then
        local c = classOf(h, 0.05)
        if c then c[3] = true end -- another block of the same hardness: identify the next one
      end
      return "dug", got, suited, h
    end
    if what == "air" or what == "liquid" or what == nil then return "air" end
    -- This tool cannot break it. An excavator in front of rock is normal; anything else is looked at first.
    if single then return "edge" end
    local c = h and not info and classOf(h, 0.05)
    if c then c[3] = true end
    if attempt == 1 and currentType ~= "stone" and M.equipKind("stone", minDur) then kind = "stone"
    elseif not info and geo then
      info = M.analyze(side)
      kind = info and M.toolKindForBlock(info)
      if info and not kind then return "air" end
      if kind == "bedrock" then return kind end
      if not kind or M.breaks(kind) or not M.equipKind(kind, minDur) then if not M.swapAlternate(minDur) then break end end
    elseif not M.swapAlternate(minDur) then break end
  end
  if currentType ~= "stone" and M.wornOut("stone") then M.worn = "stone" end
  return "hard"
end

-- Put the block from this slot in front of / above / below the robot (it needs a neighbour block to stick to)
local PLACE = { [sides.front] = robot.place, [sides.up] = robot.placeUp, [sides.down] = robot.placeDown }
function M.place(side, slot)
  robot.select(slot)
  return PLACE[side]() and true or false
end

function M.detectDown() local solid, what = robot.detectDown(); return solid and what ~= "entity" end

-- No scanner: the item that came out of a slow or poor swing tells which tool suits the ground here
function M.adapt(before, slow)
  if not ic or currentUniversal then return end
  for slot = 1, invSize do
    if not toolSlots[slot] and robot.count(slot) > (before[slot] or 0) then
      local ok, stack = pcall(ic.getStackInInternalSlot, slot)
      if ok and stack and stack.name then
        local info = { name = stack.name, metadata = stack.damage }
        local kind = M.toolKindForBlock(info)
        if slow and kind == currentType then kind = M.learnMiss(info) end
        if (kind == "soft" or kind == "stone") and kind ~= currentType then M.equipKind(kind, minDur) end
      end
      return
    end
  end
end
function M.counts()
  local c = {}
  for slot = 1, invSize do c[slot] = robot.count(slot) end
  return c
end

function M.ensureHealthy(minDurability, preferAoe)
  minDurability = minDurability or minDur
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
