-- MAXIM-ELECTRONICS // Task Geometry & Serpentine Lane Planner v5.0
-- Pure Lua 5.2/5.3 logic (offline testable without OpenOS, shared with COMPLEX).
-- One robot move can expose at most 9 new blocks, so the optimum is 1 swing + 1 move per 3x3 slice.
-- A serpentine of 3-wide lanes reaches it; the planner only has to minimise turns and transit:
-- it scores all 8 variants (axis x start side x start end) and takes the cheapest from the current pose.

local M = {}

M.ORIGINS = { "bot_left", "bot_right", "top_left", "top_right", "center" }

local function normalizeOrigin(origin)
  if origin == "corner" or origin == "front_r" or origin == "front_ctr" then return "bot_left"
  elseif origin == "front_l" then return "bot_right" end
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
    startY = opts.startY or 0,                   -- Starting Y offset
    vertical = (mode == "quarry") and "down" or (opts.vertical or "down"),
    origin = normalizeOrigin(opts.origin),
    aoeMode = opts.aoeMode or "auto",            -- "auto" | "3x3" | "1x1"
    stepY = opts.stepY or 3,                     -- 3 (3-high strip) | 1 (single layer)
    trashJunk = opts.trashJunk ~= false,         -- keep only ores & co. (loot.lua)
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
  local minX = -math.floor((w - 1) / 2)
  local minZ = -math.floor((l - 1) / 2)
  return { minX = minX, maxX = minX + w - 1, minZ = minZ, maxZ = minZ + l - 1, width = w, length = l }
end

function M.inBoundsXZ(bounds, x, z)
  return x >= bounds.minX and x <= bounds.maxX and z >= bounds.minZ and z <= bounds.maxZ
end

function M.isOnBoundaryXZ(bounds, x, z)
  if not bounds then return false end
  return x == bounds.minX or x == bounds.maxX or z == bounds.minZ or z == bounds.maxZ
end

function M.wallShaftXZ(bounds, x, z)
  if not bounds then return 0, 0 end
  if M.inBoundsXZ(bounds, 0, 0) and M.isOnBoundaryXZ(bounds, 0, 0) then return 0, 0 end
  local cx = math.max(bounds.minX, math.min(bounds.maxX, x))
  local cz = math.max(bounds.minZ, math.min(bounds.maxZ, z))
  local dMinX, dMaxX = math.abs(cx - bounds.minX), math.abs(cx - bounds.maxX)
  local dMinZ, dMaxZ = math.abs(cz - bounds.minZ), math.abs(cz - bounds.maxZ)
  local best = math.min(dMinX, dMaxX, dMinZ, dMaxZ)
  if best == dMinX then return bounds.minX, cz end
  if best == dMaxX then return bounds.maxX, cz end
  if best == dMinZ then return cx, bounds.minZ end
  return cx, bounds.maxZ
end

-- Exact 1D lane centers covering [minV..maxV] with AoE 1 or 3 (stays strictly inside [minV+1..maxV-1] for AoE 3)
function M.planLanes(minV, maxV, aoe)
  local span = maxV - minV + 1
  local lanes = {}
  if aoe == 3 and span >= 3 then
    if span == 3 then return { minV + 1 }
    elseif span == 4 then return { minV + 1, maxV - 1 } end
    local D = span - 3
    local n2 = (D % 3 == 0) and 0 or ((D % 3 == 1) and 2 or 1)
    local n3 = (D - 2 * n2) / 3
    local cur = minV + 1
    table.insert(lanes, cur)
    for _ = 1, n3 do cur = cur + 3; table.insert(lanes, cur) end
    for _ = 1, n2 do cur = cur + 2; table.insert(lanes, cur) end
    return lanes
  end
  for v = minV, maxV do table.insert(lanes, v) end
  return lanes
end

