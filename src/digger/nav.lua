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

-- Find nearest solid boundary wall for hoverless vertical climbing
local function nearestWallXZ(x, z, bounds)
  local dMinX = math.abs(x - bounds.minX)
  local dMaxX = math.abs(x - bounds.maxX)
  local dMinZ = math.abs(z - bounds.minZ)
  local dMaxZ = math.abs(z - bounds.maxZ)
  local best = math.min(dMinX, dMaxX, dMinZ, dMaxZ)
  local cx = math.max(bounds.minX, math.min(bounds.maxX, x))
  local cz = math.max(bounds.minZ, math.min(bounds.maxZ, z))
  if best == dMinX then return bounds.minX, cz end
  if best == dMaxX then return bounds.maxX, cz end
  if best == dMinZ then return cx, bounds.minZ end
  return cx, bounds.maxZ
end

-- Safe Return-to-Home:
-- With Hover Upgrade: fly straight to shaft (0, y, 0) and climb to (0, 0, 0).
-- Without Hover Upgrade: climb nearest solid boundary wall up to Y=0 (surface), then walk to (0,0,0)
-- without digging horizontally at Y=0 so Home Chest/Charger are never broken.
function M.returnHome(bounds)
  if M.pos.y < 0 then
    if not cfg.hasHoverUpgrade and bounds and M.pos.y < -6 then
      local wx, wz = nearestWallXZ(M.pos.x, M.pos.z, bounds)
      M.moveToXZ(wx, wz, true)
      M.moveToY(0, true)
      M.moveToXZ(0, 0, false)
    else
      M.moveToXZ(0, 0, true)
      M.moveToY(0, true)
    end
  else
    M.moveToY(0, true)
    M.moveToXZ(0, 0, false)
  end
  M.face(0)
  return true
end

-- Safe Go-to-Work:
-- When descending from Home (0,0,0) into a downward pit:
-- - If 3x3 AoE and Home (0,0) sits on a corner/edge of bounds, step inward along surface Y=0
--   to target's inner column FIRST so swinging down never breaks blocks outside the corner.
-- - Otherwise descend straight down Home shaft (0,0,0) to protect Y=0 dock blocks.
function M.goToWork(target, bounds, isAoe3)
  if M.pos.y == 0 and M.pos.x == 0 and M.pos.z == 0 and target.y < 0 then
    local onEdge = bounds and (0 == bounds.minX or 0 == bounds.maxX or 0 == bounds.minZ or 0 == bounds.maxZ)
    if isAoe3 and onEdge then
      -- Move horizontally along clear Y=0 surface into the inner starting column before descending
      M.moveToXZ(target.x, target.z, false)
      M.moveToY(target.y, true)
    else
      M.moveToY(target.y, true)
      M.moveToXZ(target.x, target.z, true)
    end
  elseif not cfg.hasHoverUpgrade and bounds and target.y < -6 and M.pos.y > target.y + 6 then
    local wx, wz = nearestWallXZ(target.x, target.z, bounds)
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
