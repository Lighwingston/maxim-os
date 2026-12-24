-- MAXIM-ELECTRONICS // Navigation, Geolyzer 6-Side Vision & Safe Digging v3.0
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
M.lastMoveDug = false

local cfg = nil
local tools = nil
local geo = nil

function M.init(config, toolsMod)
  cfg = config
  tools = toolsMod
  if component.isAvailable("geolyzer") then
    geo = component.geolyzer
  else
    geo = nil
  end
end

function M.hasGeolyzer()
  return geo ~= nil
end

-- Safe Geolyzer analyze on any robot-relative side (0 turns, zero noise)
function M.analyze(side)
  if not geo then return nil end
  local ok, info = pcall(geo.analyze, side)
  if ok and type(info) == "table" then
    return info
  end
  return nil
end

-- Convert absolute target compass direction (0..3) into robot-relative side
function M.relSide(targetDir)
  local diff = (targetDir - M.dir) % 4
  if diff == 0 then return sides.front end
  if diff == 1 then return sides.right end
  if diff == 2 then return sides.back end
  return sides.left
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

-- Smart dig helper:
-- With Geolyzer: inspects block BEFORE swinging -> instant bedrock skip + exact Hammer/Excavator pre-equip!
-- Without Geolyzer: falls back to pickup-based & swing-time tool adaptation.
local function smartDig(side, detectFn, swingFn)
  if geo then
    local info = M.analyze(side)
    local kind = tools and tools.toolKindForBlock(info) or nil
    if not kind then
      -- Check for entity blocking even when block is air
      local blocked, what = detectFn()
      if not blocked and what ~= "entity" then
        return true, "clear"
      end
    elseif kind == "bedrock" then
      return false, "bedrock"
    end
  else
    local blocked, what = detectFn()
    if not blocked and what ~= "solid" and what ~= "entity" then
      return true, "clear"
    end
  end

  local retries = 0
  local triedAlt = false
  local swappedSlow = false

  while retries < 24 do
    -- With Geolyzer: always equip the EXACT right tool BEFORE every swing
    if geo and tools then
      local info = M.analyze(side)
      local prepOk, prepKind = tools.prepareForBlock(info, cfg.minToolDurability)
      if not prepOk and prepKind == "bedrock" then
        return false, "bedrock"
      end
      if prepKind == "clear" then
        local blocked, what = detectFn()
        if not blocked and what ~= "entity" then
          return true, (retries > 0) and "dug" or "clear"
        end
      end
    end

    local prevCounts = (not geo and tools and tools.hasController()) and tools.snapshotCounts() or nil
    local t0 = computer.uptime()
    local ok = swingFn()
    local dt = computer.uptime() - t0

    if ok then
      local aoe = (tools and tools.getCurrentAoe() == 3) and 9 or 1
      M.blocksDug = M.blocksDug + aoe
      if prevCounts then
        local adapted = tools.adaptFromPickup(prevCounts, cfg.minToolDurability)
        if not adapted and not swappedSlow and dt >= (cfg.slowSwingSec or 1.25) then
          swappedSlow = true
          tools.swapAlternate(cfg.minToolDurability)
        end
      end
      triedAlt = false
      retries = retries + 1

      -- Re-check immediately (handles falling sand/gravel cleanly)
      local blocked, what = detectFn()
      if not blocked and what ~= "solid" and what ~= "entity" then
        return true, "dug"
      end
    else
      local _, what = detectFn()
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
      local blocked2, what2 = detectFn()
      if not blocked2 and what2 ~= "solid" and what2 ~= "entity" then
        return true, "clear"
      end
    end
  end

  return false, "stuck"
end

function M.digForward()
  return smartDig(sides.front, robot.detect, robot.swing)
end

function M.digUp()
  return smartDig(sides.up, robot.detectUp, robot.swingUp)
end

function M.digDown()
  return smartDig(sides.down, robot.detectDown, robot.swingDown)
end

