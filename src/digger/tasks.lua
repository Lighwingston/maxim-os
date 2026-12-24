-- MAXIM-ELECTRONICS // Task Geometry, 3x3 AoE Lane Planner & 3D Serpentine
-- Pure Lua 5.2 logic (offline testable without OpenOS).

local M = {}

M.ORIGINS = { "center", "front_ctr", "front_r", "front_l" }

function M.newTask(opts)
  opts = opts or {}
  local mode = opts.mode or "quarry"
  local origin = opts.origin or "center"
  if origin == "corner" then origin = "front_r" end
  return {
    mode = mode,                           -- "quarry" | "room"
    width = opts.width or 16,              -- Forward axis (X)
    length = opts.length or 16,            -- Side axis (Z)
    height = opts.height or 6,             -- Vertical axis (Y, room mode only)
    startY = opts.startY or 0,             -- Starting Y offset (0, -3, -6, ... skips empty upper layers)
    vertical = (mode == "quarry") and "down" or (opts.vertical or "down"),
    origin = origin,                       -- "center" | "front_ctr" | "front_r" | "front_l"
    aoeMode = opts.aoeMode or "auto",      -- "auto" | "3x3" | "1x1"
    stepY = opts.stepY or 3,               -- 3 (3-high strip) | 1 (single layer)
    trashJunk = opts.trashJunk == true,
  }
end

function M.originLabel(origin)
  if origin == "front_ctr" then return "FRONT-CTR" end
  if origin == "front_r" or origin == "corner" then return "FRONT-R" end
  if origin == "front_l" then return "FRONT-L" end
  return "CENTER"
end

function M.originShort(origin)
  if origin == "front_ctr" then return "FCT" end
  if origin == "front_r" or origin == "corner" then return "FR" end
  if origin == "front_l" then return "FL" end
  return "CTR"
end

-- Resolve effective AoE (1 or 3) for this task given detected tool AoE
function M.resolveAoe(task, detectedAoe)
  if task.aoeMode == "1x1" then return 1 end
  if task.aoeMode == "3x3" then return 3 end
  return (detectedAoe == 3) and 3 or 1
end

-- Compute inclusive XZ bounds relative to robot Home (0, 0, 0) facing +X (Right = +Z, Left = -Z)
function M.computeBounds(task)
  local w = math.max(1, math.floor(task.width or 1))
  local l = math.max(1, math.floor(task.length or 1))
  local origin = task.origin or "center"

  if origin == "front_ctr" then
    local minZ = -math.floor((l - 1) / 2)
    return {
      minX = 0, maxX = w - 1,
      minZ = minZ, maxZ = minZ + l - 1,
      width = w, length = l,
    }
  elseif origin == "front_r" or origin == "corner" then
    return {
      minX = 0, maxX = w - 1,
      minZ = 0, maxZ = l - 1,
      width = w, length = l,
    }
  elseif origin == "front_l" then
    return {
      minX = 0, maxX = w - 1,
      minZ = -(l - 1), maxZ = 0,
      width = w, length = l,
    }
  end

  -- Default: "center"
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

-- Choose optimal travel axis ("x" or "z") to minimize turns and maximize straight runs.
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

  return {
    axis = axis,
    lanes = lanes,
    laneCount = #lanes,
    stepMin = walkMin,
    stepMax = walkMax,
    stepCount = walkMax - walkMin + 1,
    aoe = effAoe,
    capNeg = (effAoe == 3),
    capPos = (effAoe == 3),
    bounds = bounds,
  }
end

-- 3D Serpentine coordinate lookup (0-indexed laneIdx and stepIdx, 1-indexed passIdx).
function M.cellXZ(plan, passIdx, laneIdx, stepIdx)
  local revPass = ((passIdx % 2) == 0)
  local actualLaneIdx = revPass and (plan.laneCount - 1 - laneIdx) or laneIdx
  local laneCoord = plan.lanes[actualLaneIdx + 1]

  local revStep = ((laneIdx % 2) == 1)
  if revPass and ((plan.laneCount % 2) == 1) then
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
function M.planPass(task, passIdx, detectedAoe)
  local aoe = M.resolveAoe(task, detectedAoe)
  local step = (task.stepY == 3 or aoe == 3) and 3 or 1
  local offset = (passIdx - 1) * step
  local baseY = math.floor(task.startY or 0)

  if task.mode == "quarry" then
    if step == 3 then
      local topY = baseY - (offset + 1)
      return {
        walkY = topY - 1,
        digUp = true,
        digDown = true,
        aoe3 = (aoe == 3),
      }
    else
      return {
        walkY = baseY - (offset + 1),
        digUp = false,
        digDown = false,
        aoe3 = false,
      }
    end
  end

  local h = math.max(1, math.floor(task.height or 1))
  local use3 = (step == 3 and h >= 3)
  if not use3 then
    if passIdx > h then return nil end
    local wy = (task.vertical == "up") and (baseY + passIdx - 1) or (baseY - passIdx)
    return { walkY = wy, digUp = false, digDown = false, aoe3 = false }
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
  return { walkY = wy, digUp = true, digDown = true, aoe3 = (aoe == 3) }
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
