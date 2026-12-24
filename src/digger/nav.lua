-- MAXIM-ELECTRONICS // Navigation, Fast Digging & Home Dock Engine v2.0
-- Coordinate system: Home = (0, 0, 0), dir: 0=+X, 1=+Z, 2=-X, 3=-Z, y=vertical.

local robot = require("robot")
local computer = require("computer")
local component = require("component")

local M = {}

local DX = { [0] = 1, [1] = 0, [2] = -1, [3] = 0 }
local DZ = { [0] = 0, [1] = 1, [2] = 0, [3] = -1 }

M.pos = { x = 0, y = 0, z = 0 }
M.dir = 0
M.blocksDug = 0
M.lastMoveDug = false

local cfg = nil
local tools = nil

function M.init(config, toolsMod)
  cfg = config
  tools = toolsMod
end

function M.setPose(x, y, z, dir)
  M.pos.x = x or 0
  M.pos.y = y or 0
  M.pos.z = z or 0
  M.dir = (dir or 0) % 4
end

function M.getPose()
  return { x = M.pos.x, y = M.pos.y, z = M.pos.z, dir = M.dir }
end

function M.dirName(d)
  d = (d ~= nil) and d or M.dir
  if d == 0 then return "+X" end
  if d == 1 then return "+Z" end
  if d == 2 then return "-X" end
  return "-Z"
end

function M.turnLeft()
  robot.turnLeft()
  M.dir = (M.dir + 3) % 4
end

function M.turnRight()
  robot.turnRight()
  M.dir = (M.dir + 1) % 4
end

function M.face(targetDir)
  targetDir = targetDir % 4
  local diff = (targetDir - M.dir) % 4
  if diff == 1 then
    M.turnRight()
  elseif diff == 2 then
    M.turnRight()
    M.turnRight()
  elseif diff == 3 then
    M.turnLeft()
  end
end

-- Smart dig helper: skips air immediately, handles gravel/sand/mobs, auto-swaps Hammer <-> Excavator
-- Includes anti-ping-pong guard so hard ores (Obsidian/Uranium) never endlessly swap tools.
local function smartDig(detectFn, swingFn)
  local blocked, what = detectFn()
  if not blocked and what ~= "solid" and what ~= "entity" then
    return true, "clear"
  end

  local retries = 0
  local triedAlt = false
  local swappedSlow = false

  while retries < 24 do
    local prevCounts = (tools and tools.hasController()) and tools.snapshotCounts() or nil
    local t0 = computer.uptime()
    local ok = swingFn()
    local dt = computer.uptime() - t0

    if ok then
      local aoe = (tools and tools.getCurrentAoe() == 3) and 9 or 1
      M.blocksDug = M.blocksDug + aoe
      local adapted = false
      if prevCounts then
        adapted = tools.adaptFromPickup(prevCounts, cfg.minToolDurability)
      end
      if not adapted and not swappedSlow and dt >= (cfg.slowSwingSec or 1.25) and tools and tools.hasController() then
        swappedSlow = true
        tools.swapAlternate(cfg.minToolDurability)
      end
      triedAlt = false
      retries = retries + 1
      blocked, what = detectFn()
      if not blocked and what ~= "solid" and what ~= "entity" then
        return true, "dug"
      end
    else
      if what == "entity" then
        os.sleep(0.2)
        retries = retries + 1
      elseif not triedAlt and tools and tools.hasController() then
        triedAlt = true
        if not tools.swapAlternate(cfg.minToolDurability) then
          return false, "bedrock"
        end
      else
        return false, "bedrock"
      end
      blocked, what = detectFn()
      if not blocked and what ~= "solid" and what ~= "entity" then
        return true, "clear"
      end
    end
  end

  return false, "stuck"
end

function M.digForward()
  return smartDig(robot.detect, robot.swing)
end

function M.digUp()
  return smartDig(robot.detectUp, robot.swingUp)
end

