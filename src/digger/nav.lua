-- MAXIM-ELECTRONICS // Navigation, Geolyzer 6-Side Vision & Safe Digging v4.0
-- Coordinate system: Home = (0, 0, 0), dir: 0=+X, 1=+Z, 2=-X, 3=-Z, y=vertical.
-- Features:
--   * Air-first returnHome / goToWork (transits through previously excavated layers)
--   * Hover-free wall climbing along actual boundary shaft (0, y, 0) for corner origins
--   * Turn-cost-sorted cell cleaning (0-turn Geolyzer pre-inspection, no 180-deg spins)
--   * Lane-transition end-wall sweep & single-bump bedrock hop-over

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

local cfg = nil
local tools = nil
local geo = nil
local worldYaw = nil -- 0..3: world direction of robot-local +X (calibrated automatically)

function M.init(config, toolsMod)
  cfg = config
  tools = toolsMod
  worldYaw = nil
  if component.isAvailable("geolyzer") then
    geo = component.geolyzer
  else
    geo = nil
  end
end

function M.hasGeolyzer()
  return geo ~= nil
end

function M.isCompassCalibrated()
  return worldYaw ~= nil
end

-- Convert robot-local delta (lx, lz) -> world-relative (wx, wz) using calibrated worldYaw
local function localToWorldXZ(lx, lz)
  if worldYaw == 0 then return lx, lz end
  if worldYaw == 1 then return -lz, lx end
  if worldYaw == 2 then return -lx, -lz end
  return lz, -lx
end

-- Convert world-relative delta (wx, wz) -> robot-local (lx, lz)
local function worldToLocalXZ(wx, wz)
  if worldYaw == 0 then return wx, wz end
  if worldYaw == 1 then return wz, -wx end
  if worldYaw == 2 then return -wx, -wz end
  return -wz, wx
end

-- Safe wrapper around geolyzer.scan(wx, wz, wy, w, d, h, false)
-- Note: In OpenComputers 1.12.2, air/liquid/replaceable blocks return EXACTLY 0.0 (zero noise!).
local function geoScan(wx, wz, wy, w, d, h)
  if not geo then return nil end
  local ok, data = pcall(geo.scan, wx, wz, wy, w, d, h, false)
  if ok and type(data) == "table" then
    return data
  end
  return nil
end

-- Zero-move compass calibration: matches 4 horizontal analyze() sides against a 3x3x1 scan.
-- Returns true if worldYaw is uniquely determined.
function M.calibrateCompass()
  if not geo then return false end
  if worldYaw ~= nil then return true end

  local data = geoScan(-1, -1, 0, 3, 3, 1)
  if not data then return false end

  -- Cardinal scan readings in world order: 0=+wX, 1=+wZ, 2=-wX, 3=-wZ
  -- For 3x3x1 at (-1,-1,0): idx = (wx+1) + (wz+1)*3 + 1
  local wSolid = {
    [0] = (data[6] or 0) ~= 0, -- (+1,  0)
    [1] = (data[8] or 0) ~= 0, -- ( 0, +1)
    [2] = (data[4] or 0) ~= 0, -- (-1,  0)
    [3] = (data[2] or 0) ~= 0, -- ( 0, -1)
  }

  -- Robot-local cardinal readings in absolute robot-local dir 0..3
  local lSolid = {}
  for d = 0, 3 do
    local info = M.analyze(M.relSide(d))
    local kind = tools and tools.toolKindForBlock(info) or nil
    lSolid[d] = (kind ~= nil)
  end

  local matchYaw = nil
  local matchCount = 0
  for yaw = 0, 3 do
    local ok = true
    for d = 0, 3 do
      if lSolid[d] ~= wSolid[(d + yaw) % 4] then
        ok = false
        break
      end
    end
    if ok then
      matchYaw = yaw
      matchCount = matchCount + 1
    end
  end

  if matchCount == 1 then
    worldYaw = matchYaw
    return true
  end
  return false
end

-- 1-dig guaranteed compass calibration: compares 3x3x1 scan before & after breaking
-- the block directly in front of the robot (M.dir).
local function calibrateFromFrontDig(preScan)
  if worldYaw ~= nil or not geo or not preScan then return end
  local postScan = geoScan(-1, -1, 0, 3, 3, 1)
  if not postScan then return end
  local idxs = { [0] = 6, [1] = 8, [2] = 4, [3] = 2 }
  local foundW = nil
  local count = 0
  for wd = 0, 3 do
    local idx = idxs[wd]
    if (preScan[idx] or 0) ~= 0 and (postScan[idx] or 0) == 0 then
      foundW = wd
      count = count + 1
    end
  end
  if count == 1 then
    worldYaw = (foundW - M.dir) % 4
  end
