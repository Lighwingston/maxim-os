-- MAXIM-ELECTRONICS // Compact Low-RAM Navigation & 3D Geolyzer Radar v5.0
-- Home=(0,0,0), dir: 0=+X, 1=+Z, 2=-X, 3=-Z, y=vertical.
-- Uses flat integer-indexed voxel grids (zero string/subtable GC overhead on 512KB robots),
-- 3x3 wall-center-first radar cleanup, air-gap ring protection, and blocked-front recovery.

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

local cfg, tools, geo = nil, nil, nil
local invSize = 16
local worldYaw = nil

function M.init(config, toolsMod)
  cfg = config
  tools = toolsMod
  invSize = robot.inventorySize() or 16
  worldYaw = nil
  geo = component.isAvailable("geolyzer") and component.geolyzer or nil
end

function M.hasGeolyzer() return geo ~= nil end
function M.isCompassCalibrated() return worldYaw ~= nil end

local function localToWorldXZ(lx, lz)
  if worldYaw == 0 then return lx, lz end
  if worldYaw == 1 then return -lz, lx end
  if worldYaw == 2 then return -lx, -lz end
  return lz, -lx
end

local function worldToLocalXZ(wx, wz)
  if worldYaw == 0 then return wx, wz end
  if worldYaw == 1 then return wz, -wx end
  if worldYaw == 2 then return -wx, -wz end
  return -wz, wx
end

local function geoScan(wx, wz, wy, w, d, h)
  if not geo then return nil end
  local ok, data = pcall(geo.scan, wx, wz, wy, w, d, h, false)
  return (ok and type(data) == "table") and data or nil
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
  if diff == 1 then M.turnRight()
  elseif diff == 2 then M.turnRight(); M.turnRight()
  elseif diff == 3 then M.turnLeft() end
end

-- Zero-move 4-side compass calibration
function M.calibrateCompass()
  if not geo then return false end
  if worldYaw ~= nil then return true end
  local data = geoScan(-1, -1, 0, 3, 3, 1)
  if not data then return false end
  local wS = { [0] = (data[6] or 0) ~= 0, [1] = (data[8] or 0) ~= 0, [2] = (data[4] or 0) ~= 0, [3] = (data[2] or 0) ~= 0 }
  local lS = {}
  for d = 0, 3 do
    local kind = tools and tools.toolKindForBlock(M.analyze(M.relSide(d))) or nil
    lS[d] = (kind ~= nil)
  end
  local matchYaw, count = nil, 0
  for yaw = 0, 3 do
    local ok = true
    for d = 0, 3 do
      if lS[d] ~= wS[(d + yaw) % 4] then ok = false; break end
    end
    if ok then matchYaw = yaw; count = count + 1 end
  end
  if count == 1 then worldYaw = matchYaw; return true end
  return false
end

-- 1-step movement compass calibration for open-air starts (tries any open direction)
function M.calibrateCompassByMove()
  if not geo then return false end
  if worldYaw ~= nil then return true end
  if M.calibrateCompass() then return true end

  local startDir = M.dir
  local pre = geoScan(-2, -2, -2, 4, 4, 4)
  if not pre then return false end

  local moved = false
  for attempt = 0, 3 do
    if attempt > 0 then M.turnRight() end
    if not robot.detect() and robot.forward() then
      moved = true
      break
    end
  end
  if not moved then
    M.face(startDir)
    return false
  end

  local post = geoScan(-2, -2, -2, 4, 4, 4)
  local moveDir = M.dir
  if not robot.back() then
    M.turnRight(); M.turnRight(); robot.forward(); M.turnRight(); M.turnRight()
  end
  M.face(startDir)
  if not post then return false end

  local WDX = { [0] = 1, [1] = 0, [2] = -1, [3] = 0 }
  local WDZ = { [0] = 0, [1] = 1, [2] = 0, [3] = -1 }
  local bestW, bestDiffs, count = nil, 0, 0
  for wd = 0, 3 do
    local ok, diffs = true, 0
    for wy = -2, 1 do
      for wz = -2, 1 do
        for wx = -2, 1 do
          local px, pz = wx + WDX[wd], wz + WDZ[wd]
          if px >= -2 and px <= 1 and pz >= -2 and pz <= 1 then
            local a = (post[(wx + 2) + ((wz + 2) + (wy + 2) * 4) * 4 + 1] or 0) ~= 0
            local b = (pre[(px + 2) + ((pz + 2) + (wy + 2) * 4) * 4 + 1] or 0) ~= 0
            if a ~= b then ok = false; break end
            if a then diffs = diffs + 1 end
          end
        end
        if not ok then break end
      end
      if not ok then break end
    end
    if ok and diffs > 0 then bestW = wd; bestDiffs = diffs; count = count + 1 end
  end
  if count == 1 and bestW ~= nil and bestDiffs > 0 then
    worldYaw = (bestW - moveDir) % 4
    return true
  end
  return false