function M.digDown()
  return smartDig(robot.detectDown, robot.swingDown)
end

-- Smart vertical cleanup after stepping into a cell in 3x3 mode:
-- If our 3x3 tool just swept this column forward (M.lastMoveDug == true), any block
-- STILL detected directly above or below MUST be the opposite material (e.g., dirt/gravel
-- left behind by a 3x3 Hammer, or stone left behind by a 3x3 Excavator).
-- Pre-swap BEFORE swinging so we clear the entire 3x3 patch in 1 swing, then restore
-- the forward tool if solid rock/dirt waits ahead.
function M.digVerticalAfterForward(wantUp, wantDown, isAoe3)
  local hasUp = wantUp and select(1, robot.detectUp())
  local hasDown = wantDown and select(1, robot.detectDown())
  if not hasUp and not hasDown then
    return true, "clear"
  end

  local preSwapped = false
  local prevKind = nil
  if isAoe3 and M.lastMoveDug and tools and tools.hasController() then
    prevKind = tools.getCurrentType()
    local alt = (prevKind == "stone") and "soft" or "stone"
    if tools.hasKind(alt, cfg.minToolDurability) then
      if tools.equipKind(alt, cfg.minToolDurability) then
        preSwapped = true
      end
    end
  end

  if hasUp then
    M.digUp()
  end

  local okD, errD = true, "clear"
  if hasDown then
    okD, errD = M.digDown()
  end

  -- Restore forward lane tool immediately if we pre-swapped and a block is ahead
  if preSwapped and prevKind and tools.getCurrentType() ~= prevKind then
    local ahead = robot.detect()
    if ahead then
      tools.equipKind(prevKind, cfg.minToolDurability)
    end
  end

  return okD, errD
end

-- Place 1 temporary block below if hover flight limit is reached over a deep cave
local function tryBridgeDown()
  if not component.isAvailable("inventory_controller") then return false end
  local ic = component.inventory_controller
  local prev = robot.select()
  local size = robot.inventorySize()
  for slot = 1, size do
    if not (tools and tools.isProtectedSlot(slot)) then
      local ok, stack = pcall(ic.getStackInInternalSlot, slot)
      if ok and stack and stack.size and stack.size > 0 then
        local name = string.lower(stack.name or "")
        if name == "minecraft:cobblestone" or name == "minecraft:dirt" or name == "minecraft:stone" then
          robot.select(slot)
          local placed = robot.placeDown()
          robot.select(prev)
          if placed then return true end
        end
      end
    end
  end
  robot.select(prev)
  return false
end

-- Fast forward: moves immediately if clear, digs only when blocked
function M.forward(canDig)
  local didDig = false
  for _ = 1, 16 do
    local ok, reason = robot.forward()
    if ok then
      M.pos.x = M.pos.x + DX[M.dir]
      M.pos.z = M.pos.z + DZ[M.dir]
      M.lastMoveDug = didDig
      return true
    end
    if reason == "impossible move" and not cfg.hasHoverUpgrade then
      tryBridgeDown()
    elseif canDig then
      local dug, derr = M.digForward()
      if derr == "dug" then didDig = true end
      if not dug and derr == "bedrock" then
        M.lastMoveDug = didDig
        return false, "bedrock"
      end
    else
      local _, what = robot.detect()
      if what == "entity" then
        robot.swing()
        os.sleep(0.2)
      else
        os.sleep(0.1)
      end
    end
  end
  M.lastMoveDug = didDig
  return false, "blocked"
end

function M.up(canDig)
  for _ = 1, 16 do
    local ok = robot.up()
    if ok then
      M.pos.y = M.pos.y + 1
      return true
    end
    if canDig then
      local dug, derr = M.digUp()
      if not dug and derr == "bedrock" then
        return false, "bedrock"
      end
    else
      local _, what = robot.detectUp()
      if what == "entity" then
        robot.swingUp()
        os.sleep(0.2)
      else
        os.sleep(0.1)
      end
    end
  end
  return false, "blocked"