end

-- Safe Geolyzer analyze on any robot-relative side (0 turns, 0 ticks)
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

-- Turn cost (0, 1, or 2 quarter-turns) to face targetDir from M.dir
local function turnCost(targetDir)
  local diff = (targetDir - M.dir) % 4
  if diff == 3 then return 1 end
  return diff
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
-- * With Geolyzer: inspects block BEFORE swinging -> instant bedrock skip + exact tool pre-equip.
-- * Without Geolyzer: pickup-based & swing-time tool adaptation.
-- * Separates failed retries (12) from total swings (128) so tall gravel/sand columns clear cleanly.
local function smartDig(side, detectFn, swingFn, preferAoe)
  local failCount = 0
  local totalSwings = 0
  local triedAlt = false
  local swappedSlow = false

  while failCount < 12 and totalSwings < 128 do
    if geo and tools then
      local info = M.analyze(side)
      local prepOk, prepKind = tools.prepareForBlock(info, cfg.minToolDurability, preferAoe)
      if not prepOk and prepKind == "bedrock" then
        return false, "bedrock"
      end
      if prepKind == "clear" then
        local blocked, what = detectFn()
        if not blocked and what ~= "entity" then
          return true, (totalSwings > 0) and "dug" or "clear"
        end
      end
    elseif totalSwings == 0 then
      local blocked, what = detectFn()
      if not blocked and what ~= "solid" and what ~= "entity" then
        return true, "clear"
      end
    end

    local preScan = nil
    if geo and worldYaw == nil and side == sides.front and totalSwings == 0 then
      preScan = geoScan(-1, -1, 0, 3, 3, 1)
    end

    local prevCounts = (not geo and tools and tools.hasController()) and tools.snapshotCounts() or nil
    local t0 = computer.uptime()
    local ok = swingFn()
    local dt = computer.uptime() - t0

    if ok then
      totalSwings = totalSwings + 1
      failCount = 0
      triedAlt = false
      if preScan then
        calibrateFromFrontDig(preScan)
      end
      local aoe = (tools and tools.getCurrentAoe() == 3) and 9 or 1
      M.blocksDug = M.blocksDug + aoe

      if prevCounts then
        local adapted = tools.adaptFromPickup(prevCounts, cfg.minToolDurability, preferAoe)
        if not adapted and not swappedSlow and dt >= (cfg.slowSwingSec or 1.25) then
          swappedSlow = true
          tools.swapAlternate(cfg.minToolDurability, preferAoe)
        end
      end

      -- Re-check immediately (handles falling gravel/sand without extra sleep)
      local blocked, what = detectFn()
      if not blocked and what ~= "solid" and what ~= "entity" then
        return true, "dug"
      end
    else
      local blocked, what = detectFn()
      if not blocked and what ~= "solid" and what ~= "entity" then
        return true, (totalSwings > 0) and "dug" or "clear"
      end
      if what == "entity" then
        os.sleep(0.2)
        failCount = failCount + 1
      elseif not triedAlt and tools and tools.hasController() then
        triedAlt = true
        if not tools.swapAlternate(cfg.minToolDurability, preferAoe) then
          return false, "bedrock"
        end
      else
        return false, "bedrock"
      end
    end
  end

  return false, "stuck"
end

function M.digForward(preferAoe)
  return smartDig(sides.front, robot.detect, robot.swing, preferAoe)
end

function M.digUp(preferAoe)
  return smartDig(sides.up, robot.detectUp, robot.swingUp, preferAoe)
end

function M.digDown(preferAoe)
  return smartDig(sides.down, robot.detectDown, robot.swingDown, preferAoe)
end

-- Check if target block in compass direction `targetDir` is inside `bounds`
local function neighborInBounds(bounds, targetDir)
  if not bounds then return true end
  local nx = M.pos.x + DX[targetDir]
  local nz = M.pos.z + DZ[targetDir]
  return tasks.inBoundsXZ(bounds, nx, nz)
end

-- Check if a horizontal 3x3 swing from M.pos toward targetDir stays strictly inside bounds
local function canSafeAoe3Swing(bounds, targetDir)
  if not bounds then return true end
  local nx = M.pos.x + DX[targetDir]
  local nz = M.pos.z + DZ[targetDir]
  if not tasks.inBoundsXZ(bounds, nx, nz) then return false end
  -- Horizontal 3x3 swing spreads +-1 perpendicular to targetDir
  if targetDir == 0 or targetDir == 2 then
    return (nz - 1 >= bounds.minZ) and (nz + 1 <= bounds.maxZ)
  else
    return (nx - 1 >= bounds.minX) and (nx + 1 <= bounds.maxX)
  end
