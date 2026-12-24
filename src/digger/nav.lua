-- MAXIM-ELECTRONICS // Compact Core Navigation & Digging v5.1 (~12 KB)
-- Delegates 3D Geolyzer radar to lazy-loaded `radar.lua` to keep 512KB RAM compile peaks tiny!

local robot = require("robot")
local computer = require("computer")
local component = require("component")
local sides = require("sides")
local os = require("os")
local tasks = require("tasks")

local M = {}

local DX = { [0] = 1, [1] = 0, [2] = -1, [3] = 0 }
local DZ = { [0] = 0, [1] = 1, [2] = 0, [3] = -1 }

M.pos = { x = 0, y = 0, z = 0 }
M.dir = 0
M.blocksDug = 0
M.lastMoveDug = false

local cfg, tools, geo, radar = nil, nil, nil, nil
local invSize = 16

local function getRadar()
  if not geo then return nil end
  if not radar then
    computer.freeMemory()
    local ok, mod = pcall(require, "radar")
    if ok and mod then
      radar = mod
      radar.init(cfg, tools, M)
    end
  end
  return radar
end

function M.releaseRadar()
  radar = nil
  package.loaded["radar"] = nil
  computer.freeMemory()
end

function M.init(config, toolsMod)
  cfg = config
  tools = toolsMod
  invSize = robot.inventorySize() or 16
  geo = component.isAvailable("geolyzer") and component.geolyzer or nil
  radar = nil
end

function M.hasGeolyzer() return geo ~= nil end
function M.isCompassCalibrated() return radar ~= nil and radar.isCalibrated() end
function M.calibrateCompass() local r = getRadar(); return r ~= nil and r.calibrateCompass() or false end
function M.calibrateCompassByMove() local r = getRadar(); return r ~= nil and r.calibrateCompassByMove() or false end
function M.scanPassGrid(plan, passInfo, skipGrid) local r = getRadar(); return r and r.scanPassGrid(plan, passInfo, skipGrid) or nil end
function M.cellHasSolid(g, plan, passInfo, tx, tz, isS, isE, dir)
  local r = getRadar()
  return r and r.cellHasSolid(g, plan, passInfo, tx, tz, isS, isE, dir) or true
end
function M.cleanPassLeftovers(plan, passInfo, onStatus, initGrid)
  local r = getRadar()
  if not r then return 0, 0 end
  return r.cleanPassLeftovers(plan, passInfo, onStatus, initGrid)
end

function M.analyze(side)
  if not geo then return nil end
  local ok, info = pcall(geo.analyze, side)
  return (ok and type(info) == "table") and info or nil
end

function M.relSide(targetDir)
  local diff = (targetDir - M.dir) % 4
  if diff == 0 then return sides.front end
  if diff == 1 then return sides.right end
  if diff == 2 then return sides.back end
  return sides.left
end

local function turnCost(targetDir)
  local diff = (targetDir - M.dir) % 4
  return (diff == 3) and 1 or diff
end

function M.setPose(x, y, z, dir)
  M.pos.x, M.pos.y, M.pos.z = x or 0, y or 0, z or 0
  M.dir = (dir or 0) % 4
end

function M.getPose() return { x = M.pos.x, y = M.pos.y, z = M.pos.z, dir = M.dir } end

function M.dirName(d)
  d = (d ~= nil) and d or M.dir
  if d == 0 then return "+X" end
  if d == 1 then return "+Z" end
  if d == 2 then return "-X" end
  return "-Z"
end

function M.turnLeft() robot.turnLeft(); M.dir = (M.dir + 3) % 4 end
function M.turnRight() robot.turnRight(); M.dir = (M.dir + 1) % 4 end

function M.face(targetDir)
  targetDir = targetDir % 4
  local diff = (targetDir - M.dir) % 4
  if diff == 1 then M.turnRight()
  elseif diff == 2 then M.turnRight(); M.turnRight()
  elseif diff == 3 then M.turnLeft() end
end

