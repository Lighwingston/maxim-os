-- MAXIM-ELECTRONICS // Crash-Safe State Persistence
-- Uses temp-file + rename so chunk unloads never corrupt saved progress.

local filesystem = require("filesystem")
local serialization = require("serialization")

local M = {}

local function ensureDir(path)
  local dir = filesystem.path(path)
  if dir and not filesystem.exists(dir) then
    filesystem.makeDirectory(dir)
  end
end

-- Pose journal: one short line after every move/turn. open/write/close are direct calls (0 ticks), so the
-- exact position survives a crash or hard restart that hits between two full checkpoints.
local journal, journalPath = nil, nil

local function closeJournal()
  if journal then pcall(journal.close, journal); journal = nil end
end

function M.logPose(path, x, y, z, dir, moving)
  if not journal or journalPath ~= path then
    closeJournal()
    journal, journalPath = io.open(path .. ".pose", "w"), path
    if not journal then return false end
  end
  return pcall(function()
    journal:write(string.format("%d %d %d %d %d;\n", x, y, z, dir, moving or 0))
    journal:flush()
  end)
end

local function lastPose(path)
  local f = io.open(path .. ".pose", "r")
  if not f then return nil end
  local text = f:read("*a") or ""
  f:close()
  local x, y, z, d, m
  for a, b, c, e, f in text:gmatch("(%-?%d+) (%-?%d+) (%-?%d+) (%d) ?(%d?);") do x, y, z, d, m = a, b, c, e, f end
  return x and { x = tonumber(x), y = tonumber(y), z = tonumber(z), dir = tonumber(d), moving = tonumber(m) } or nil -- (moving: nav.settle)
end

function M.save(path, data)
  ensureDir(path)
  local tmp = path .. ".tmp"
  local ok, serialized = pcall(serialization.serialize, data)
  if not ok or not serialized then
    return false, "serialize failed"
  end
  local f, err = io.open(tmp, "w")
  if not f then
    return false, err
  end
  f:write("return " .. serialized)
  f:close()
  if filesystem.size(tmp) ~= #serialized + 7 then -- disk full: the old file is better than half a new one
    filesystem.remove(tmp)
    return false, "disk full"
  end
  if filesystem.exists(path) then
    filesystem.remove(path)
  end
  local renamed, rerr = filesystem.rename(tmp, path)
  if not renamed then
    return false, rerr
  end
  if data.pose then
    closeJournal() -- start a new, short journal
    M.logPose(path, data.pose.x, data.pose.y, data.pose.z, data.pose.dir, data.pose.moving)
  end
  return true
end

function M.load(path)
  local src = path
  if not filesystem.exists(src) then src = path .. ".tmp" end -- power cut between remove and rename: the new file is complete
  if not filesystem.exists(src) then
    return nil
  end
  local f = io.open(src, "r")
  if not f then
    return nil
  end
  local content = f:read("*a")
  f:close()
  if not content or #content == 0 then
    return nil
  end
  local chunk, err = load(content, "digger_state", "t", {})
  if not chunk then
    return nil, err
  end
  local ok, data = pcall(chunk)
  if not ok or type(data) ~= "table" then
    return nil, "invalid state table"
  end
  local pose = lastPose(path)
  if pose then
    data.pose = pose
    data.atHome = pose.x == 0 and pose.y == 0 and pose.z == 0
  end
  return data
end

function M.clear(path)
  closeJournal()
  for _, ext in ipairs({ ".tmp", "", ".pose" }) do -- the position goes last: a power cut in between must not bring back an old one
    if filesystem.exists(path .. ext) then filesystem.remove(path .. ext) end
  end
end

return M
