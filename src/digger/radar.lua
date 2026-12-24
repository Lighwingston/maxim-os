-- MAXIM-ELECTRONICS // 3D Geolyzer Radar, Local 3x3x3 Corner Scanner & Sneak-1x1 Cleanup v2.0
-- Eliminates blind spots in bottom-left / bottom-right / diagonal corners of a 3x3 zone!

local robot = require("robot")
local component = require("component")
local sides = require("sides")
local os = require("os")
local tasks = require("tasks")

local M = {}

local DX = { [0] = 1, [1] = 0, [2] = -1, [3] = 0 }
local DZ = { [0] = 0, [1] = 1, [2] = 0, [3] = -1 }

local cfg, tools, nav, geo = nil, nil, nil, nil
local worldYaw = nil

function M.init(config, toolsMod, navMod)
  cfg = config
  tools = toolsMod
  nav = navMod
  worldYaw = nil
  geo = component.isAvailable("geolyzer") and component.geolyzer or nil
end

function M.isCalibrated() return worldYaw ~= nil end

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

function M.geoScan(wx, wz, wy, w, d, h)
  if not geo then return nil end
  local ok, data = pcall(geo.scan, wx, wz, wy, w, d, h, false)
  return (ok and type(data) == "table") and data or nil
end

function M.calibrateCompass()
  if not geo then return false end
  if worldYaw ~= nil then return true end
  local data = M.geoScan(-1, -1, 0, 3, 3, 1)
  if not data then return false end
  local wS = { [0] = (data[6] or 0) ~= 0, [1] = (data[8] or 0) ~= 0, [2] = (data[4] or 0) ~= 0, [3] = (data[2] or 0) ~= 0 }
  local lS = {}
  for d = 0, 3 do
    local kind = tools and tools.toolKindForBlock(nav.analyze(nav.relSide(d))) or nil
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

function M.calibrateCompassByMove()
  if not geo then return false end
  if worldYaw ~= nil then return true end
  if M.calibrateCompass() then return true end

  local startDir = nav.dir
  local pre = M.geoScan(-2, -2, -2, 4, 4, 4)
  if not pre then return false end

  local moved = false
  for attempt = 0, 3 do
    if attempt > 0 then nav.turnRight() end
    if not robot.detect() and robot.forward() then
      moved = true
      break
    end
  end
  if not moved then nav.face(startDir); return false end

  local post = M.geoScan(-2, -2, -2, 4, 4, 4)
  local moveDir = nav.dir
  if not robot.back() then
    nav.turnRight(); nav.turnRight(); robot.forward(); nav.turnRight(); nav.turnRight()
  end
  nav.face(startDir)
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

function M.calibrateFromFrontDig(preScan)
  if worldYaw ~= nil or not geo or not preScan then return end
  local post = M.geoScan(-1, -1, 0, 3, 3, 1)
  if not post then return end
  local idxs = { [0] = 6, [1] = 8, [2] = 4, [3] = 2 }
  local foundW, count = nil, 0
  for wd = 0, 3 do
    local i = idxs[wd]
    if (preScan[i] or 0) ~= 0 and (post[i] or 0) == 0 then
      foundW = wd; count = count + 1
    end
  end
  if count == 1 then worldYaw = (foundW - nav.dir) % 4 end
end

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

function M.gridClear(g, x, y, z)
  if not g then return end
  local idx = gridIdx(g, x, y, z)
  if idx and g.solid[idx] then
    g.solid[idx] = nil
    g.count = g.count - 1
  end
end

function M.prune3x3Grid(g, ax, ay, az, bx, by, bz)
  if not g then return end
  local dx, dy = bx - ax, by - ay
  if dy ~= 0 then
    for ox = -1, 1 do
      for oz = -1, 1 do M.gridClear(g, bx + ox, by, bz + oz) end
    end
  elseif dx ~= 0 then
    for oy = -1, 1 do
      for oz = -1, 1 do M.gridClear(g, bx, by + oy, bz + oz) end
    end
  else
    for ox = -1, 1 do
      for oy = -1, 1 do M.gridClear(g, bx + ox, by + oy, bz) end
    end
  end
end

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