end

local function calibrateFromFrontDig(preScan)
  if worldYaw ~= nil or not geo or not preScan then return end
  local post = geoScan(-1, -1, 0, 3, 3, 1)
  if not post then return end
  local idxs = { [0] = 6, [1] = 8, [2] = 4, [3] = 2 }
  local foundW, count = nil, 0
  for wd = 0, 3 do
    local i = idxs[wd]
    if (preScan[i] or 0) ~= 0 and (post[i] or 0) == 0 then
      foundW = wd; count = count + 1
    end
  end
  if count == 1 then worldYaw = (foundW - M.dir) % 4 end
end

-- Smart dig helper (singleSwing=true skips post-swing detect() during movement loops)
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

    local preScan = (geo and worldYaw == nil and side == sides.front and totalSwings == 0)
      and geoScan(-1, -1, 0, 3, 3, 1) or nil
    local prevCounts = (not geo and tools and tools.hasController()) and tools.snapshotCounts() or nil
    local t0 = computer.uptime()
    local ok = swingFn()
    local dt = computer.uptime() - t0

    if ok then
      totalSwings = totalSwings + 1
      failCount, triedAlt = 0, false
      if preScan then calibrateFromFrontDig(preScan) end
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

-- Flat integer-indexed 3D voxel grid helpers (zero strings, minimal RAM!)
local function gridIdx(g, x, y, z)
  if x < g.minX or x > g.maxX or z < g.minZ or z > g.maxZ or y < g.yMin or y > g.yMax then
    return nil
  end
  return ((y - g.yMin) * g.spanZ + (z - g.minZ)) * g.spanX + (x - g.minX) + 1
end

function M.gridHas(g, x, y, z)
  if not g then return true end
  local idx = gridIdx(g, x, y, z)
  return idx ~= nil and g.solid[idx] == true
end

local function gridClear(g, x, y, z)
  if not g then return end
  local idx = gridIdx(g, x, y, z)
  if idx and g.solid[idx] then
    g.solid[idx] = nil
    g.count = g.count - 1
  end
end

