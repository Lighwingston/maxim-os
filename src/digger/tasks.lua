-- MAXIM-ELECTRONICS // Task Geometry, 3x3 AoE Lane Planner & 3D Serpentine v3.0
-- Pure Lua 5.2 logic (offline testable without OpenOS).

local M = {}

-- Selectable robot placement relative to the excavation area (Forward=+X, Right=+Z):
--   bot_left  : Robot at bottom-left corner  (digs Forward + Right)
--   bot_right : Robot at bottom-right corner (digs Forward + Left)
--   top_left  : Robot at top-left corner     (digs Back + Right)
--   top_right : Robot at top-right corner    (digs Back + Left)
--   center    : Robot at center of area
M.ORIGINS = { "bot_left", "bot_right", "top_left", "top_right", "center" }

local function normalizeOrigin(origin)
  if origin == "corner" or origin == "front_r" or origin == "front_ctr" then
    return "bot_left"
  elseif origin == "front_l" then
    return "bot_right"
  end
  if origin == "bot_left" or origin == "bot_right" or origin == "top_left" or origin == "top_right" or origin == "center" then
    return origin
  end
  return "bot_left"
end

function M.newTask(opts)
  opts = opts or {}
  local mode = opts.mode or "quarry"
  return {
    mode = mode,                                 -- "quarry" | "room"
    width = opts.width or 16,                    -- Forward/Back axis (X)
    length = opts.length or 16,                  -- Left/Right axis (Z)
    height = opts.height or 6,                   -- Vertical axis (Y, room mode only)
    startY = opts.startY or 0,                   -- Starting Y offset (0, -3, -6, ...)
    vertical = (mode == "quarry") and "down" or (opts.vertical or "down"),
    origin = normalizeOrigin(opts.origin),       -- default: "bot_left"
    aoeMode = opts.aoeMode or "auto",            -- "auto" | "3x3" | "1x1"
    stepY = opts.stepY or 3,                     -- 3 (3-high strip) | 1 (single layer)
    trashJunk = opts.trashJunk == true,
  }
end

function M.originLabel(origin)
  origin = normalizeOrigin(origin)
  if origin == "bot_left" then return "BOT-LEFT" end
  if origin == "bot_right" then return "BOT-RIGHT" end
  if origin == "top_left" then return "TOP-LEFT" end
  if origin == "top_right" then return "TOP-RIGHT" end
  return "CENTER"
end

function M.originShort(origin)
  origin = normalizeOrigin(origin)
  if origin == "bot_left" then return "BL" end
  if origin == "bot_right" then return "BR" end
  if origin == "top_left" then return "TL" end
  if origin == "top_right" then return "TR" end
  return "CTR"
end

function M.resolveAoe(task, detectedAoe)
  if task.aoeMode == "1x1" then return 1 end
  if task.aoeMode == "3x3" then return 3 end
  return (detectedAoe == 3) and 3 or 1
end

-- Compute inclusive XZ bounds relative to robot Home (0, 0, 0) facing +X (Right=+Z, Left=-Z)
function M.computeBounds(task)
  local w = math.max(1, math.floor(task.width or 1))
  local l = math.max(1, math.floor(task.length or 1))
  local origin = normalizeOrigin(task.origin)

  if origin == "bot_left" then
    return { minX = 0, maxX = w - 1, minZ = 0, maxZ = l - 1, width = w, length = l }
  elseif origin == "bot_right" then
    return { minX = 0, maxX = w - 1, minZ = -(l - 1), maxZ = 0, width = w, length = l }
  elseif origin == "top_left" then
    return { minX = -(w - 1), maxX = 0, minZ = 0, maxZ = l - 1, width = w, length = l }
  elseif origin == "top_right" then
    return { minX = -(w - 1), maxX = 0, minZ = -(l - 1), maxZ = 0, width = w, length = l }
  end

  -- "center"
  local minX = -math.floor((w - 1) / 2)
  local minZ = -math.floor((l - 1) / 2)
  return {
    minX = minX, maxX = minX + w - 1,
    minZ = minZ, maxZ = minZ + l - 1,
    width = w, length = l,
  }
end

function M.inBoundsXZ(bounds, x, z)
  return x >= bounds.minX and x <= bounds.maxX and z >= bounds.minZ and z <= bounds.maxZ
end

-- Is (x, z) touching the outer boundary of bounds (adjacent to solid exterior quarry wall)?
function M.isOnBoundaryXZ(bounds, x, z)
  if not bounds then return false end
  return x == bounds.minX or x == bounds.maxX or z == bounds.minZ or z == bounds.maxZ