-- Real-time 27-voxel (3x3x3) omnidirectional corner scanner!
-- Sees bottom-left, bottom-right, top-left, top-right, and behind-corners around the robot,
-- and clears any missed corner blocks immediately using 3x3 (when safe) or Shift+Dig 1x1 (`preferAoe = 1`).
function M.clearLocal3x3Corners(plan, passInfo, g)
  if not geo then return true, "ok" end
  if worldYaw == nil and not M.calibrateCompass() then return true, "ok" end

  local data = M.geoScan(-1, -1, -1, 3, 3, 3)
  if not data then return true, "ok" end

  local b = plan.bounds
  local cx, cy, cz = nav.pos.x, nav.pos.y, nav.pos.z
  local targets = {}
  local bedrockHit = false

  for wy = -1, 1 do
    local ty = cy + wy
    if ty >= passInfo.yMin and ty <= passInfo.yMax then
      for wz = -1, 1 do
        for wx = -1, 1 do
          if not (wx == 0 and wy == 0 and wz == 0) then
            local val = data[(wx + 1) + ((wz + 1) + (wy + 1) * 3) * 3 + 1]
            local lx, lz = worldToLocalXZ(wx, wz)
            local tx, tz = cx + lx, cz + lz
            if tasks.inBoundsXZ(b, tx, tz) then
              if val and val > 0 then
                if val > 90 then
                  -- Bedrock hardness (~ -1 or high density in scan; verify before skipping)
                  M.gridClear(g, tx, ty, tz)
                else
                  table.insert(targets, { x = tx, y = ty, z = tz, dist = math.abs(lx) + math.abs(wy) + math.abs(lz) })
                end
              else
                M.gridClear(g, tx, ty, tz)
              end
            end
          end
        end
      end
    end
  end

  if #targets == 0 then return true, "ok" end

  -- First pass: clear any direct 6-neighbors (dist == 1) from current center without moving!
  local remaining = {}
  for i = 1, #targets do
    local t = targets[i]
    if t.dist == 1 then
      local safe3 = (plan.aoe == 3) and isSafe3x3Attack(b, passInfo, cx, cy, cz, t.x, t.y, t.z)
      local useAoe = safe3 and 3 or 1
      local okD, errD = true, nil
      if t.y > cy then
        okD, errD = nav.digUp(useAoe)
      elseif t.y < cy then
        okD, errD = nav.digDown(useAoe)
      else
        local dir = (t.x > cx and 0) or (t.x < cx and 2) or (t.z > cz and 1) or 3
        nav.face(dir)
        okD, errD = nav.digForward(useAoe)
      end
      if not okD and errD == "bedrock" then bedrockHit = true end
      if okD and useAoe == 3 and tools and tools.getCurrentAoe() == 3 then
        M.prune3x3Grid(g, cx, cy, cz, t.x, t.y, t.z)
      else
        M.gridClear(g, t.x, t.y, t.z)
      end
    else
      table.insert(remaining, t)
    end
  end

  if #remaining == 0 then
    return not bedrockHit, bedrockHit and "bedrock" or "ok"
  end

  -- Re-scan 3x3x3 to check if the 3x3 direct-neighbor swings already wiped out the diagonal corners!
  local post = M.geoScan(-1, -1, -1, 3, 3, 3)
  local corners = {}
  if post then
    for i = 1, #remaining do
      local t = remaining[i]
      local wx, wz = localToWorldXZ(t.x - cx, t.z - cz)
      local wy = t.y - cy
      local val = post[(wx + 1) + ((wz + 1) + (wy + 1) * 3) * 3 + 1]
      if val and val > 0 then
        table.insert(corners, t)
      else
        M.gridClear(g, t.x, t.y, t.z)
      end
    end
  end

  if #corners == 0 then
    return not bedrockHit, bedrockHit and "bedrock" or "ok"
  end

  -- Surgical corner snipe: step 1 block horizontally toward the corner, break with 1x1 sneak-dig (or safe 3x3), and return to lane center!
  local savedX, savedY, savedZ, savedDir = nav.pos.x, nav.pos.y, nav.pos.z, nav.dir
  for i = 1, #corners do
    local t = corners[i]
    -- Re-verify via grid/position in case previous corner swing cleared it
    local stepX, stepZ = savedX, savedZ
    if t.y ~= savedY then
      -- Bottom-left / bottom-right / top-corner: stand directly under/over `(t.x, savedY, t.z)` OR adjacent horizontally at `(t.x, savedY, savedZ)` and step
      stepX, stepZ = t.x, t.z
    else
      -- Horizontal diagonal `(dx != 0, dz != 0, dy == 0)`: step along X first, face Z
      stepX, stepZ = t.x, savedZ
    end

    if tasks.inBoundsXZ(b, stepX, stepZ) then
      local okMove = nav.moveToXZ(stepX, stepZ, true, { preferAoe = 1 })
      if okMove and nav.pos.x == stepX and nav.pos.z == stepZ then
        local safe3 = (plan.aoe == 3) and isSafe3x3Attack(b, passInfo, nav.pos.x, nav.pos.y, nav.pos.z, t.x, t.y, t.z)
        local useAoe = safe3 and 3 or 1
        local okD, errD
        if t.y > nav.pos.y then
          okD, errD = nav.digUp(useAoe)
        elseif t.y < nav.pos.y then
          okD, errD = nav.digDown(useAoe)
        elseif t.x ~= nav.pos.x or t.z ~= nav.pos.z then
          local dir = (t.x > nav.pos.x and 0) or (t.x < nav.pos.x and 2) or (t.z > nav.pos.z and 1) or 3
          nav.face(dir)
          okD, errD = nav.digForward(useAoe)
        else
          okD = true
        end
        if not okD and errD == "bedrock" then bedrockHit = true end
        M.gridClear(g, t.x, t.y, t.z)
      end
    end
  end

  -- Always return cleanly to the exact lane center & pose
  if nav.pos.y ~= savedY then nav.moveToY(savedY, true, 1) end
  if nav.pos.x ~= savedX or nav.pos.z ~= savedZ then
    nav.moveToXZ(savedX, savedZ, true, { preferAoe = 1 })
  end
  nav.face(savedDir)

  return not bedrockHit, bedrockHit and "bedrock" or "ok"