-- Scan entire pass volume into a flat integer-indexed grid (<= 64 blocks per tile)
function M.scanPassGrid(plan, passInfo, skipGrid)
  if not geo then return nil end
  if worldYaw == nil and not M.calibrateCompass() then return nil end

  local b = plan.bounds
  local h = passInfo.yMax - passInfo.yMin + 1
  local relY = passInfo.yMin - M.pos.y

  local wx1, wz1 = localToWorldXZ(b.minX - M.pos.x, b.minZ - M.pos.z)
  local wx2, wz2 = localToWorldXZ(b.maxX - M.pos.x, b.maxZ - M.pos.z)
  local rawMinX, rawMaxX = math.min(wx1, wx2), math.max(wx1, wx2)
  local rawMinZ, rawMaxZ = math.min(wz1, wz2), math.max(wz1, wz2)
  local wMinX, wMaxX = math.max(-30, rawMinX), math.min(30, rawMaxX)
  local wMinZ, wMaxZ = math.max(-30, rawMinZ), math.min(30, rawMaxZ)
  if relY < -30 or (relY + h - 1) > 30 or wMinX > wMaxX or wMinZ > wMaxZ then
    return nil
  end

  local complete = (wMinX == rawMinX and wMaxX == rawMaxX and wMinZ == rawMinZ and wMaxZ == rawMaxZ)
  local g = {
    solid = {},
    count = 0,
    complete = complete,
    minX = b.minX, maxX = b.maxX,
    minZ = b.minZ, maxZ = b.maxZ,
    yMin = passInfo.yMin, yMax = passInfo.yMax,
    spanX = b.maxX - b.minX + 1,
    spanZ = b.maxZ - b.minZ + 1,
    spanY = h,
  }

  local maxArea = math.floor(64 / math.max(1, h))
  local tileW = math.min(wMaxX - wMinX + 1, math.min(8, maxArea))
  local tileD = math.max(1, math.min(wMaxZ - wMinZ + 1, math.floor(maxArea / math.max(1, tileW))))

  local wx = wMinX
  while wx <= wMaxX do
    local cw = math.min(tileW, wMaxX - wx + 1)
    local wz = wMinZ
    while wz <= wMaxZ do
      local cd = math.min(tileD, wMaxZ - wz + 1)
      local data = geoScan(wx, wz, relY, cw, cd, h)
      if data then
        for iy = 0, h - 1 do
          local by = passInfo.yMin + iy
          local yOff = iy * cw * cd
          for iz = 0, cd - 1 do
            local zOff = yOff + iz * cw
            for ix = 0, cw - 1 do
              local val = data[zOff + ix + 1]
              if val and val ~= 0 then
                local lx, lz = worldToLocalXZ(wx + ix, wz + iz)
                local bx, bz = M.pos.x + lx, M.pos.z + lz
                local idx = gridIdx(g, bx, by, bz)
                if idx and not (skipGrid and skipGrid[idx]) and not g.solid[idx] then
                  g.solid[idx] = true
                  g.count = g.count + 1
                end
              end
            end
          end
        end
      end
      wz = wz + cd
    end
    wx = wx + cw
  end

  return g
end

-- Check if a serpentine cell (tx, tz) has ANY solid block in its 3x3 (or 1x1) excavation footprint
function M.cellHasSolid(g, plan, passInfo, tx, tz, isLaneStart, isLaneEnd, laneDir)
  if not g then return true end
  local isAoe3 = (plan.aoe == 3)
  local cMin, cMax = isAoe3 and -1 or 0, isAoe3 and 1 or 0
  for y = passInfo.yMin, passInfo.yMax do
    for c = cMin, cMax do
      local x = (plan.axis == "x") and tx or (tx + c)
      local z = (plan.axis == "x") and (tz + c) or tz
      if M.gridHas(g, x, y, z) then return true end
    end
  end
  if isAoe3 and isLaneEnd then
    local ex, ez = tx + DX[laneDir], tz + DZ[laneDir]
    for y = passInfo.yMin, passInfo.yMax do
      for c = -1, 1 do
        local x = (plan.axis == "x") and ex or (ex + c)
        local z = (plan.axis == "x") and (ez + c) or ez
        if M.gridHas(g, x, y, z) then return true end
      end
    end
  end
  if isAoe3 and isLaneStart then
    local bd = (laneDir + 2) % 4
    local bx, bz = tx + DX[bd], tz + DZ[bd]
    for y = passInfo.yMin, passInfo.yMax do
      for c = -1, 1 do
        local x = (plan.axis == "x") and bx or (bx + c)
        local z = (plan.axis == "x") and (bz + c) or bz
        if M.gridHas(g, x, y, z) then return true end
      end
    end
  end
  return false
end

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
      if g and not M.gridHas(g, nx, M.pos.y, nz) then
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

