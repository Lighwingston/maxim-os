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
  if filesystem.exists(path) then
    filesystem.remove(path)
  end
  local renamed, rerr = filesystem.rename(tmp, path)
  if not renamed then
    return false, rerr
  end
  return true
end

function M.load(path)
  if not filesystem.exists(path) then
    return nil
  end
  local f = io.open(path, "r")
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
  return data
end

function M.clear(path)
  if filesystem.exists(path) then
    filesystem.remove(path)
  end
end

return M