local function laneListUp(minV, maxV, aoe)
  local out = {}
  if aoe == 3 and maxV - minV + 1 == 4 then
    -- A second wide lane would have an already-dug centre (nothing to hit): finish the 4th column 1x1.
    return { { c = minV + 1, wide = true }, { c = maxV, wide = false } }
  end
  local cs = M.planLanes(minV, maxV, aoe)
  for i = 1, #cs do out[i] = { c = cs[i], wide = (aoe == 3) } end
  return out
end

-- Lane list { c = centre, wide = bool } covering [minV..maxV].
-- wide = 3-block lane dug with full 3x3 swings, narrow = 1-block lane dug with Shift (sneaky) swings.
-- Sizes that 3 does not divide need lanes that overlap finished ones: those must come LAST, otherwise the robot stands
-- at the edge of a full 3x3 wall and takes 2x3 of it. rev = the lanes are dug from maxV to minV.
local function laneList(minV, maxV, aoe, rev)
  if rev then
    local up = laneListUp(minV, maxV, aoe)
    for i = 1, #up do up[i].c = minV + maxV - up[i].c end
    return up
  end
  return laneListUp(minV, maxV, aoe)
end

-- Serpentine for variant `key` (1..8): bit0 = axis z, bit1 = reversed lane order, bit2 = reversed start end.
local function buildSerpentine(b, aoe, key)
  local k = key - 1
  local axisZ, revLane, rev = k % 2 == 1, math.floor(k / 2) % 2 == 1, math.floor(k / 4) % 2 == 1
  local lanes = axisZ and laneList(b.minX, b.maxX, aoe, revLane) or laneList(b.minZ, b.maxZ, aoe, revLane) -- in digging order
  local lo, hi = axisZ and b.minZ or b.minX, axisZ and b.maxZ or b.maxX
  local segs, total = {}, 0
  for i = 1, #lanes do
    local ln = lanes[i]
    local inset = ln.wide and 1 or 0
    local s, e = lo + inset, hi - inset
    if rev then s, e = e, s end
    local steps = math.abs(e - s) + 1
    segs[i] = {
      x1 = axisZ and ln.c or s, z1 = axisZ and s or ln.c, x2 = axisZ and ln.c or e, z2 = axisZ and e or ln.c,
      dir = axisZ and (rev and 3 or 1) or (rev and 2 or 0), steps = steps, wide = ln.wide,
    }
    total = total + steps
    rev = not rev
  end
  return segs, total, axisZ and "z" or "x"
end

-- Transit + dig + turn time in ticks (move/turn = 10, 3x3 swing ~ 7, narrow cell ~ 4 swings).
local function variantCost(segs, x, z, dir)
  local s1 = segs[1]
  local cost = (math.abs(s1.x1 - x) + math.abs(s1.z1 - z)) * 10
  if dir then local d = (s1.dir - dir) % 4; cost = cost + (d == 3 and 1 or d) * 10 end
  for i = 1, #segs do
    cost = cost + segs[i].steps * (segs[i].wide and 17 or 38)
    if i > 1 then cost = cost + 20 end
  end
  return cost
end

-- `key` pins a variant (resume after reboot / COMPLEX map); otherwise the cheapest one from the pose is used.
function M.planFromBounds(bounds, aoe, x, z, dir, key)
  local eff = (aoe == 3 and bounds.maxX - bounds.minX >= 2 and bounds.maxZ - bounds.minZ >= 2) and 3 or 1
  if not key then
    local best = math.huge
    for k = 1, 8 do
      local c = variantCost(buildSerpentine(bounds, eff, k), x or 0, z or 0, dir)
      if c < best then best, key = c, k end
    end
  end
  local segs, total, axis = buildSerpentine(bounds, eff, key)
  return {
    key = key, aoe = eff, bounds = bounds, segments = segs, segCount = #segs, totalSteps = total,
    axis = axis, laneCount = #segs, stepCount = math.max(1, math.floor(total / #segs)),
  }
end