end

-- Inspect a compass direction (0..3) using Geolyzer WITHOUT turning.
-- Returns "clear", "bedrock", or "solid" (plus info table).
local function inspectDir(targetDir)
  if not geo then return "unknown", nil end
  local info = M.analyze(M.relSide(targetDir))
  local kind = tools and tools.toolKindForBlock(info) or nil
  if not kind then return "clear", info end
  if kind == "bedrock" then return "bedrock", info end
  return "solid", info
end

-- Clean a list of horizontal compass directions in minimal-turn order!
-- With Geolyzer: filters to ONLY solid in-bounds directions BEFORE turning once.
local function cleanHorizontalDirs(dirs, bounds, preferAoe)
  local bedrockHit = false
  local toDig = {}

  for i = 1, #dirs do
    local d = dirs[i]
    if neighborInBounds(bounds, d) and (preferAoe ~= 3 or canSafeAoe3Swing(bounds, d)) then
      if geo then
        local st = inspectDir(d)
        if st == "bedrock" then
          bedrockHit = true
        elseif st == "solid" then
          table.insert(toDig, d)
        end
      else
        table.insert(toDig, d)
      end
    end
  end

  -- Greedily pick the nearest-turn direction next (eliminates 180-degree thrashing)
  while #toDig > 0 do
    local bestIdx = 1
    local bestCost = turnCost(toDig[1])
    for i = 2, #toDig do
      local c = turnCost(toDig[i])
      if c < bestCost then
        bestCost = c
        bestIdx = i
      end
    end
    local d = table.remove(toDig, bestIdx)
    M.face(d)
    local ok, err = M.digForward(preferAoe)
    if not ok and err == "bedrock" then
      bedrockHit = true
    end
  end

  return not bedrockHit, bedrockHit and "bedrock" or "ok"
end

-- Complete, minimal-turn cell cleaner at the robot's ACTUAL position M.pos:
-- 1. Vertical (up/down) — 0 turns, exact Geolyzer tool pre-equip.
--    Note: On the penultimate cell of a 3x3 lane (preserveEndAnchor=true), we skip
--    digUp/digDown so the final cell keeps its solid y+-1 anchor blocks to clear the end-cap wall!
-- 2. Horizontal (3x3 mode only) — checks end-cap wall (start/end of lane) + left/right
--    side walls via Geolyzer with 0 turns, then digs ONLY solid ones in nearest-turn order!
function M.cleanCell(plan, passInfo, laneDir, isLaneStart, isLaneEnd, skipStartBackCap, preserveEndAnchor)
  local bedrockHit = false
  local isAoe3 = (plan.aoe == 3)
  local preferAoe = plan.aoe
  local skipVert = isAoe3 and preserveEndAnchor
  local wantUp = (not skipVert) and passInfo.digUp and (M.pos.y + 1 <= passInfo.yMax)
  local wantDown = (not skipVert) and passInfo.digDown and (M.pos.y - 1 >= passInfo.yMin)

  -- 1) Vertical cleanup (0 turns)
  if geo then
    if wantUp then
      local okU, errU = M.digUp(preferAoe)
      if not okU and errU == "bedrock" then bedrockHit = true end
    end
    if wantDown then
      local okD, errD = M.digDown(preferAoe)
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
        if tools.hasKind(alt, cfg.minToolDurability) and tools.equipKind(alt, cfg.minToolDurability, preferAoe) then
          preSwapped = true
        end
      end
      if hasUp then M.digUp(preferAoe) end
      if hasDown then
        local okD, errD = M.digDown(preferAoe)
        if not okD and errD == "bedrock" then bedrockHit = true end
      end
      if preSwapped and prevKind and tools.getCurrentType() ~= prevKind and robot.detect() then
        tools.equipKind(prevKind, cfg.minToolDurability, preferAoe)
      end
    end
  end

  if not isAoe3 then
    return not bedrockHit, bedrockHit and "bedrock" or "ok"
  end

  -- 2) Horizontal cleanup (only directions that belong to this cell)
  local hDirs = {}
  if geo then
    -- Left & right side walls of the 3x3 lane (0 turns if already air!)
    table.insert(hDirs, plan.negCross)
    table.insert(hDirs, plan.posCross)
  end

  -- End-cap wall directly ahead at lane end (0 turns when already facing laneDir!)
  if isLaneEnd then
    table.insert(hDirs, laneDir)
  end

  -- Start-cap wall behind us at lane start (0 turns via Geolyzer if already air!)
  if isLaneStart and (geo or not skipStartBackCap) then
    table.insert(hDirs, (laneDir + 2) % 4)
  end

  local okH, errH = cleanHorizontalDirs(hDirs, plan.bounds, preferAoe)
  if not okH and errH == "bedrock" then
    bedrockHit = true
  end

  return not bedrockHit, bedrockHit and "bedrock" or "ok"