end

-- Clamp (x, z) to safe inner box [minX+1..maxX-1, minZ+1..maxZ-1] when 3x3 AoE is active
function M.safeInnerXZ(bounds, isAoe3, x, z)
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

-- Best boundary cell inside bounds for hover-free wall climbing (adjacent to exterior solid wall).
-- Prefers Home (0, 0) whenever Home sits on the boundary (all 4 corner origins!).
function M.wallShaftXZ(bounds, x, z)
  if not bounds then return 0, 0 end
  if M.inBoundsXZ(bounds, 0, 0) and M.isOnBoundaryXZ(bounds, 0, 0) then
    return 0, 0
  end
  local cx = math.max(bounds.minX, math.min(bounds.maxX, x))
  local cz = math.max(bounds.minZ, math.min(bounds.maxZ, z))
  local dMinX = math.abs(cx - bounds.minX)
  local dMaxX = math.abs(cx - bounds.maxX)
  local dMinZ = math.abs(cz - bounds.minZ)
  local dMaxZ = math.abs(cz - bounds.maxZ)
  local best = math.min(dMinX, dMaxX, dMinZ, dMaxZ)
  if best == dMinX then return bounds.minX, cz end
  if best == dMaxX then return bounds.maxX, cz end
  if best == dMinZ then return cx, bounds.minZ end
  return cx, bounds.maxZ
end

-- Compute exact lane center coordinates across [minV .. maxV] for AoE 1 or 3.
-- Uses {2, 3} spacing decomposition for span >= 5 so EVERY lane center is >= 2 blocks
-- from the previous lane (guaranteed solid target for 3x3 swings, ZERO over-dig).
function M.planLanes(minV, maxV, aoe)
  local span = maxV - minV + 1
  local lanes = {}

  if aoe == 3 and span >= 3 then
    if span == 3 then
      return { minV + 1 }
    elseif span == 4 then
      return { minV + 1, maxV - 1 }
    end
    local D = span - 3
    local n2 = (D % 3 == 0) and 0 or ((D % 3 == 1) and 2 or 1)
    local n3 = (D - 2 * n2) / 3
    local cur = minV + 1
    table.insert(lanes, cur)
    for _ = 1, n3 do
      cur = cur + 3
      table.insert(lanes, cur)
    end
    for _ = 1, n2 do
      cur = cur + 2
      table.insert(lanes, cur)
    end
    return lanes
  end

  for v = minV, maxV do
    table.insert(lanes, v)
  end
  return lanes
end