function M.buildScanPlan(task, detectedAoe, x, z, dir, key)
  local aoe = M.resolveAoe(task, detectedAoe)
  if task.mode ~= "quarry" and (task.height or 1) < 3 then aoe = 1 end -- a 3x3 swing would cut floor/ceiling
  return M.planFromBounds(M.computeBounds(task), aoe, x, z, dir, key)
end

-- Exact `(x, z, dir)` for 0-indexed `segIdx` (0..segCount-1) and `stepIdx` (0..seg.steps-1)
function M.segCellXZ(plan, segIdx, stepIdx)
  local seg = plan.segments[segIdx + 1]
  if not seg then return 0, 0, 0 end
  local x, z = seg.x1, seg.z1
  if seg.dir == 0 then x = x + stepIdx
  elseif seg.dir == 1 then z = z + stepIdx
  elseif seg.dir == 2 then x = x - stepIdx
  else z = z - stepIdx end
  return x, z, seg.dir
end

-- Has column (x, z) been dug in the current pass? (COMPLEX zone map)
function M.isCleared(plan, segIdx, stepIdx, x, z)
  for i = 1, math.min(segIdx + 1, plan.segCount) do
    local sg = plan.segments[i]
    local half = sg.wide and 1 or 0
    local alongX = sg.dir == 0 or sg.dir == 2
    if math.abs((alongX and z or x) - (alongX and sg.z1 or sg.x1)) <= half then
      if i <= segIdx then return true end
      local s = sg.dir < 2 and 1 or -1
      if ((alongX and x or z) - (alongX and sg.x1 or sg.z1)) * s <= stepIdx + half then return true end
    end
  end
  return false
end

function M.planPass(task, passIdx, detectedAoe)
  local aoe = M.resolveAoe(task, detectedAoe)
  local step = (task.stepY ~= 1 or aoe == 3) and 3 or 1
  local offset = (passIdx - 1) * step
  local top = math.floor(task.startY or 0)
  local shift = step == 3 and task.vertical ~= "up" and task.shift or 0 -- the ground starts this much lower (found by the scanner)
  local baseY = top - shift

  if task.mode == "quarry" then
    if step == 3 then
      local wy = baseY - (offset + 2)
      return {
        walkY = wy, yMin = wy - 1, yMax = wy + 1,
        taskYMin = -9999, taskYMax = top - 1,
        digUp = true, digDown = true, aoe3 = (aoe == 3),
      }
    else
      local wy = baseY - (offset + 1)
      return {
        walkY = wy, yMin = wy, yMax = wy,
        taskYMin = -9999, taskYMax = top - 1,
        digUp = false, digDown = false, aoe3 = false,
      }
    end
  end

  local h = math.max(1, math.floor(task.height or 1) - shift)
  local taskYMin = (task.vertical == "up") and baseY or (baseY - h)
  local taskYMax = (task.vertical == "up") and (baseY + h - 1) or (top - 1)
  local use3 = (step == 3 and h >= 3)
  if not use3 then
    if passIdx > h then return nil end
    local wy = (task.vertical == "up") and (baseY + passIdx - 1) or (baseY - passIdx)
    return {
      walkY = wy, yMin = wy, yMax = wy,
      taskYMin = taskYMin, taskYMax = taskYMax,
      digUp = false, digDown = false, aoe3 = false,
    }
  end

  local yCenters
  if task.vertical == "up" then
    yCenters = M.planLanes(baseY, baseY + h - 1, 3)
  else
    yCenters = M.planLanes(baseY - h, baseY - 1, 3)
    for i = 1, #yCenters do yCenters[i] = 2 * baseY - h - 1 - yCenters[i] end -- mirrored: full layers from the top, overlap last
  end

  local wy = yCenters[passIdx]
  if not wy then return nil end
  return {
    walkY = wy, yMin = wy - 1, yMax = wy + 1,
    taskYMin = taskYMin, taskYMax = taskYMax,
    digUp = true, digDown = true, aoe3 = (aoe == 3),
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
  return (task.mode == "quarry") and (area * 60) or (area * task.height)
end

return M