end

function M.scanPassGrid(plan, passInfo, skipGrid)
  if not geo then return nil end
  if worldYaw == nil and not M.calibrateCompass() then return nil end

  local b = plan.bounds
  local h = passInfo.yMax - passInfo.yMin + 1
  local relY = passInfo.yMin - nav.pos.y

  local wx1, wz1 = localToWorldXZ(b.minX - nav.pos.x, b.minZ - nav.pos.z)
  local wx2, wz2 = localToWorldXZ(b.maxX - nav.pos.x, b.maxZ - nav.pos.z)
  local rawMinX, rawMaxX = math.min(wx1, wx2), math.max(wx1, wx2)
  local rawMinZ, rawMaxZ = math.min(wz1, wz2), math.max(wz1, wz2)
  local wMinX, wMaxX = math.max(-30, rawMinX), math.min(30, rawMaxX)
  local wMinZ, wMaxZ = math.max(-30, rawMinZ), math.min(30, rawMaxZ)
  if relY < -30 or (relY + h - 1) > 30 or wMinX > wMaxX or wMinZ > wMaxZ then
    return nil
  end

  local g = {
    solid = {}, count = 0,
    complete = (wMinX == rawMinX and wMaxX == rawMaxX and wMinZ == rawMinZ and wMaxZ == rawMaxZ),
    minX = b.minX, maxX = b.maxX, minZ = b.minZ, maxZ = b.maxZ,
    yMin = passInfo.yMin, yMax = passInfo.yMax,
    spanX = b.maxX - b.minX + 1, spanZ = b.maxZ - b.minZ + 1, spanY = h,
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
      local data = M.geoScan(wx, wz, relY, cw, cd, h)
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
                local idx = gridIdx(g, nav.pos.x + lx, by, nav.pos.z + lz)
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

function M.cleanPassLeftovers(plan, passInfo, onStatus, initialGrid)
  if not geo then return 0, 0 end
  if worldYaw == nil and not M.calibrateCompass() then return 0, 0 end

  local b = plan.bounds
  local skipGrid = {}
  local clearedCount, bedrockCount = 0, 0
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
            local dist = math.abs(ax - nav.pos.x) + math.abs(ay - nav.pos.y) + math.abs(az - nav.pos.z)
            -- With Shift+Dig 1x1 (`sneaky = true`), non-3x3 corner hits are cheap & 100% safe!
            local score = dist - (hits * 18) + (safe3 and 0 or 45)
            if score < bestScore then
              bestScore = score
              bestIdx, bestBx, bestBy, bestBz = idx, bx, by, bz
              bestSt = { x = ax, y = ay, z = az, side = a.side, dir = a.dir, safe3 = safe3 }
            end
          end
        end
      end

      if not bestSt then break end

      local canDig1x1 = (plan.aoe == 1) or (tools and tools.canBreak1x1("stone", cfg.minToolDurability))
      local okM = true
      if nav.pos.y ~= bestSt.y then
        okM = nav.moveToY(bestSt.y, false) or (canDig1x1 and nav.moveToY(bestSt.y, true, 1))
      end
      if okM then
        okM = nav.moveToXZ(bestSt.x, bestSt.z, false) or (canDig1x1 and nav.moveToXZ(bestSt.x, bestSt.z, true, { preferAoe = 1 }))
      end
      if okM and nav.pos.y ~= bestSt.y then okM = nav.moveToY(bestSt.y, false) or (canDig1x1 and nav.moveToY(bestSt.y, true, 1)) end

      if okM and nav.pos.x == bestSt.x and nav.pos.y == bestSt.y and nav.pos.z == bestSt.z then
        local inspectSide = bestSt.side or nav.relSide(bestSt.dir)
        local kind = tools and tools.toolKindForBlock(nav.analyze(inspectSide)) or nil
        if not kind then
          M.gridClear(g, bestBx, bestBy, bestBz)
        elseif kind == "bedrock" then
          skipGrid[bestIdx] = true; M.gridClear(g, bestBx, bestBy, bestBz)
          bedrockCount = bedrockCount + 1
        else
          local can1 = tools and tools.canBreak1x1(kind, cfg.minToolDurability) or (plan.aoe == 1)
          if bestSt.safe3 or can1 then
            local useAoe = bestSt.safe3 and 3 or 1
            if bestSt.dir ~= nil then nav.face(bestSt.dir) end
            local okD, errD
            if bestSt.side == sides.up then okD, errD = nav.digUp(useAoe)
            elseif bestSt.side == sides.down then okD, errD = nav.digDown(useAoe)
            else okD, errD = nav.digForward(useAoe) end
            if okD then
              clearedCount = clearedCount + 1; madeProgress = true
              if useAoe == 3 and tools and tools.getCurrentAoe() == 3 then
                M.prune3x3Grid(g, bestSt.x, bestSt.y, bestSt.z, bestBx, bestBy, bestBz)
              else
                M.gridClear(g, bestBx, bestBy, bestBz)
              end
            elseif errD == "bedrock" then
              skipGrid[bestIdx] = true; M.gridClear(g, bestBx, bestBy, bestBz)
              bedrockCount = bedrockCount + 1
            else
              skipGrid[bestIdx] = true; M.gridClear(g, bestBx, bestBy, bestBz)
            end
          elseif (kind == "soft" or kind == "wood") and tools then
            local savedSlot = tools.unequipToEmpty()
            if savedSlot then
              if bestSt.dir ~= nil then nav.face(bestSt.dir) end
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
            M.gridClear(g, bestBx, bestBy, bestBz)
          else
            skipGrid[bestIdx] = true; M.gridClear(g, bestBx, bestBy, bestBz)
          end
        end
      else
        skipGrid[bestIdx] = true; M.gridClear(g, bestBx, bestBy, bestBz)
      end
      os.sleep(0)
    end
    if not madeProgress then break end
  end

  if nav.pos.y ~= passInfo.walkY then nav.moveToY(passInfo.walkY, false) end
  local sx, sz = tasks.safeInnerXZ(b, plan.aoe == 3, nav.pos.x, nav.pos.z)
  if nav.pos.x ~= sx or nav.pos.z ~= sz then nav.moveToXZ(sx, sz, false) end
  return clearedCount, bedrockCount
end

return M