-- Choose optimal travel axis and start corner closest to robot Home (0, 0).
function M.buildScanPlan(task, detectedAoe)
  local bounds = M.computeBounds(task)
  local aoe = M.resolveAoe(task, detectedAoe)

  local axis = (bounds.width >= bounds.length) and "x" or "z"
  local laneMin, laneMax, stepMin, stepMax
  if axis == "x" then
    laneMin, laneMax = bounds.minZ, bounds.maxZ
    stepMin, stepMax = bounds.minX, bounds.maxX
  else
    laneMin, laneMax = bounds.minX, bounds.maxX
    stepMin, stepMax = bounds.minZ, bounds.maxZ
  end

  local crossSpan = laneMax - laneMin + 1
  local stepSpan = stepMax - stepMin + 1
  local effAoe = (aoe == 3 and crossSpan >= 3 and stepSpan >= 3) and 3 or 1
  local lanes = M.planLanes(laneMin, laneMax, effAoe)

  local walkMin = (effAoe == 3) and (stepMin + 1) or stepMin
  local walkMax = (effAoe == 3) and (stepMax - 1) or stepMax

  -- Start pass 1 at whichever end of lanes & steps is closest to Home (0, 0)
  local startRevLane = math.abs(lanes[#lanes]) < math.abs(lanes[1])
  local startRevStep = math.abs(walkMax) < math.abs(walkMin)

  return {
    axis = axis,
    posAxis = (axis == "x") and 0 or 1,
    negAxis = (axis == "x") and 2 or 3,
    posCross = (axis == "x") and 1 or 0,
    negCross = (axis == "x") and 3 or 2,
    lanes = lanes,
    laneCount = #lanes,
    stepMin = walkMin,
    stepMax = walkMax,
    stepCount = walkMax - walkMin + 1,
    aoe = effAoe,
    capNeg = (effAoe == 3),
    capPos = (effAoe == 3),
    startRevLane = startRevLane,
    startRevStep = startRevStep,
    bounds = bounds,
  }
end

-- Direction of travel (0..3) along a given passIdx (1-indexed) and laneIdx (0-indexed)
function M.laneDir(plan, passIdx, laneIdx)
  local flipPass = ((passIdx % 2) == 0)
  local revStep = plan.startRevStep
  if (laneIdx % 2) == 1 then revStep = not revStep end
  if flipPass and ((plan.laneCount % 2) == 1) then
    revStep = not revStep
  end
  return revStep and plan.negAxis or plan.posAxis
end

-- 3D Serpentine coordinate lookup (0-indexed laneIdx and stepIdx, 1-indexed passIdx).
function M.cellXZ(plan, passIdx, laneIdx, stepIdx)
  local flipPass = ((passIdx % 2) == 0)
  local revLane = plan.startRevLane
  if flipPass then revLane = not revLane end

  local actualLaneIdx = revLane and (plan.laneCount - 1 - laneIdx) or laneIdx
  local laneCoord = plan.lanes[actualLaneIdx + 1]

  local revStep = plan.startRevStep
  if (laneIdx % 2) == 1 then revStep = not revStep end
  if flipPass and ((plan.laneCount % 2) == 1) then
    revStep = not revStep
  end
  local stepCoord = revStep and (plan.stepMax - stepIdx) or (plan.stepMin + stepIdx)

  if plan.axis == "x" then
    return stepCoord, laneCoord
  else
    return laneCoord, stepCoord
  end
end

-- Plan a vertical pass (1-indexed), shifted by task.startY (default 0).
-- Returns { walkY, yMin, yMax, digUp, digDown, aoe3 } or nil if task is finished.
function M.planPass(task, passIdx, detectedAoe)
  local aoe = M.resolveAoe(task, detectedAoe)
  local step = (task.stepY == 3 or aoe == 3) and 3 or 1
  local offset = (passIdx - 1) * step
  local baseY = math.floor(task.startY or 0)

  if task.mode == "quarry" then
    if step == 3 then
      local topY = baseY - (offset + 1)
      local wy = topY - 1
      return {
        walkY = wy,
        yMin = wy - 1,
        yMax = wy + 1,
        taskYMin = -9999,
        taskYMax = baseY - 1,
        digUp = true,
        digDown = true,
        aoe3 = (aoe == 3),
      }
    else
      local wy = baseY - (offset + 1)
      return {
        walkY = wy,
        yMin = wy,
        yMax = wy,
        taskYMin = -9999,
        taskYMax = baseY - 1,
        digUp = false,
        digDown = false,
        aoe3 = false,
      }
    end
  end

  local h = math.max(1, math.floor(task.height or 1))
  local taskYMin = (task.vertical == "up") and baseY or (baseY - h)
  local taskYMax = (task.vertical == "up") and (baseY + h - 1) or (baseY - 1)
  local use3 = (step == 3 and h >= 3)
  if not use3 then
    if passIdx > h then return nil end
    local wy = (task.vertical == "up") and (baseY + passIdx - 1) or (baseY - passIdx)
    return {
      walkY = wy,
      yMin = wy,
      yMax = wy,
      taskYMin = taskYMin,
      taskYMax = taskYMax,
      digUp = false,
      digDown = false,
      aoe3 = false,
    }
  end

  local yCenters
  if task.vertical == "up" then
    yCenters = M.planLanes(baseY, baseY + h - 1, 3)
  else
    local asc = M.planLanes(baseY - h, baseY - 1, 3)
    yCenters = {}
    for i = #asc, 1, -1 do
      table.insert(yCenters, asc[i])
    end
  end

  local wy = yCenters[passIdx]
  if not wy then return nil end
  return {
    walkY = wy,
    yMin = wy - 1,
    yMax = wy + 1,
    taskYMin = taskYMin,
    taskYMax = taskYMax,
    digUp = true,
    digDown = true,
    aoe3 = (aoe == 3),
  }
end

function M.formatSummary(task)
  local orig = M.originShort(task.origin)
  local yTag = (task.startY and task.startY ~= 0) and (" Y" .. task.startY) or ""
  if task.mode == "quarry" then
    return string.format("QRY %dx%d %s%s", task.width, task.length, orig, yTag)
  end
  local dir = (task.vertical == "up") and "UP" or "DN"
  return string.format("RM %dx%dx%d %s %s%s", task.width, task.length, task.height, dir, orig, yTag)
end

function M.estimateBlocks(task)
  local area = task.width * task.length
  if task.mode == "quarry" then
    return area * 60
  end
  return area * task.height
end

return M