local function smartDig(side, detectFn, swingFn, preferAoe, singleSwing)
  local failCount, totalSwings = 0, 0
  local triedAlt, swappedSlow = false, false

  while failCount < 12 and totalSwings < 128 do
    if geo and tools then
      local info = M.analyze(side)
      local prepOk, prepKind = tools.prepareForBlock(info, cfg.minToolDurability, preferAoe)
      if not prepOk and prepKind == "bedrock" then return false, "bedrock" end
      if prepKind == "clear" then
        if not singleSwing then return true, (totalSwings > 0) and "dug" or "clear" end
        local blk, what = detectFn()
        if not blk and what ~= "entity" then return true, (totalSwings > 0) and "dug" or "clear" end
      end
    elseif totalSwings == 0 then
      local blk, what = detectFn()
      if not blk and what ~= "solid" and what ~= "entity" then return true, "clear" end
    end

    local r = radar
    local preScan = (r and not r.isCalibrated() and side == sides.front and totalSwings == 0)
      and r.geoScan(-1, -1, 0, 3, 3, 1) or nil
    local prevCounts = (not geo and tools and tools.hasController()) and tools.snapshotCounts() or nil
    local t0 = computer.uptime()
    local ok = swingFn()
    local dt = computer.uptime() - t0

    if ok then
      totalSwings = totalSwings + 1
      failCount, triedAlt = 0, false
      if preScan and radar then radar.calibrateFromFrontDig(preScan) end
      M.blocksDug = M.blocksDug + ((tools and tools.getCurrentAoe() == 3) and 9 or 1)
      if prevCounts then
        local adapted = tools.adaptFromPickup(prevCounts, cfg.minToolDurability, preferAoe)
        if not adapted and not swappedSlow and dt >= (cfg.slowSwingSec or 1.25) then
          swappedSlow = true
          tools.swapAlternate(cfg.minToolDurability, preferAoe)
        end
      end
      if singleSwing then return true, "dug" end
      local blk, what = detectFn()
      if not blk and what ~= "solid" and what ~= "entity" then return true, "dug" end
    else
      local blk, what = detectFn()
      if not blk and what ~= "solid" and what ~= "entity" then
        return true, (totalSwings > 0) and "dug" or "clear"
      end
      if what == "entity" then
        os.sleep(0.2); failCount = failCount + 1
      elseif not triedAlt and tools and tools.hasController() then
        triedAlt = true
        if not tools.swapAlternate(cfg.minToolDurability, preferAoe) then return false, "bedrock" end
      else
        return false, "bedrock"
      end
    end
  end
  return false, "stuck"
end

function M.digForward(preferAoe, singleSwing) return smartDig(sides.front, robot.detect, robot.swing, preferAoe, singleSwing) end
function M.digUp(preferAoe, singleSwing) return smartDig(sides.up, robot.detectUp, robot.swingUp, preferAoe, singleSwing) end
function M.digDown(preferAoe, singleSwing) return smartDig(sides.down, robot.detectDown, robot.swingDown, preferAoe, singleSwing) end

local function canSafeAoe3Swing(bounds, targetDir)
  if not bounds then return true end
  local nx, nz = M.pos.x + DX[targetDir], M.pos.z + DZ[targetDir]
  if not tasks.inBoundsXZ(bounds, nx, nz) then return false end
  if targetDir == 0 or targetDir == 2 then
    return (nz - 1 >= bounds.minZ) and (nz + 1 <= bounds.maxZ)
  end
  return (nx - 1 >= bounds.minX) and (nx + 1 <= bounds.maxX)
end

local function cleanHorizontalDirs(dirs, bounds, preferAoe, g)
  local bedrockHit = false
  local toDig = {}
  for i = 1, #dirs do
    local d = dirs[i]
    local nx, nz = M.pos.x + DX[d], M.pos.z + DZ[d]
    if tasks.inBoundsXZ(bounds, nx, nz) and (preferAoe ~= 3 or canSafeAoe3Swing(bounds, d)) then
      if g and radar and not radar.gridHas(g, nx, M.pos.y, nz) then
        -- Pre-scan confirms air directly in this direction -> 0 ticks!
      elseif geo then
        local kind = tools and tools.toolKindForBlock(M.analyze(M.relSide(d))) or nil
        if kind == "bedrock" then bedrockHit = true
        elseif kind ~= nil then table.insert(toDig, d) end
      else
        table.insert(toDig, d)
      end
    end
  end
  while #toDig > 0 do
    local bestIdx, bestCost = 1, turnCost(toDig[1])
    for i = 2, #toDig do
      local c = turnCost(toDig[i])
      if c < bestCost then bestCost = c; bestIdx = i end
    end
    M.face(table.remove(toDig, bestIdx))
    local ok, err = M.digForward(preferAoe)
    if not ok and err == "bedrock" then bedrockHit = true end
  end
  return not bedrockHit, bedrockHit and "bedrock" or "ok"
end

