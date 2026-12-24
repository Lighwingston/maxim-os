-- MAXIM-ELECTRONICS // Task Geometry, Layer Planner & Queue Engine
-- Pure Lua 5.2 logic (offline testable without OpenOS).

local M = {}

function M.newTask(opts)
  opts = opts or {}
  local mode = opts.mode or "quarry"
  return {
    mode = mode,                           -- "quarry" | "room"
    width = opts.width or 16,              -- X axis
    length = opts.length or 16,            -- Z axis
    height = opts.height or 6,             -- Y axis (room mode only)
    vertical = (mode == "quarry") and "down" or (opts.vertical or "down"),
    origin = opts.origin or "center",      -- "center" | "corner"
    stepY = opts.stepY or 3,               -- 3 (3-high strip) | 1 (single layer)
    trashJunk = opts.trashJunk == true,
  }
end

-- Compute inclusive XZ bounds relative to robot Home (0, 0, 0)
function M.computeBounds(task)
  local w = math.max(1, math.floor(task.width or 1))
  local l = math.max(1, math.floor(task.length or 1))
  if task.origin == "corner" then
    return {
      minX = 0,
      maxX = w - 1,
      minZ = 0,
      maxZ = l - 1,
      width = w,
      length = l,
    }
  end
  -- Default: "center" (symmetrical around robot's starting block)
  local minX = -math.floor((w - 1) / 2)
  local minZ = -math.floor((l - 1) / 2)
  return {
    minX = minX,
    maxX = minX + w - 1,
    minZ = minZ,
    maxZ = minZ + l - 1,
    width = w,
    length = l,
  }
end

-- Compute total horizontal passes for a fixed-height room (or nil for quarry-to-bedrock)
function M.totalPasses(task)
  if task.mode == "quarry" then
    return nil
  end
  local h = math.max(1, math.floor(task.height or 1))
  local step = (task.stepY == 3) and 3 or 1
  return math.ceil(h / step)
end

-- Plan a vertical pass (1-indexed).
-- Returns { walkY, digUp, digDown } or nil if task is finished.
function M.planPass(task, passIdx)
  local step = (task.stepY == 3) and 3 or 1
  local offset = (passIdx - 1) * step

  if task.mode == "quarry" then
    -- Dig down starting from Y = -1 (leaves Home Dock at Y = 0 intact)
    if step == 3 then
      local topY = -(offset + 1)
      return {
        walkY = topY - 1, -- robot clears topY (up), walkY (mid), walkY-1 (down)
        digUp = true,
        digDown = true,
      }
    else
      return {
        walkY = -(offset + 1),
        digUp = false,
        digDown = false,
      }
    end
  end

  -- Fixed-height ROOM mode
  local h = math.max(1, math.floor(task.height or 1))
  if offset >= h then
    return nil
  end
  local rem = h - offset

  if task.vertical == "up" then
    -- Dig up starting from Y = 0
    if step == 3 and rem >= 3 then
      return { walkY = offset + 1, digUp = true, digDown = true }
    elseif step == 3 and rem == 2 then
      return { walkY = offset, digUp = true, digDown = false }
    else
      return { walkY = offset, digUp = false, digDown = false }
    end
  else
    -- Dig down starting from Y = -1
    local topY = -(offset + 1)
    if step == 3 and rem >= 3 then
      return { walkY = topY - 1, digUp = true, digDown = true }
    elseif step == 3 and rem == 2 then
      return { walkY = topY, digUp = false, digDown = true }
    else
      return { walkY = topY, digUp = false, digDown = false }
    end
  end
end

-- Serpentine (boustrophedon) XZ coordinate for (rowIdx, colIdx), both 0-indexed
-- rowIdx: 0 .. (length - 1), colIdx: 0 .. (width - 1)
function M.serpentineXZ(bounds, rowIdx, colIdx)
  local z = bounds.minZ + rowIdx
  local x
  if (rowIdx % 2) == 0 then
    x = bounds.minX + colIdx
  else
    x = bounds.maxX - colIdx
  end
  return x, z
end

function M.formatSummary(task)
  local orig = (task.origin == "corner") and "CRN" or "CTR"
  if task.mode == "quarry" then
    return string.format("QUARRY %dx%d %s", task.width, task.length, orig)
  end
  local dir = (task.vertical == "up") and "UP" or "DN"
  return string.format("ROOM %dx%dx%d %s %s", task.width, task.length, task.height, dir, orig)
end

function M.estimateBlocks(task)
  local area = task.width * task.length
  if task.mode == "quarry" then
    -- Rough estimate assuming ~60 layers to bedrock
    return area * 60
  end
  return area * task.height
end

return M