-- Per-step cell cleaner during serpentine:
-- * If robot stepped through a 1-block AIR gap (M.lastMoveDug == false), immediately checks
--   UP, DOWN, LEFT, RIGHT so surrounding 3x3 ring blocks are NEVER skipped!
-- * Otherwise uses pre-pass `g` (0 ticks on air!) for vertical checks and lane end-caps.
function M.cleanStep(plan, passInfo, laneDir, isLaneStart, isLaneEnd, skipStartBackCap, checkVert, g)
  local bedrockHit = false
  local isAoe3 = (plan.aoe == 3)
  local preferAoe = plan.aoe
  local airGapStep = isAoe3 and (not M.lastMoveDug)
  local wantUp = (checkVert or airGapStep) and passInfo.digUp and (M.pos.y + 1 <= passInfo.yMax)
  local wantDown = (checkVert or airGapStep) and passInfo.digDown and (M.pos.y - 1 >= passInfo.yMin)

  if wantUp and (not g or M.gridHas(g, M.pos.x, M.pos.y + 1, M.pos.z)) then
    local okU, errU = M.digUp(preferAoe)
    if not okU and errU == "bedrock" then bedrockHit = true end
  end
  if wantDown and (not g or M.gridHas(g, M.pos.x, M.pos.y - 1, M.pos.z)) then
    local okD, errD = M.digDown(preferAoe)
    if not okD and errD == "bedrock" then bedrockHit = true end
  end

  if not isAoe3 then
    return not bedrockHit, bedrockHit and "bedrock" or "ok"
  end

  local hDirs = {}
  -- If we walked through an air gap, check left/right sides so we never leave walls behind!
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

-- Check if a 3x3 swing targeting (bx,by,bz) from (ax,ay,az) stays strictly inside task bounds
local function isSafe3x3Attack(bounds, passInfo, ax, ay, az, bx, by, bz)
  local dx, dy = bx - ax, by - ay
  local yLo = passInfo.taskYMin or passInfo.yMin
  local yHi = passInfo.taskYMax or passInfo.yMax
  if dy ~= 0 then
    return bx > bounds.minX and bx < bounds.maxX and bz > bounds.minZ and bz < bounds.maxZ
  elseif dx ~= 0 then
    return (by - 1 >= yLo) and (by + 1 <= yHi) and bz > bounds.minZ and bz < bounds.maxZ
  end
  return bx > bounds.minX and bx < bounds.maxX and (by - 1 >= yLo) and (by + 1 <= yHi)
end

-- Count how many solid blocks in `g` a 3x3 swing at (bx,by,bz) from (ax,ay,az) will hit (1..9)
local function count3x3Hits(g, ax, ay, az, bx, by, bz)
  local dx, dy = bx - ax, by - ay
  local hits = 0
  if dy ~= 0 then
    for ox = -1, 1 do
      for oz = -1, 1 do
        if M.gridHas(g, bx + ox, by, bz + oz) then hits = hits + 1 end
      end
    end
  elseif dx ~= 0 then
    for oy = -1, 1 do
      for oz = -1, 1 do
        if M.gridHas(g, bx, by + oy, bz + oz) then hits = hits + 1 end
      end
    end
  else
    for ox = -1, 1 do
      for oy = -1, 1 do
        if M.gridHas(g, bx + ox, by + oy, bz) then hits = hits + 1 end
      end
    end
  end
  return hits
end

local function prune3x3Grid(g, ax, ay, az, bx, by, bz)
  local dx, dy = bx - ax, by - ay
  if dy ~= 0 then
    for ox = -1, 1 do
      for oz = -1, 1 do gridClear(g, bx + ox, by, bz + oz) end
    end
  elseif dx ~= 0 then
    for oy = -1, 1 do
      for oz = -1, 1 do gridClear(g, bx, by + oy, bz + oz) end
    end
  else
    for ox = -1, 1 do
      for oy = -1, 1 do gridClear(g, bx + ox, by + oy, bz) end
    end
  end
end