function M.cleanStep(plan, passInfo, laneDir, isLaneStart, isLaneEnd, skipStartBackCap, checkVert, g)
  local bedrockHit = false
  local isAoe3 = (plan.aoe == 3)
  local preferAoe = plan.aoe
  local airGapStep = isAoe3 and (not M.lastMoveDug)
  local wantUp = (checkVert or airGapStep) and passInfo.digUp and (M.pos.y + 1 <= passInfo.yMax)
  local wantDown = (checkVert or airGapStep) and passInfo.digDown and (M.pos.y - 1 >= passInfo.yMin)

  if wantUp and (not g or not radar or radar.gridHas(g, M.pos.x, M.pos.y + 1, M.pos.z)) then
    local okU, errU = M.digUp(preferAoe)
    if not okU and errU == "bedrock" then bedrockHit = true end
  end
  if wantDown and (not g or not radar or radar.gridHas(g, M.pos.x, M.pos.y - 1, M.pos.z)) then
    local okD, errD = M.digDown(preferAoe)
    if not okD and errD == "bedrock" then bedrockHit = true end
  end

  if not isAoe3 then return not bedrockHit, bedrockHit and "bedrock" or "ok" end

  local hDirs = {}
  if airGapStep and geo then
    table.insert(hDirs, plan.negCross)
    table.insert(hDirs, plan.posCross)
  end
  if isLaneEnd then table.insert(hDirs, laneDir) end
  if isLaneStart and (geo or not skipStartBackCap) then table.insert(hDirs, (laneDir + 2) % 4) end

  if #hDirs > 0 then
    local okH, errH = cleanHorizontalDirs(hDirs, plan.bounds, 3, g)
    if not okH and errH == "bedrock" then bedrockHit = true end
  end
  return not bedrockHit, bedrockHit and "bedrock" or "ok"
end

local function tryBridgeDown()
  if not component.isAvailable("inventory_controller") then return false end
  local ic = component.inventory_controller
  local prev = robot.select()
  for slot = 1, invSize do
    if not (tools and tools.isProtectedSlot(slot)) then
      local ok, stack = pcall(ic.getStackInInternalSlot, slot)
      if ok and stack and stack.size and stack.size > 0 then
        local n = string.lower(stack.name or "")
        if n == "minecraft:cobblestone" or n == "minecraft:dirt" or n == "minecraft:stone" then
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

function M.forward(canDig, preferAoe)
  local didDig = false
  for _ = 1, 16 do
    local ok, reason = robot.forward()
    if ok then
      M.pos.x, M.pos.z = M.pos.x + DX[M.dir], M.pos.z + DZ[M.dir]
      M.lastMoveDug = didDig
      return true
    end
    if reason == "impossible move" and not cfg.hasHoverUpgrade then
      if not tryBridgeDown() then return false, "hover_limit" end
    elseif canDig then
      local dug, derr = M.digForward(preferAoe, true)
      if derr == "dug" then didDig = true end
      if not dug and derr == "bedrock" then M.lastMoveDug = didDig; return false, "bedrock" end
    else
      local _, what = robot.detect()
      if what == "entity" then robot.swing(); os.sleep(0.2) else return false, "blocked" end
    end
  end
  M.lastMoveDug = didDig
  return false, "blocked"
end

function M.up(canDig, preferAoe)
  for _ = 1, 16 do
    local ok, reason = robot.up()
    if ok then M.pos.y = M.pos.y + 1; return true end
    if reason == "impossible move" and not cfg.hasHoverUpgrade then return false, "hover_limit"
    elseif canDig then
      local dug, derr = M.digUp(preferAoe, true)
      if not dug and derr == "bedrock" then return false, "bedrock" end
    else
      local _, what = robot.detectUp()
      if what == "entity" then robot.swingUp(); os.sleep(0.2) else return false, "blocked" end
    end
  end
  return false, "blocked"
end

function M.down(canDig, preferAoe)
  for _ = 1, 16 do
    local ok = robot.down()
    if ok then M.pos.y = M.pos.y - 1; return true end
    if canDig then
      local dug, derr = M.digDown(preferAoe, true)
      if not dug and derr == "bedrock" then return false, "bedrock" end
    else
      local _, what = robot.detectDown()
      if what == "entity" then robot.swingDown(); os.sleep(0.2) else return false, "blocked" end
    end
  end
  return false, "blocked"
end

