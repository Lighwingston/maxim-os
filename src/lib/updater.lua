-- MAXIM-ELECTRONICS // Universal Media & Network Auto-Updater (DIGGER & COMPLEX)
-- Detects machine role (`digger` vs `complex`), checks mounted floppies (/mnt/*)
-- for newer builds, and updates only the files needed for that unit (keeps robot disk tiny!).

local filesystem = require("filesystem")
local component = require("component")
local computer = require("computer")

local M = {}

local FILES_COMMON = {
  { dst = "/maxim/version.lua" },
  { dst = "/maxim/ui.lua" },
  { dst = "/maxim/sound.lua" },
  { dst = "/maxim/net.lua" },
  { dst = "/maxim/updater.lua" },
  { dst = "/maxim/boot.lua" },
  { dst = "/maxim/tasks.lua" },
}

local FILES_DIGGER = {
  { dst = "/maxim/config.lua", keep = true },
  { dst = "/maxim/state.lua" },
  { dst = "/maxim/tools.lua" },
  { dst = "/maxim/radar.lua" },
  { dst = "/maxim/nav.lua" },
  { dst = "/maxim/remote.lua" },
  { dst = "/maxim/digger.lua" },
}

local FILES_COMPLEX = {
  { dst = "/maxim/complex_config.lua", keep = true },
  { dst = "/maxim/complex_robots.lua" },
  { dst = "/maxim/complex.lua" },
}

function M.detectRole()
  if filesystem.exists("/maxim/role.lua") then
    local ok, r = pcall(dofile, "/maxim/role.lua")
    if ok and type(r) == "string" then return r end
  end
  if component.isAvailable("robot") then return "digger" end
  if filesystem.exists("/maxim/complex.lua") then return "complex" end
  return "digger"
end

local function getRoleFiles(role)
  local out = {}
  for i = 1, #FILES_COMMON do table.insert(out, FILES_COMMON[i]) end
  local extra = (role == "complex") and FILES_COMPLEX or FILES_DIGGER
  for i = 1, #extra do table.insert(out, extra[i]) end
  return out
end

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

function M.checkMedia()
  local cur = M.localVersion()
  local role = M.detectRole()
  local reqFile = (role == "complex") and "/maxim/complex.lua" or "/maxim/digger.lua"
  local rootFs = filesystem.get("/")
  local rootAddr = rootFs and rootFs.address or nil
  for proxy, path in filesystem.mounts() do
    if path and path:sub(1, 5) == "/mnt/" and (not rootAddr or proxy.address ~= rootAddr) then
      local ver = loadVersionFile(path .. "/maxim/version.lua")
      if ver and ver.build > cur.build and filesystem.exists(path .. reqFile) then
        return {
          mount = path,
          remote = ver,
          current = cur,
          role = role,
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

function M.cleanupDrive()
  local junk = {
    "/home/maxim",
    "/maxim/digger_state.lua.tmp",
    "/maxim/paired.lua.tmp",
  }
  for i = 1, #junk do
    local p = junk[i]
    if filesystem.exists(p) then
      pcall(filesystem.remove, p)
    end
  end
  if filesystem.exists("/maxim") then
    for name in filesystem.list("/maxim") do
      if name and name:sub(-4) == ".tmp" then
        pcall(filesystem.remove, "/maxim/" .. name)
      end
    end
  end
end

function M.applyFromMedia(ui, sound, info, forceConfig)
  local w, h = ui.size()
  local mount = info.mount
  local role = info.role or M.detectRole()
  local files = getRoleFiles(role)
  local total = #files
  local failed = 0

  for i = 1, total do
    local item = files[i]
    local rel = item.dst
    local src = mount .. rel
    local skip = (item.keep and filesystem.exists(rel) and not forceConfig)

    ui.header("SYSTEM UPDATE", info.remote.label)
    ui.box(1, 2, w, h - 3, "INSTALLING UPDATE (" .. string.upper(role) .. ")")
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

  local fr = io.open("/maxim/role.lua", "wb")
  if fr then fr:write(string.format('return "%s"\n', role)); fr:close() end

  if role == "complex" then
    local fl = io.open("/home/complex.lua", "wb")
    if fl then fl:write('dofile("/maxim/complex.lua")\n'); fl:close() end
    local fs_sh = io.open("/home/.shrc", "wb")
    if fs_sh then fs_sh:write("/maxim/boot.lua\n/maxim/complex.lua\n"); fs_sh:close() end
  else
    local fl = io.open("/home/digger.lua", "wb")
    if fl then fl:write('dofile("/maxim/digger.lua")\n'); fl:close() end
    local fs_sh = io.open("/home/.shrc", "wb")
    if fs_sh then fs_sh:write("/maxim/boot.lua\n/maxim/digger.lua\n"); fs_sh:close() end
  end
  M.cleanupDrive()

  if failed == 0 then
    if sound then sound.complete() end
    ui.modal("UPDATE COMPLETE", {
      "Updated to " .. info.remote.label,
      "Config & pairing preserved.",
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

function M.promptIfAvailable(ui, sound)
  local info = M.checkMedia()
  if not info then return false end

  if sound then sound.homeTrip() end
  local choice = ui.modal("UPDATE DETECTED", {
    "Unit Role : " .. string.upper(info.role),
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