end

-- Zero-turn sweep called at each intermediate step during a lane-to-lane turnaround:
-- catches any leftover end-wall blocks between lanes without destroying the next lane's y+-1 anchors!
function M.sweepTransitionStep(plan, passInfo, endWallDir)
  if not geo or plan.aoe ~= 3 then return true, "ok" end
  if endWallDir ~= nil then
    return cleanHorizontalDirs({ endWallDir }, plan.bounds, 3)
  end
  return true, "ok"
end

-- Check if a 3x3 swing targeting (bx, by, bz) from adjacent robot position (ax, ay, az)
-- keeps ALL 9 affected blocks strictly inside the task's overall 3D bounding box.
local function isSafe3x3Attack(bounds, passInfo, ax, ay, az, bx, by, bz)
  local dx, dy, dz = bx - ax, by - ay, bz - az
  local yLo = passInfo.taskYMin or passInfo.yMin
  local yHi = passInfo.taskYMax or passInfo.yMax
  if dy ~= 0 then
    -- Vertical 3x3 swing spreads +-1 in X and Z at y = by
    return bx > bounds.minX and bx < bounds.maxX and bz > bounds.minZ and bz < bounds.maxZ
  elseif dx ~= 0 then
    -- Horizontal X swing spreads +-1 in Y and Z at x = bx
    return (by - 1 >= yLo) and (by + 1 <= yHi) and bz > bounds.minZ and bz < bounds.maxZ
  else
    -- Horizontal Z swing spreads +-1 in X and Y at z = bz
    return bx > bounds.minX and bx < bounds.maxX and (by - 1 >= yLo) and (by + 1 <= yHi)
  end
end

-- Scan the entire pass volume [bounds.minX..maxX, passInfo.yMin..yMax, bounds.minZ..maxZ]
-- using 3D Geolyzer radar (<= 64 blocks per tile) and return all remaining solid blocks!
function M.scanPassLeftovers(plan, passInfo, skipSet)
  if not geo then return {} end
  if worldYaw == nil and not M.calibrateCompass() then
    return {}
  end

  local b = plan.bounds
  local h = passInfo.yMax - passInfo.yMin + 1
  local relY = passInfo.yMin - M.pos.y

  -- Map the 4 local bounding-box corners to world-relative coordinates
  local wx1, wz1 = localToWorldXZ(b.minX - M.pos.x, b.minZ - M.pos.z)
  local wx2, wz2 = localToWorldXZ(b.maxX - M.pos.x, b.maxZ - M.pos.z)
  local wMinX = math.min(wx1, wx2)
  local wMaxX = math.max(wx1, wx2)
  local wMinZ = math.min(wz1, wz2)
  local wMaxZ = math.max(wz1, wz2)

  -- Clamp to Geolyzer max range (30 blocks)
  wMinX = math.max(-30, wMinX)
  wMaxX = math.min(30, wMaxX)
  wMinZ = math.max(-30, wMinZ)
  wMaxZ = math.min(30, wMaxZ)
  if relY < -30 or (relY + h - 1) > 30 then
    return {}
  end

  -- Choose tile size (tw * td * h <= 64)
  local maxArea = math.floor(64 / math.max(1, h))
  local tileW = math.min(4, maxArea)
  local tileD = math.min(4, math.floor(maxArea / tileW))

  local found = {}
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
                if tasks.inBoundsXZ(b, bx, bz) then
                  local k = bx .. "," .. by .. "," .. bz
                  if not (skipSet and skipSet[k]) then
                    table.insert(found, { x = bx, y = by, z = bz, key = k })
                  end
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

  return found
end