-- Inspect a compass direction (0..3) using Geolyzer WITHOUT turning first.
-- Only turns and digs if a breakable solid block is actually present!
local function digDirectionIfSolid(targetDir)
  if geo then
    local info = M.analyze(M.relSide(targetDir))
    local kind = tools and tools.toolKindForBlock(info) or nil
    if not kind then
      return true, "clear"
    end
    if kind == "bedrock" then
      return false, "bedrock"
    end
    -- Pre-equip exact tool before turning
    tools.prepareForBlock(info, cfg.minToolDurability)
    M.face(targetDir)
    return M.digForward()
  end
  -- Fallback without Geolyzer
  M.face(targetDir)
  return M.digForward()
end

-- Complete 3x3 cell cleaner using Geolyzer 6-side zero-turn vision:
-- 1. Checks UP and DOWN (pre-equips exact tool via Geolyzer, 0 wasted swings).
-- 2. In 3x3 mode with Geolyzer: checks LEFT and RIGHT of the lane WITHOUT TURNING!
--    If air -> 0 turns, 0 swings. If leftover dirt/stone -> equips exact tool, turns, 1 swing!
-- 3. At lane ends (stepMin/stepMax): checks end-cap wall via Geolyzer WITHOUT TURNING;
--    only turns & swings if solid blocks remain.
function M.cleanCell(plan, tx, tz, wantUp, wantDown, skipBackCap)
  local bedrockHit = false
  local isAoe3 = (plan.aoe == 3)

  -- 1) Vertical cleanup (Up / Down)
  if geo then
    if wantUp then
      local okU, errU = M.digUp()
      if not okU and errU == "bedrock" then bedrockHit = true end
    end
    if wantDown then
      local okD, errD = M.digDown()
      if not okD and errD == "bedrock" then bedrockHit = true end
    end
  else
    -- Non-Geolyzer deductive pre-swap fallback
    local hasUp = wantUp and select(1, robot.detectUp())
    local hasDown = wantDown and select(1, robot.detectDown())
    if hasUp or hasDown then
      local preSwapped = false
      local prevKind = nil
      if isAoe3 and M.lastMoveDug and tools and tools.hasController() then
        prevKind = tools.getCurrentType()
        local alt = (prevKind == "stone") and "soft" or "stone"
        if tools.hasKind(alt, cfg.minToolDurability) and tools.equipKind(alt, cfg.minToolDurability) then
          preSwapped = true
        end
      end
      if hasUp then M.digUp() end
      if hasDown then
        local okD, errD = M.digDown()
        if not okD and errD == "bedrock" then bedrockHit = true end
      end
      if preSwapped and prevKind and tools.getCurrentType() ~= prevKind and robot.detect() then
        tools.equipKind(prevKind, cfg.minToolDurability)
      end
    end
  end

  if not isAoe3 then
    return not bedrockHit, bedrockHit and "bedrock" or "ok"
  end

  -- 2) Geolyzer zero-turn side inspection: catches ANY dirt/stone left on left/right of 3x3 lane!
  -- Because tx/tz are strictly inside [min+1..max-1], both cross neighbors are guaranteed in bounds.
  if geo then
    local posCross = (plan.axis == "x") and 1 or 0
    local negCross = (plan.axis == "x") and 3 or 2
    local okN, errN = digDirectionIfSolid(negCross)
    if not okN and errN == "bedrock" then bedrockHit = true end
    local okP, errP = digDirectionIfSolid(posCross)
    if not okP and errP == "bedrock" then bedrockHit = true end
  end

  -- 3) End-cap walls at walkMin / walkMax (zero turns if already air via Geolyzer!)
  local posAxis = (plan.axis == "x") and 0 or 1
  local negAxis = (plan.axis == "x") and 2 or 3
  local coord = (plan.axis == "x") and tx or tz

  if not skipBackCap then
    if coord == plan.stepMin and plan.capNeg then
      local okC, errC = digDirectionIfSolid(negAxis)
      if not okC and errC == "bedrock" then bedrockHit = true end
    end
    if coord == plan.stepMax and plan.capPos then
      local okC, errC = digDirectionIfSolid(posAxis)
      if not okC and errC == "bedrock" then bedrockHit = true end
    end
  end

  return not bedrockHit, bedrockHit and "bedrock" or "ok"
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

-- Fast forward: moves immediately if clear, digs with exact tool only when blocked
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

-- Clamp (x, z) to safe inner box [minX+1..maxX-1, minZ+1..maxZ-1] when 3x3 AoE is active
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
