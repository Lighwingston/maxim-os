-- MAXIM-ELECTRONICS // Media & Network Auto-Updater
-- Detects newer builds on inserted floppies (/mnt/*) and applies updates via BIOS UI.

local filesystem = require("filesystem")
local computer = require("computer")

local M = {}

local UPDATE_FILES = {
  "/maxim/version.lua",
  "/maxim/ui.lua",
  "/maxim/sound.lua",
  "/maxim/updater.lua",
  "/maxim/boot.lua",
  "/maxim/config.lua",
  "/maxim/state.lua",
  "/maxim/tools.lua",
  "/maxim/radar.lua",
  "/maxim/nav.lua",
  "/maxim/tasks.lua",
  "/maxim/digger.lua",
}

local function loadVersionFile(path)
  if not filesystem.exists(path) then return nil end
  local f = io.open(path, "r")
  if not f then return nil end
  local src = f:read("*a")
  f:close()
  if not src then return nil end
  local chunk = load(src, "version", "t", {})
  if not chunk then return nil end
  local ok, data = pcall(chunk)
  if ok and type(data) == "table" and type(data.build) == "number" then
    return data
  end
  return nil
end

function M.localVersion()
  return loadVersionFile("/maxim/version.lua") or {
    version = "0.0.0",
    build = 0,
    label = "BUILD 0.0.0",
  }
end

-- Scan mounted removable media (/mnt/*) for a newer MAXIM-ELECTRONICS build
function M.checkMedia()
  local cur = M.localVersion()
  local rootFs = filesystem.get("/")
  local rootAddr = rootFs and rootFs.address or nil
  for proxy, path in filesystem.mounts() do
    if path and path:sub(1, 5) == "/mnt/" and (not rootAddr or proxy.address ~= rootAddr) then
      local ver = loadVersionFile(path .. "/maxim/version.lua")
      if ver and ver.build > cur.build then
        return {
          mount = path,
          remote = ver,
          current = cur,
        }
      end
    end
  end
  return nil
end

local function copyFile(src, dst)
  local dir = filesystem.path(dst)
  if dir and not filesystem.exists(dir) then
    filesystem.makeDirectory(dir)
  end
  local fin = io.open(src, "rb")
  if not fin then return false, "missing " .. src end
  local fout = io.open(dst, "wb")
  if not fout then
    fin:close()
    return false, "write error " .. dst
  end
  while true do
    local buf = fin:read(4096)
    if not buf then break end
    fout:write(buf)
  end
  fin:close()
  fout:close()
  return true
end

-- Remove temporary/obsolete files on robot drive to save disk space
function M.cleanupDrive()
  local junk = {
    "/home/maxim",
    "/maxim/digger_state.lua.tmp",
    "/tmp",
  }
  for i = 1, #junk do
    local p = junk[i]
    if p ~= "/tmp" and filesystem.exists(p) then
      pcall(filesystem.remove, p)
    end
  end
  -- Clean any leftover *.tmp files inside /maxim/
  if filesystem.exists("/maxim") then
    for name in filesystem.list("/maxim") do
      if name and name:sub(-4) == ".tmp" then
        pcall(filesystem.remove, "/maxim/" .. name)
      end
    end
  end
end

-- Apply update from media with live BIOS UI progress bar; preserves /maxim/config.lua
function M.applyFromMedia(ui, sound, info, forceConfig)
  local w, h = ui.size()
  local mount = info.mount
  local total = #UPDATE_FILES
  local failed = 0

  for i = 1, total do
    local rel = UPDATE_FILES[i]
    local src = mount .. rel
    local skip = (rel == "/maxim/config.lua" and filesystem.exists(rel) and not forceConfig)

    ui.header("SYSTEM UPDATE", info.remote.label)
    ui.box(1, 2, w, h - 3, "INSTALLING UPDATE")
    ui.text(3, 4, "From : " .. info.current.label, false, w - 4)
    ui.text(3, 5, "To   : " .. info.remote.label, false, w - 4)
    ui.text(3, 7, (skip and "Keep : " or "Copy : ") .. rel, false, w - 4)
    ui.progressBar(3, 9, math.max(10, w - 12), i / total)
    ui.footer("Do not remove media during update", "UPDATING...")

    if not skip then
      if filesystem.exists(src) then
        local ok = copyFile(src, rel)
        if not ok then failed = failed + 1 end
      else
        failed = failed + 1
      end
    end
    os.sleep(0)
  end

  -- Refresh launcher and auto-boot entry, then clean obsolete/temp files
  local fl = io.open("/home/digger.lua", "wb")
  if fl then fl:write('dofile("/maxim/digger.lua")\n'); fl:close() end
  local fs_sh = io.open("/home/.shrc", "wb")
  if fs_sh then fs_sh:write("/maxim/boot.lua && /maxim/digger.lua\n"); fs_sh:close() end
  M.cleanupDrive()

  if failed == 0 then
    if sound then sound.complete() end
    ui.modal("UPDATE COMPLETE", {
      "Updated to " .. info.remote.label,
      "Config preserved. Drive cleaned.",
      "System will reboot now.",
    }, { "REBOOT" }, 3)
    computer.shutdown(true)
    return true
  else
    if sound then sound.alert() end
    ui.modal("UPDATE FAILED", {
      "Errors encountered: " .. failed,
      "Check media and retry.",
    }, { "OK" })
    return false
  end
end

-- Check for update and prompt user with BIOS dialog window if found
function M.promptIfAvailable(ui, sound)
  local info = M.checkMedia()
  if not info then return false end

  if sound then sound.homeTrip() end
  local choice = ui.modal("UPDATE DETECTED", {
    "Installed : " .. info.current.label,
    "Available : " .. info.remote.label,
    "Install update from media?",
  }, { "UPDATE", "LATER" })

  if choice == 1 then
    return M.applyFromMedia(ui, sound, info, false)
  end
  return false
end

return M