end

function M.down(canDig)
  for _ = 1, 16 do
    local ok = robot.down()
    if ok then
      M.pos.y = M.pos.y - 1
      return true
    end
    if canDig then
      local dug, derr = M.digDown()
      if not dug and derr == "bedrock" then
        return false, "bedrock"
      end
    else
      local _, what = robot.detectDown()
      if what == "entity" then
        robot.swingDown()
        os.sleep(0.2)
      else
        os.sleep(0.1)
      end
    end
  end
  return false, "blocked"
end

function M.moveToXZ(tx, tz, canDig)
  -- Move along currently-aligned axis first to minimize turns
  local alignedX = (M.dir == 0 and tx > M.pos.x) or (M.dir == 2 and tx < M.pos.x)
  local alignedZ = (M.dir == 1 and tz > M.pos.z) or (M.dir == 3 and tz < M.pos.z)

  local function moveX()
    while M.pos.x ~= tx do
      M.face((tx > M.pos.x) and 0 or 2)
      local ok, err = M.forward(canDig)
      if not ok then return false, err end
    end
    return true
  end

  local function moveZ()
    while M.pos.z ~= tz do
      M.face((tz > M.pos.z) and 1 or 3)
      local ok, err = M.forward(canDig)
      if not ok then return false, err end
    end
    return true
  end

  if alignedZ and not alignedX then
    local ok, err = moveZ()
    if not ok then return false, err end
    return moveX()
  end
  local ok, err = moveX()
  if not ok then return false, err end
  return moveZ()
end

function M.moveToY(ty, canDig)
  while M.pos.y < ty do
    local ok, err = M.up(canDig)
    if not ok then return false, err end
  end
  while M.pos.y > ty do
    local ok, err = M.down(canDig)
    if not ok then return false, err end
  end
  return true
end

-- Clamp (x, z) to the safe inner box [minX+1..maxX-1, minZ+1..maxZ-1] when 3x3 AoE is active,
-- guaranteeing vertical climbs/descents can NEVER dig outside the requested WxL bounds.
local function safeInnerXZ(x, z, bounds, isAoe3)
  if not bounds then return x, z end
  local loX, hiX = bounds.minX, bounds.maxX
  local loZ, hiZ = bounds.minZ, bounds.maxZ
  if isAoe3 and bounds.width >= 3 then
    loX, hiX = bounds.minX + 1, bounds.maxX - 1
  end
  if isAoe3 and bounds.length >= 3 then
    loZ, hiZ = bounds.minZ + 1, bounds.maxZ - 1
  end
  return math.max(loX, math.min(hiX, x)), math.max(loZ, math.min(hiZ, z))
end

-- Find nearest safe-inner wall coordinate for hoverless vertical climbing
local function nearestWallXZ(x, z, bounds, isAoe3)
  local loX, hiX = bounds.minX, bounds.maxX
  local loZ, hiZ = bounds.minZ, bounds.maxZ
  if isAoe3 and bounds.width >= 3 then
    loX, hiX = bounds.minX + 1, bounds.maxX - 1
  end
  if isAoe3 and bounds.length >= 3 then
    loZ, hiZ = bounds.minZ + 1, bounds.maxZ - 1
  end
  local dMinX = math.abs(x - loX)
  local dMaxX = math.abs(x - hiX)
  local dMinZ = math.abs(z - loZ)
  local dMaxZ = math.abs(z - hiZ)
  local best = math.min(dMinX, dMaxX, dMinZ, dMaxZ)
  local cx = math.max(loX, math.min(hiX, x))
  local cz = math.max(loZ, math.min(hiZ, z))
  if best == dMinX then return loX, cz end
  if best == dMaxX then return hiX, cz end
  if best == dMinZ then return cx, loZ end
  return cx, hiZ
end