function M.moveToXZ(tx, tz, canDig, opts)
  opts = opts or {}
  local preferAoe = opts.preferAoe
  local allowHop = opts.allowHop and canDig
  local baseY = M.pos.y
  local maxHopY = opts.maxHopY or (baseY + 2)

  local function stepToward(targetDir)
    M.face(targetDir)
    local ok, err = M.forward(canDig, preferAoe)
    if ok then
      while M.pos.y > baseY do
        if not M.down(canDig, preferAoe) then break end
      end
      return true
    end
    if err == "bedrock" and allowHop and M.pos.y < maxHopY then
      if M.up(canDig, preferAoe) then
        M.face(targetDir)
        local okF, errF = M.forward(canDig, preferAoe)
        if okF then
          if M.pos.y > baseY then M.down(canDig, preferAoe) end
          return true
        end
        return false, errF
      end
    end
    return false, err
  end

  local function moveX()
    while M.pos.x ~= tx do
      local ok, err = stepToward((tx > M.pos.x) and 0 or 2)
      if not ok then return false, err end
    end
    return true
  end
  local function moveZ()
    while M.pos.z ~= tz do
      local ok, err = stepToward((tz > M.pos.z) and 1 or 3)
      if not ok then return false, err end
    end
    return true
  end

  local alignedX = (M.dir == 0 and tx > M.pos.x) or (M.dir == 2 and tx < M.pos.x)
  local alignedZ = (M.dir == 1 and tz > M.pos.z) or (M.dir == 3 and tz < M.pos.z)
  if alignedZ and not alignedX then
    local ok, err = moveZ()
    if not ok then return false, err end
    return moveX()
  end
  local ok, err = moveX()
  if not ok then return false, err end
  return moveZ()
end

function M.moveToY(ty, canDig, preferAoe)
  while M.pos.y < ty do
    local ok, err = M.up(canDig, preferAoe)
    if not ok then return false, err end
  end
  while M.pos.y > ty do
    local ok, err = M.down(canDig, preferAoe)
    if not ok then return false, err end
  end
  return true
end

function M.returnHome(plan, ctx)
  local bounds = plan and plan.bounds or nil
  local isAoe3 = plan and (plan.aoe == 3) or false
  local passIdx = ctx and ctx.passIdx or 1
  local startY = ctx and ctx.startY or 0
  local vertical = ctx and ctx.vertical or "down"

  if M.pos.y < 0 then
    if passIdx > 1 then
      local airY = math.min(startY - 1, M.pos.y + 3)
      if airY > M.pos.y and airY <= 0 then M.moveToY(airY, true, plan and plan.aoe) end
    end
    if (not cfg.hasHoverUpgrade) and M.pos.y < -7 and bounds then
      local wx, wz = tasks.wallShaftXZ(bounds, M.pos.x, M.pos.z)
      if M.moveToXZ(wx, wz, not isAoe3) and M.moveToY(0, not isAoe3) then
        M.moveToXZ(0, 0, false); M.face(0); return true
      end
    end
    local sx, sz = tasks.safeInnerXZ(bounds, isAoe3, 0, 0)
    M.moveToXZ(sx, sz, true, { preferAoe = plan and plan.aoe })
    M.moveToY(0, true, plan and plan.aoe)
    M.moveToXZ(0, 0, false)
  elseif M.pos.y > 0 then
    if passIdx > 1 and vertical == "up" then M.moveToY(math.max(0, M.pos.y - 3), true, plan and plan.aoe) end
    local sx, sz = tasks.safeInnerXZ(bounds, isAoe3, 0, 0)
    M.moveToXZ(sx, sz, true, { preferAoe = plan and plan.aoe })
    M.moveToY(0, true, plan and plan.aoe)
    M.moveToXZ(0, 0, false)
  else
    M.moveToXZ(0, 0, false)
  end
  M.face(0)
  return true
end