-- 3D Geolyzer Radar Pass Verification & 3x3-Center-First Cleanup:
-- Always prioritizes the CENTER of any 3x3 wall/cluster (highest hitCount 9 -> 1) before
-- corners/edges, clearing entire leftover 3x3 walls in ONE swing with ZERO over-dig!
function M.cleanPassLeftovers(plan, passInfo, onStatus, initialGrid)
  if not geo then return 0, 0 end
  if worldYaw == nil and not M.calibrateCompass() then return 0, 0 end

  local b = plan.bounds
  local skipGrid = {}
  local clearedCount, bedrockCount = 0, 0
  local has1x1Stone = tools and tools.hasKind("stone", cfg.minToolDurability, 1)
  local has1x1Soft = tools and tools.hasKind("soft", cfg.minToolDurability, 1)
  local ADJ = {
    { dx = 0, dy = -1, dz = 0, side = sides.up },
    { dx = 0, dy = 1,  dz = 0, side = sides.down },
    { dx = -1, dy = 0, dz = 0, dir = 0 },
    { dx = 1,  dy = 0, dz = 0, dir = 2 },
    { dx = 0,  dy = 0, dz = -1, dir = 1 },
    { dx = 0,  dy = 0, dz = 1,  dir = 3 },
  }

  for round = 1, 4 do
    local g = (round == 1 and initialGrid) or M.scanPassGrid(plan, passInfo, skipGrid)
    if not g or g.count == 0 then break end

    if onStatus then onStatus(string.format("RADAR R%d: %d left", round, g.count)) end

    local madeProgress = false
    while g.count > 0 do
      -- Pick best (target, stance) pair:
      -- Prefers SAFE 3x3 stances that hit the CENTER of a 3x3 wall (max hitCount), then nearest!
      local bestIdx, bestBx, bestBy, bestBz, bestSt = nil, nil, nil, nil, nil
      local bestScore = 999999

      for idx in pairs(g.solid) do
        local rem = idx - 1
        local ix = rem % g.spanX
        rem = (rem - ix) / g.spanX
        local iz = rem % g.spanZ
        local iy = (rem - iz) / g.spanZ
        local bx, by, bz = g.minX + ix, g.yMin + iy, g.minZ + iz

        for i = 1, 6 do
          local a = ADJ[i]
          local ax, ay, az = bx + a.dx, by + a.dy, bz + a.dz
          if tasks.inBoundsXZ(b, ax, az) and ay >= passInfo.yMin and ay <= passInfo.yMax and not M.gridHas(g, ax, ay, az) then
            local safe3 = (plan.aoe == 3) and isSafe3x3Attack(b, passInfo, ax, ay, az, bx, by, bz)
            local hits = safe3 and count3x3Hits(g, ax, ay, az, bx, by, bz) or 1
            local dist = math.abs(ax - M.pos.x) + math.abs(ay - M.pos.y) + math.abs(az - M.pos.z)
            -- Wall-center bonus: hitting 9 blocks beats hitting 4 blocks even if 20 blocks farther!
            local score = dist - (hits * 25) + (safe3 and 0 or 400)
            if score < bestScore then
              bestScore = score
              bestIdx, bestBx, bestBy, bestBz = idx, bx, by, bz
              bestSt = { x = ax, y = ay, z = az, side = a.side, dir = a.dir, safe3 = safe3 }
            end
          end
        end
      end

      if not bestSt then break end

      local canDigT = (plan.aoe == 1) or has1x1Stone
      local tAoe = has1x1Stone and 1 or plan.aoe
      local okM = true
      if M.pos.y ~= bestSt.y then
        okM = M.moveToY(bestSt.y, false) or (canDigT and M.moveToY(bestSt.y, true, tAoe))
      end
      if okM then
        okM = M.moveToXZ(bestSt.x, bestSt.z, false) or (canDigT and M.moveToXZ(bestSt.x, bestSt.z, true, { preferAoe = tAoe }))
      end
      if okM and M.pos.y ~= bestSt.y then okM = M.moveToY(bestSt.y, false) end

      if okM and M.pos.x == bestSt.x and M.pos.y == bestSt.y and M.pos.z == bestSt.z then
        local inspectSide = bestSt.side or M.relSide(bestSt.dir)
        local kind = tools and tools.toolKindForBlock(M.analyze(inspectSide)) or nil
        if not kind then
          gridClear(g, bestBx, bestBy, bestBz)
        elseif kind == "bedrock" then
          skipGrid[bestIdx] = true; gridClear(g, bestBx, bestBy, bestBz)
          bedrockCount = bedrockCount + 1
        else
          local can1 = (kind == "soft" and has1x1Soft) or (kind ~= "soft" and has1x1Stone)
          if bestSt.safe3 or can1 then
            local useAoe = bestSt.safe3 and 3 or 1
            if bestSt.dir ~= nil then M.face(bestSt.dir) end
            local okD, errD
            if bestSt.side == sides.up then okD, errD = M.digUp(useAoe)
            elseif bestSt.side == sides.down then okD, errD = M.digDown(useAoe)
            else okD, errD = M.digForward(useAoe) end
            if okD then
              clearedCount = clearedCount + 1; madeProgress = true
              if useAoe == 3 and tools and tools.getCurrentAoe() == 3 then
                prune3x3Grid(g, bestSt.x, bestSt.y, bestSt.z, bestBx, bestBy, bestBz)
              else
                gridClear(g, bestBx, bestBy, bestBz)
              end
            elseif errD == "bedrock" then
              skipGrid[bestIdx] = true; gridClear(g, bestBx, bestBy, bestBz)
              bedrockCount = bedrockCount + 1
            else
              skipGrid[bestIdx] = true; gridClear(g, bestBx, bestBy, bestBz)
            end
          elseif (kind == "soft" or kind == "wood") and tools then
            local savedSlot = tools.unequipToEmpty()
            if savedSlot then
              if bestSt.dir ~= nil then M.face(bestSt.dir) end
              local swFn = (bestSt.side == sides.up and robot.swingUp) or (bestSt.side == sides.down and robot.swingDown) or robot.swing
              local dtFn = (bestSt.side == sides.up and robot.detectUp) or (bestSt.side == sides.down and robot.detectDown) or robot.detect
              for _ = 1, 8 do
                swFn()
                if not dtFn() then clearedCount = clearedCount + 1; madeProgress = true; break end
              end
              tools.reEquipFromSlot(savedSlot)
            else
              skipGrid[bestIdx] = true
            end
            gridClear(g, bestBx, bestBy, bestBz)
          else
            skipGrid[bestIdx] = true; gridClear(g, bestBx, bestBy, bestBz)
          end
        end
      else
        skipGrid[bestIdx] = true; gridClear(g, bestBx, bestBy, bestBz)
      end
      os.sleep(0)
    end
    if not madeProgress then break end
  end

  if M.pos.y ~= passInfo.walkY then M.moveToY(passInfo.walkY, false) end
  local sx, sz = tasks.safeInnerXZ(b, plan.aoe == 3, M.pos.x, M.pos.z)
  if M.pos.x ~= sx or M.pos.z ~= sz then M.moveToXZ(sx, sz, false) end
  return clearedCount, bedrockCount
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

