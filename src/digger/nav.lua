-- MAXIM-ELECTRONICS // Navigation, Safe Digging & Home Dock Engine
-- Coordinate system: Home = (0, 0, 0), dir: 0=+X, 1=+Z, 2=-X, 3=-Z, y=vertical.

local robot = require("robot")
local computer = require("computer")
local component = require("component")
local sides = require("sides")

local M = {}

local DX = { [0] = 1, [1] = 0, [2] = -1, [3] = 0 }
local DZ = { [0] = 0, [1] = 1, [2] = 0, [3] = -1 }

M.pos = { x = 0, y = 0, z = 0 }
M.dir = 0
M.blocksDug = 0

local cfg = nil
local tools = nil
local onStepCallback = nil

function M.init(config, toolsMod, stepCb)
  cfg = config
  tools = toolsMod
  onStepCallback = stepCb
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

-- Check newly picked up item in currently selected slot to hint stone vs soft
local function maybeAdaptToolFromSwing(dt)
  if not tools or not tools.hasController() then return end
  if dt >= (cfg.slowSwingSec or 0.65) then
    tools.swapAlternate(cfg.minToolDurability)
  end
end

-- Core smart dig helper: handles gravel/sand, mobs, Hammer <-> Excavator auto-switch, bedrock
local function smartDig(detectFn, swingFn)
  local retries = 0
  local triedAlt = false

  while retries < 24 do
    local blocked, what = detectFn()
    if not blocked and what ~= "solid" and what ~= "entity" then
      return true, "clear"
    end

    local t0 = computer.uptime()
    local ok, reason = swingFn()
    local dt = computer.uptime() - t0

    if ok then
      M.blocksDug = M.blocksDug + 1
      maybeAdaptToolFromSwing(dt)
      triedAlt = false
      retries = retries + 1
      -- Re-check immediately in case of falling sand/gravel
      os.sleep(0)
    else
      if what == "entity" then
        os.sleep(0.25)
        retries = retries + 1
      elseif not triedAlt and tools and tools.hasController() then
        -- Current tool failed (e.g. Excavator on stone) -> swap to alternate tool
        triedAlt = true
        if not tools.swapAlternate(cfg.minToolDurability) then
          return false, "bedrock"
        end
      else
        -- Both tools failed on solid block -> bedrock / unbreakable / claim border
        return false, "bedrock"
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

-- Place a temporary bridge block below if hover limit is hit over a deep cave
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

function M.forward(canDig)
  for attempt = 1, 16 do
    local ok, reason = robot.forward()
    if ok then
      M.pos.x = M.pos.x + DX[M.dir]
      M.pos.z = M.pos.z + DZ[M.dir]
      if onStepCallback then onStepCallback() end
      return true
    end
    if canDig then
      local dug, derr = M.digForward()
      if not dug and derr == "bedrock" then
        return false, "bedrock"
      end
    else
      local blocked, what = robot.detect()
      if what == "entity" then
        robot.swing()
        os.sleep(0.25)
      elseif reason == "impossible move" and not cfg.hasHoverUpgrade then
        -- Hit flight height limit over a deep cave -> place 1 temp block below
        if not tryBridgeDown() then
          os.sleep(0.2)
        end
      else
        os.sleep(0.15)
      end
    end
  end
  return false, "blocked"
end

function M.up(canDig)
  for attempt = 1, 16 do
    local ok, reason = robot.up()
    if ok then
      M.pos.y = M.pos.y + 1
      if onStepCallback then onStepCallback() end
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
        os.sleep(0.25)
      else
        os.sleep(0.15)
      end
    end
  end
  return false, "blocked"
end

function M.down(canDig)
  for attempt = 1, 16 do
    local ok = robot.down()
    if ok then
      M.pos.y = M.pos.y - 1
      if onStepCallback then onStepCallback() end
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
        os.sleep(0.25)
      else
        os.sleep(0.15)
      end
    end
  end
  return false, "blocked"
end

function M.moveToXZ(tx, tz, canDig)
  while M.pos.x ~= tx do
    M.face((tx > M.pos.x) and 0 or 2)
    local ok, err = M.forward(canDig)
    if not ok then return false, err end
  end
  while M.pos.z ~= tz do
    M.face((tz > M.pos.z) and 1 or 3)
    local ok, err = M.forward(canDig)
    if not ok then return false, err end
  end
  return true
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

-- Safe Return-to-Home respecting OC limitFlightHeight=8 when no Hover Upgrade
function M.returnHome(bounds)
  if not cfg.hasHoverUpgrade and bounds and M.pos.y < -6 then
    -- Walk to outer solid wall at current Y before climbing
    local wallX = bounds.minX
    local wallZ = math.max(bounds.minZ, math.min(bounds.maxZ, M.pos.z))
    M.moveToXZ(wallX, wallZ, true)
    M.moveToY(0, true)
    M.moveToXZ(0, 0, true)
  else
    M.moveToY(0, true)
    M.moveToXZ(0, 0, true)
  end
  M.face(0)
  return true
end

-- Return from Home back to working coordinates
function M.goToWork(target, bounds)
  if not cfg.hasHoverUpgrade and bounds and target.y < -6 then
    -- Walk along top to outer wall, descend hugging wall, then walk to target
    local wallX = bounds.minX
    local wallZ = math.max(bounds.minZ, math.min(bounds.maxZ, target.z))
    M.moveToXZ(wallX, wallZ, true)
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

-- Dump all non-tool items into the Home Station chest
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