function M.goToWork(target, plan, ctx)
  local bounds = plan and plan.bounds or nil
  local isAoe3 = plan and (plan.aoe == 3) or false
  local preferAoe = plan and plan.aoe or 1
  local passIdx = ctx and ctx.passIdx or 1
  local startY = ctx and ctx.startY or 0
  local vertical = ctx and ctx.vertical or "down"

  if M.pos.x == target.x and M.pos.z == target.z then
    local okY, errY = M.moveToY(target.y, true, preferAoe)
    if target.dir ~= nil then M.face(target.dir) end
    return okY, errY
  end

  local atHome = (M.pos.x == 0 and M.pos.y == 0 and M.pos.z == 0)

  if atHome and target.y < 0 then
    if passIdx > 1 and startY == 0 then
      local transitY = math.min(-1, target.y + 3)
      local canHomeShaft = bounds and tasks.inBoundsXZ(bounds, 0, 0) and tasks.isOnBoundaryXZ(bounds, 0, 0)
      local shaftOk = canHomeShaft and M.moveToY(transitY, false)
      if not shaftOk then
        local sx, sz = tasks.safeInnerXZ(bounds, isAoe3, 0, 0)
        if M.moveToXZ(sx, sz, false) then
          local okD, errD = M.moveToY(transitY, true, preferAoe)
          if not okD then return false, errD end
        else
          local okD, errD = M.moveToY(transitY, true, 1)
          if not okD then return false, errD end
        end
      end
      local okXZ, errXZ = M.moveToXZ(target.x, target.z, true, { preferAoe = preferAoe })
      if not okXZ then return false, errXZ end
      local okY, errY = M.moveToY(target.y, true, preferAoe)
      if target.dir ~= nil then M.face(target.dir) end
      return okY, errY
    end

    local sx, sz = tasks.safeInnerXZ(bounds, isAoe3, 0, 0)
    if M.moveToXZ(sx, sz, false) then
      local okD, errD = M.moveToY(target.y, true, preferAoe)
      if not okD then return false, errD end
    else
      local okD, errD = M.moveToY(target.y, true, 1)
      if not okD then return false, errD end
      if sx ~= M.pos.x or sz ~= M.pos.z then
        local okIn, errIn = M.moveToXZ(sx, sz, true, { preferAoe = 1 })
        if not okIn then return false, errIn end
      end
    end
    local okXZ, errXZ = M.moveToXZ(target.x, target.z, true, { preferAoe = preferAoe })
    if target.dir ~= nil then M.face(target.dir) end
    return okXZ, errXZ
  elseif atHome and target.y >= 0 and vertical == "up" then
    local sx, sz = tasks.safeInnerXZ(bounds, isAoe3, 0, 0)
    if passIdx > 1 then
      local transitY = math.max(0, target.y - 3)
      if not M.moveToXZ(sx, sz, not isAoe3) then M.moveToXZ(sx, sz, true, { preferAoe = 1 }) end
      M.moveToY(transitY, true, preferAoe)
    else
      if not M.moveToXZ(sx, sz, false) then
        M.moveToY(target.y, true, 1)
        M.moveToXZ(sx, sz, true, { preferAoe = 1 })
      else
        M.moveToY(target.y, true, preferAoe)
      end
    end
    local okXZ, errXZ = M.moveToXZ(target.x, target.z, true, { preferAoe = preferAoe })
    if not okXZ then return false, errXZ end
    local okY, errY = M.moveToY(target.y, true, preferAoe)
    if target.dir ~= nil then M.face(target.dir) end
    return okY, errY
  else
    if M.pos.y ~= target.y and passIdx > 1 and target.y < 0 then
      local transitY = math.min(-1, math.max(M.pos.y, target.y + 3))
      if M.pos.y < transitY then M.moveToY(transitY, true, preferAoe) end
    end
    local okXZ, errXZ = M.moveToXZ(target.x, target.z, true, { preferAoe = preferAoe })
    if not okXZ then return false, errXZ end
    local okY, errY = M.moveToY(target.y, true, preferAoe)
    if target.dir ~= nil then M.face(target.dir) end
    return okY, errY
  end
end

function M.freeSlots()
  local free = 0
  for slot = 1, invSize do
    if robot.count(slot) == 0 then free = free + 1 end
  end
  return free
end

function M.usedSlots() return invSize - M.freeSlots() end

function M.dropJunk()
  if not component.isAvailable("inventory_controller") then return 0 end
  local ic = component.inventory_controller
  local dropped, prev = 0, robot.select()
  for slot = 1, invSize do
    if not (tools and tools.isProtectedSlot(slot)) and robot.count(slot) > 0 then
      local ok, stack = pcall(ic.getStackInInternalSlot, slot)
      if ok and stack and stack.name and cfg.trashItems[stack.name] then
        robot.select(slot)
        if robot.dropDown() then dropped = dropped + 1 end
      end
    end
  end
  robot.select(prev)
  return dropped
end

function M.dumpToChest()
  local side = cfg.chestSide or "back"
  local dropFn = (side == "up" and robot.dropUp) or (side == "down" and robot.dropDown) or robot.drop
  if side == "back" then M.face(2)
  elseif side == "left" then M.face(3)
  elseif side == "right" then M.face(1)
  elseif side == "front" then M.face(0) end
  local dumped, prev = 0, robot.select()
  for slot = 1, invSize do
    if not (tools and tools.isProtectedSlot(slot)) and robot.count(slot) > 0 then
      robot.select(slot)
      if dropFn() then dumped = dumped + 1 end
    end
  end
  robot.select(prev)
  M.face(0)
  return dumped
end

return M