-- Safe Return-to-Home:
-- ALL vertical climbing happens strictly inside safeInnerXZ so a 3x3 tool can NEVER
-- punch through the outer wall (fixes 17x17 over-dig on 16x16 areas).
-- Final surface step to (0, 0, 0) at Y=0 uses canDig=false to protect Home Chest/Charger.
function M.returnHome(bounds, isAoe3)
  if M.pos.y < 0 then
    local sx, sz
    if not cfg.hasHoverUpgrade and bounds and M.pos.y < -6 then
      sx, sz = nearestWallXZ(M.pos.x, M.pos.z, bounds, isAoe3)
    else
      sx, sz = safeInnerXZ(0, 0, bounds, isAoe3)
    end
    M.moveToXZ(sx, sz, true)
    M.moveToY(0, true)
    M.moveToXZ(0, 0, false)
  else
    M.moveToY(0, true)
    M.moveToXZ(0, 0, false)
  end
  M.face(0)
  return true
end

-- Safe Go-to-Work:
-- When descending from Home (0,0,0) into a downward pit, always step along clear surface Y=0
-- into the safe inner box FIRST so 3x3 downward swings stay 100% inside [minX..maxX, minZ..maxZ].
function M.goToWork(target, bounds, isAoe3)
  if M.pos.y == 0 and M.pos.x == 0 and M.pos.z == 0 and target.y < 0 then
    local sx, sz = safeInnerXZ(0, 0, bounds, isAoe3)
    if sx ~= 0 or sz ~= 0 then
      M.moveToXZ(sx, sz, false)
    end
    M.moveToY(target.y, true)
    M.moveToXZ(target.x, target.z, true)
  elseif not cfg.hasHoverUpgrade and bounds and target.y < -6 and M.pos.y > target.y + 6 then
    local wx, wz = nearestWallXZ(target.x, target.z, bounds, isAoe3)
    M.moveToXZ(wx, wz, true)
    M.moveToY(target.y, true)
    M.moveToXZ(target.x, target.z, true)
  else
    M.moveToXZ(target.x, target.z, true)
    M.moveToY(target.y, true)
  end
  if target.dir ~= nil then
    M.face(target.dir)
  end
  return true
end

-- Inventory helpers
function M.freeSlots()
  local free = 0
  local size = robot.inventorySize()
  for slot = 1, size do
    if robot.count(slot) == 0 then
      free = free + 1
    end
  end
  return free
end

function M.usedSlots()
  return robot.inventorySize() - M.freeSlots()
end

function M.dropJunk()
  if not component.isAvailable("inventory_controller") then return 0 end
  local ic = component.inventory_controller
  local dropped = 0
  local prev = robot.select()
  local size = robot.inventorySize()
  for slot = 1, size do
    if not (tools and tools.isProtectedSlot(slot)) and robot.count(slot) > 0 then
      local ok, stack = pcall(ic.getStackInInternalSlot, slot)
      if ok and stack and stack.name and cfg.trashItems[stack.name] then
        robot.select(slot)
        if robot.dropDown() then
          dropped = dropped + 1
        end
      end
    end
  end
  robot.select(prev)
  return dropped
end

function M.dumpToChest()
  local side = cfg.chestSide or "back"
  local dropFn = robot.drop
  if side == "up" then
    dropFn = robot.dropUp
  elseif side == "down" then
    dropFn = robot.dropDown
  elseif side == "back" then
    M.face(2)
  elseif side == "left" then
    M.face(3)
  elseif side == "right" then
    M.face(1)
  else
    M.face(0)
  end

  local dumped = 0
  local prev = robot.select()
  local size = robot.inventorySize()
  for slot = 1, size do
    if not (tools and tools.isProtectedSlot(slot)) and robot.count(slot) > 0 then
      robot.select(slot)
      if dropFn() then
        dumped = dumped + 1
      end
    end
  end
  robot.select(prev)
  M.face(0)
  return dumped
end

return M