local function moveSurfaceSafe(tx, tz)
  if M.pos.x == tx and M.pos.z == tz then return true end
  if M.moveToXZ(tx, tz, false) then return true end
  if M.up(false) then
    if M.moveToXZ(tx, tz, false) then return true end
    M.moveToXZ(0, 0, false)
    M.down(false)
  end
  return false, "surface_blocked"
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
    moveSurfaceSafe(0, 0)
    M.moveToY(0, false)
  elseif M.pos.y > 0 then
    if passIdx > 1 and vertical == "up" then M.moveToY(math.max(0, M.pos.y - 3), true, plan and plan.aoe) end
    local sx, sz = tasks.safeInnerXZ(bounds, isAoe3, 0, 0)
    M.moveToXZ(sx, sz, true, { preferAoe = plan and plan.aoe })
    M.moveToY(0, true, plan and plan.aoe)
    M.moveToXZ(0, 0, false)
  else
    moveSurfaceSafe(0, 0)
    M.moveToY(0, false)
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
        if not moveSurfaceSafe(sx, sz) then
          local okD, errD = M.moveToY(transitY, true, 1)
          if not okD then return false, errD end
        else
          local okD, errD = M.moveToY(transitY, true, preferAoe)
          if not okD then return false, errD end
        end
      end
      local okXZ, errXZ = M.moveToXZ(target.x, target.z, true, { preferAoe = preferAoe })
      if not okXZ then return false, errXZ end
      local okY, errY = M.moveToY(target.y, true, preferAoe)
      if target.dir ~= nil then M.face(target.dir) end
      return okY, errY
    end

    -- Pass 1: try flat Y=0 surface entry; if blocked by wall in front or deep pit,
    -- dig straight down at (0,y,0) and step inward into safeInnerXZ with 1x1 preference!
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
    -- Room-UP: blocks in front at Y>=0 are INSIDE the task area -> dig cleanly!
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