-- 3D Geolyzer Radar Pass Verification & Targeted Cleanup:
-- Scans the entire pass volume after serpentine digging and cleans up ANY remaining
-- unbroken blocks (caves, mixed dirt/stone corners, isolated pockets) with ZERO over-dig!
function M.cleanPassLeftovers(plan, passInfo, onStatus)
  if not geo then return 0, 0 end
  if worldYaw == nil and not M.calibrateCompass() then
    return 0, 0
  end

  local b = plan.bounds
  local skipSet = {}
  local clearedCount = 0
  local bedrockCount = 0
  local has1x1Stone = tools and tools.hasKind("stone", cfg.minToolDurability, 1)
  local has1x1Soft = tools and tools.hasKind("soft", cfg.minToolDurability, 1)

  -- Candidate 6 adjacent offsets from target block (bx, by, bz) -> robot stance (ax, ay, az)
  local ADJ = {
    { dx = 0, dy = -1, dz = 0, side = sides.up },    -- stand below, dig UP
    { dx = 0, dy = 1,  dz = 0, side = sides.down },  -- stand above, dig DOWN
    { dx = -1, dy = 0, dz = 0, dir = 0 },            -- stand at x-1, face +X
    { dx = 1,  dy = 0, dz = 0, dir = 2 },            -- stand at x+1, face -X
    { dx = 0,  dy = 0, dz = -1, dir = 1 },           -- stand at z-1, face +Z
    { dx = 0,  dy = 0, dz = 1,  dir = 3 },           -- stand at z+1, face -Z
  }

  for round = 1, 3 do
    local targets = M.scanPassLeftovers(plan, passInfo, skipSet)
    if #targets == 0 then break end

    if onStatus then
      onStatus(string.format("RADAR R%d: %d left", round, #targets))
    end

    local madeProgress = false
    while #targets > 0 do
      -- Pick nearest remaining target
      local bestIdx = 1
      local bestDist = math.abs(targets[1].x - M.pos.x) + math.abs(targets[1].y - M.pos.y) + math.abs(targets[1].z - M.pos.z)
      for i = 2, #targets do
        local t = targets[i]
        local d = math.abs(t.x - M.pos.x) + math.abs(t.y - M.pos.y) + math.abs(t.z - M.pos.z)
        if d < bestDist then
          bestDist = d
          bestIdx = i
        end
      end
      local tgt = table.remove(targets, bestIdx)

      -- Build ordered candidate attack stances (prefer safe 3x3 stance first, then nearest)
      local stances = {}
      for i = 1, #ADJ do
        local a = ADJ[i]
        local ax, ay, az = tgt.x + a.dx, tgt.y + a.dy, tgt.z + a.dz
        if tasks.inBoundsXZ(b, ax, az) and ay >= passInfo.yMin and ay <= passInfo.yMax then
          local safe3 = isSafe3x3Attack(b, passInfo, ax, ay, az, tgt.x, tgt.y, tgt.z)
          local dist = math.abs(ax - M.pos.x) + math.abs(ay - M.pos.y) + math.abs(az - M.pos.z)
          local score = dist + (safe3 and 0 or 500)
          table.insert(stances, { x = ax, y = ay, z = az, side = a.side, dir = a.dir, safe3 = safe3, score = score })
        end
      end
      table.sort(stances, function(s1, s2) return s1.score < s2.score end)

      local handled = false
      local canDigTransit = (plan.aoe == 1) or has1x1Stone
      local transitAoe = has1x1Stone and 1 or plan.aoe

      for si = 1, #stances do
        local st = stances[si]
        -- Try moving cleanly to this stance (air-first; never swing 3x3 on unsafe edges)
        local okMove = true
        if M.pos.y ~= st.y then
          okMove = M.moveToY(st.y, false)
          if not okMove and canDigTransit then
            okMove = M.moveToY(st.y, true, transitAoe)
          end
        end
        if okMove then
          okMove = M.moveToXZ(st.x, st.z, false)
          if not okMove and canDigTransit then
            okMove = M.moveToXZ(st.x, st.z, true, { preferAoe = transitAoe })
          end
        end
        if okMove and M.pos.y ~= st.y then
          okMove = M.moveToY(st.y, false)
        end

        if okMove and M.pos.x == st.x and M.pos.y == st.y and M.pos.z == st.z then
          local inspectSide = st.side or M.relSide(st.dir)
          local info = M.analyze(inspectSide)
          local kind = tools and tools.toolKindForBlock(info) or nil

          if not kind then
            -- Already cleared by an earlier 3x3 cleanup swing!
            skipSet[tgt.key] = true
            handled = true
          elseif kind == "bedrock" then
            skipSet[tgt.key] = true
            bedrockCount = bedrockCount + 1
            handled = true
          else
            local canUse1x1 = (kind == "soft" and has1x1Soft) or (kind ~= "soft" and has1x1Stone)
            if canUse1x1 or st.safe3 then
              local useAoe = canUse1x1 and 1 or 3
              if st.dir ~= nil then M.face(st.dir) end
              local okD, errD
              if st.side == sides.up then
                okD, errD = M.digUp(useAoe)
              elseif st.side == sides.down then
                okD, errD = M.digDown(useAoe)
              else
                okD, errD = M.digForward(useAoe)
              end
              if okD then
                clearedCount = clearedCount + 1
                madeProgress = true
                handled = true
              elseif errD == "bedrock" then
                skipSet[tgt.key] = true
                bedrockCount = bedrockCount + 1
                handled = true
              end
            elseif (kind == "soft" or kind == "wood") and tools then
              -- True 3D corner soft/wood block with only 3x3 tools: break safely by bare hand (0 over-dig!)
              local savedSlot = tools.unequipToEmpty()
              if savedSlot then
                if st.dir ~= nil then M.face(st.dir) end
                local swingFn = (st.side == sides.up and robot.swingUp)
                  or (st.side == sides.down and robot.swingDown)
                  or robot.swing
                local detectFn = (st.side == sides.up and robot.detectUp)
                  or (st.side == sides.down and robot.detectDown)
                  or robot.detect
                for _ = 1, 8 do
                  swingFn()
                  local blk = detectFn()
                  if not blk then
                    clearedCount = clearedCount + 1
                    madeProgress = true
                    handled = true
                    break
                  end
                end
                tools.reEquipFromSlot(savedSlot)
              else
                skipSet[tgt.key] = true
                handled = true
              end
            else
              -- Isolated stone 3D corner with no 1x1 pickaxe: skip to preserve zero over-dig
              skipSet[tgt.key] = true
              handled = true
            end
          end
          if handled then break end
        end
      end

      if not handled then
        skipSet[tgt.key] = true
      end
      os.sleep(0)
    end

    if not madeProgress then break end
  end

  -- Return to passInfo.walkY at a safe inner XZ so next pass drops straight down cleanly
  if M.pos.y ~= passInfo.walkY then
    M.moveToY(passInfo.walkY, false)
  end
  local sx, sz = tasks.safeInnerXZ(b, plan.aoe == 3, M.pos.x, M.pos.z)
  if M.pos.x ~= sx or M.pos.z ~= sz then
    M.moveToXZ(sx, sz, false)
  end

  return clearedCount, bedrockCount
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
function M.forward(canDig, preferAoe)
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
      if not tryBridgeDown() then
        return false, "hover_limit"
      end
    elseif canDig then
      local dug, derr = M.digForward(preferAoe)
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
        return false, "blocked"
      end
    end
  end
  M.lastMoveDug = didDig
  return false, "blocked"
end

function M.up(canDig, preferAoe)
  for _ = 1, 16 do
    local ok, reason = robot.up()
    if ok then
      M.pos.y = M.pos.y + 1
      return true
    end
    if reason == "impossible move" and not cfg.hasHoverUpgrade then
      return false, "hover_limit"
    elseif canDig then
      local dug, derr = M.digUp(preferAoe)
      if not dug and derr == "bedrock" then
        return false, "bedrock"
      end
    else
      local _, what = robot.detectUp()
      if what == "entity" then
        robot.swingUp()
        os.sleep(0.2)
      else
        return false, "blocked"
      end
    end
  end
  return false, "blocked"
end

function M.down(canDig, preferAoe)
  for _ = 1, 16 do
    local ok = robot.down()
    if ok then
      M.pos.y = M.pos.y - 1
      return true
    end
    if canDig then
      local dug, derr = M.digDown(preferAoe)
      if not dug and derr == "bedrock" then
        return false, "bedrock"
      end
    else
      local _, what = robot.detectDown()
      if what == "entity" then
        robot.swingDown()
        os.sleep(0.2)
      else
        return false, "blocked"
      end
    end
  end
  return false, "blocked"
end

-- Move along X and Z to (tx, tz) with minimal turns, optional step callback,
-- and optional 1-block bedrock hop-over (opts = { preferAoe, onStep, allowHop, maxHopY }).
function M.moveToXZ(tx, tz, canDig, opts)
  opts = opts or {}
  local preferAoe = opts.preferAoe
  local onStep = opts.onStep
  local allowHop = opts.allowHop and canDig
  local baseY = M.pos.y
  local maxHopY = opts.maxHopY or (baseY + 2)

  local function stepToward(targetDir)
    M.face(targetDir)
    local ok, err = M.forward(canDig, preferAoe)
    if ok then
      -- If we had hopped up to clear bedrock, try to descend back to baseY
      while M.pos.y > baseY do
        local okD = M.down(canDig, preferAoe)
        if not okD then break end
      end
      if onStep then onStep() end
      return true
    end

    -- Single-bump bedrock bypass: hop up 1 block (into already-dug air) and step forward
    if err == "bedrock" and allowHop and M.pos.y < maxHopY then
      local okU = M.up(canDig, preferAoe)
      if okU then
        M.face(targetDir)
        local okF, errF = M.forward(canDig, preferAoe)
        if okF then
          if M.pos.y > baseY then M.down(canDig, preferAoe) end
          if onStep then onStep() end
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

-- Step horizontally at Y=0 from Home (0,0,0) to (sx, 0, sz) without breaking surface blocks.
-- If a 1-block surface bump sits at (sx, 0, sz), hops cleanly over via Y=1!
local function moveSurfaceSafe(tx, tz)
  if M.pos.x == tx and M.pos.z == tz then return true end
  local ok = M.moveToXZ(tx, tz, false)
  if ok then return true end
  -- Try hopping over a 1-block surface obstacle via Y + 1
  if M.up(false) then
    local ok2 = M.moveToXZ(tx, tz, false)
    if ok2 then return true end
  end
  return false, "surface_blocked"
end

-- Smart Air-First Return Home:
-- 1. When passIdx > 1, steps vertically into the ALREADY-EXCAVATED previous pass layer
--    (y + 3 for down, y - 3 for up) so it NEVER plows through undug rock while full!
-- 2. Without Hover Upgrade at depth (y < -7), flies in open air to the actual boundary
--    wall shaft (0, y, 0 for all 4 corner origins) and climbs straight up the wall!
function M.returnHome(plan, ctx)
  local bounds = plan and plan.bounds or nil
  local isAoe3 = plan and (plan.aoe == 3) or false
  local passIdx = ctx and ctx.passIdx or 1
  local startY = ctx and ctx.startY or 0
  local vertical = ctx and ctx.vertical or "down"

  if M.pos.y < 0 then
    -- Step UP into already-excavated open air if we are past pass 1
    if passIdx > 1 then
      local airY = math.min(startY - 1, M.pos.y + 3)
      if airY > M.pos.y and airY <= 0 then
        M.moveToY(airY, true, plan and plan.aoe)
      end
    end

    local useWallClimb = (not cfg.hasHoverUpgrade) and (M.pos.y < -7) and (bounds ~= nil)
    if useWallClimb then
      local wx, wz = tasks.wallShaftXZ(bounds, M.pos.x, M.pos.z)
      -- Fly in open air to the wall shaft (never swing 3x3 on the boundary!)
      local okW = M.moveToXZ(wx, wz, not isAoe3)
      if okW then
        local okUp = M.moveToY(0, not isAoe3)
        if okUp then
          M.moveToXZ(0, 0, false)
          M.face(0)
          return true
        end
      end
    end

    -- Standard inner-shaft climb (safe for 3x3 digging if gravel fell into shaft)
    local sx, sz = tasks.safeInnerXZ(bounds, isAoe3, 0, 0)
    M.moveToXZ(sx, sz, true, { preferAoe = plan and plan.aoe })
    M.moveToY(0, true, plan and plan.aoe)
    moveSurfaceSafe(0, 0)
    M.moveToY(0, false)
  elseif M.pos.y > 0 then
    -- Room-UP mode: drop into already-excavated air below before flying horizontally
    if passIdx > 1 and vertical == "up" then
      local airY = math.max(0, M.pos.y - 3)
      M.moveToY(airY, true, plan and plan.aoe)
    end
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

-- Smart Air-First Go To Work:
-- * Pass N -> Pass N+1 (already at target XZ): drops straight down/up to target.y (0 turns).
-- * From Home (0, 0, 0) on Pass > 1: descends in open air to transitY = target.y + 3,
--   flies horizontally in 100% open air to (target.x, target.z), then drops 3 blocks!
-- * From Home (0, 0, 0) on Pass 1: moves cleanly to safeInnerXZ (hops surface obstacles),
--   descends to target.y, then moves to (target.x, target.z).
function M.goToWork(target, plan, ctx)
  local bounds = plan and plan.bounds or nil
  local isAoe3 = plan and (plan.aoe == 3) or false
  local preferAoe = plan and plan.aoe or 1
  local passIdx = ctx and ctx.passIdx or 1
  local startY = ctx and ctx.startY or 0
  local vertical = ctx and ctx.vertical or "down"

  -- Fast path: already at exact target XZ (e.g. seamless 3D serpentine pass transition!)
  if M.pos.x == target.x and M.pos.z == target.z then
    local okY, errY = M.moveToY(target.y, true, preferAoe)
    if target.dir ~= nil then M.face(target.dir) end
    return okY, errY
  end

  local atHome = (M.pos.x == 0 and M.pos.y == 0 and M.pos.z == 0)

  if atHome and target.y < 0 then
    -- Pass > 1: use already-excavated open air above target.y!
    if passIdx > 1 and startY == 0 then
      local transitY = math.min(-1, target.y + 3)
      local canUseHomeShaft = bounds and tasks.inBoundsXZ(bounds, 0, 0) and tasks.isOnBoundaryXZ(bounds, 0, 0)
      local shaftOk = false

      if canUseHomeShaft then
        -- Descend straight down (0, y, 0) in open air (never swings 3x3 on boundary!)
        shaftOk = M.moveToY(transitY, false)
      end

      if not shaftOk then
        -- Fallback to inner shaft if (0, y, 0) was obstructed or center origin
        local sx, sz = tasks.safeInnerXZ(bounds, isAoe3, 0, 0)
        local okS, errS = moveSurfaceSafe(sx, sz)
        if not okS then return false, errS end
        local okD, errD = M.moveToY(transitY, true, preferAoe)
        if not okD then return false, errD end
      end

      -- Fly horizontally in 100% open air to directly above target
      local okXZ, errXZ = M.moveToXZ(target.x, target.z, true, { preferAoe = preferAoe })
      if not okXZ then return false, errXZ end

      -- Drop straight down 3 blocks to target.y
      local okY, errY = M.moveToY(target.y, true, preferAoe)
      if target.dir ~= nil then M.face(target.dir) end
      return okY, errY
    end

    -- Pass 1 (or custom startY < 0): enter via safeInnerXZ so 3x3 never over-digs Home!
    local sx, sz = tasks.safeInnerXZ(bounds, isAoe3, 0, 0)
    local okS, errS = moveSurfaceSafe(sx, sz)
    if not okS then return false, errS end

    local okD, errD = M.moveToY(target.y, true, preferAoe)
    if not okD then return false, errD end

    local okXZ, errXZ = M.moveToXZ(target.x, target.z, true, { preferAoe = preferAoe })
    if target.dir ~= nil then M.face(target.dir) end
    return okXZ, errXZ
  elseif atHome and target.y > 0 and vertical == "up" then
    -- Room-UP from Home (0, 0, 0): climb inside safeInnerXZ or use 1x1 tool before 3x3 swings!
    local sx, sz = tasks.safeInnerXZ(bounds, isAoe3, 0, 0)
    if passIdx > 1 then
      local transitY = math.max(0, target.y - 3)
      -- Already excavated lower pass: move without swinging 3x3 on boundary
      local okS = M.moveToXZ(sx, sz, not isAoe3)
      if not okS then M.moveToXZ(sx, sz, true, { preferAoe = 1 }) end
      M.moveToY(transitY, true, preferAoe)
      local okXZ, errXZ = M.moveToXZ(target.x, target.z, true, { preferAoe = preferAoe })
      if not okXZ then return false, errXZ end
      local okY, errY = M.moveToY(target.y, true, preferAoe)
      if target.dir ~= nil then M.face(target.dir) end
      return okY, errY
    else
      -- Pass 1 of Room-UP: step up to target.y (e.g. Y=1) FIRST with 1x1 preference so we
      -- never break Y=-1 floor below Home, then enter safeInnerXZ!
      if not M.moveToXZ(sx, sz, false) then
        M.moveToY(target.y, true, 1)
        M.moveToXZ(sx, sz, true, { preferAoe = 1 })
      else
        M.moveToY(target.y, true, preferAoe)
      end
      local okXZ, errXZ = M.moveToXZ(target.x, target.z, true, { preferAoe = preferAoe })
      if target.dir ~= nil then M.face(target.dir) end
      return okXZ, errXZ
    end
  else
    -- General resume (e.g. in-place resume after chunk unload / server restart)
    if M.pos.y ~= target.y and passIdx > 1 and target.y < 0 then
      local transitY = math.min(-1, math.max(M.pos.y, target.y + 3))
      if M.pos.y < transitY then
        M.moveToY(transitY, true, preferAoe)
      end
    end
    local okXZ, errXZ = M.moveToXZ(target.x, target.z, true, { preferAoe = preferAoe })
    if not okXZ then return false, errXZ end
    local okY, errY = M.moveToY(target.y, true, preferAoe)
    if target.dir ~= nil then M.face(target.dir) end
    return okY, errY
  end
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
