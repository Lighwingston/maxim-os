-- MAXIM-ELECTRONICS // Deployment Installer
-- Run on your Tier 3 PC (with Internet Card) to install/update onto the Robot's HDD
-- mounted in a Disk Drive (e.g. /mnt/abc) or directly onto /home.
--
-- Usage:
--   install.lua <raw_base_url> [target_root] [--force-config]
-- Example:
--   install.lua https://raw.githubusercontent.com/<user>/<repo>/main/src /mnt/3a1

local component = require("component")
local filesystem = require("filesystem")
local internet = require("internet")
local shell = require("shell")

local args, opts = shell.parse(...)
local baseUrl = args[1]
local targetRoot = args[2] or ""

if not baseUrl then
  print("MAXIM-ELECTRONICS // DIGGER-OS INSTALLER")
  print("Usage: install.lua <raw_base_url> [target_mount] [--force-config]")
  print("Example:")
  print("  install.lua https://raw.githubusercontent.com/you/repo/main/src /mnt/abc")
  return
end

if not component.isAvailable("internet") then
  io.stderr:write("Error: Internet Card required on this PC.\n")
  return
end

-- Normalize slashes
if baseUrl:sub(-1) == "/" then
  baseUrl = baseUrl:sub(1, -2)
end
if targetRoot ~= "" and targetRoot:sub(-1) == "/" then
  targetRoot = targetRoot:sub(1, -2)
end

local FILES = {
  { src = "lib/maxim_ui.lua",  dst = "/home/maxim/lib/maxim_ui.lua" },
  { src = "lib/sound.lua",     dst = "/home/maxim/lib/sound.lua" },
  { src = "lib/boot.lua",      dst = "/home/maxim/boot.lua" },
  { src = "digger/config.lua", dst = "/home/maxim/digger/config.lua", keepExisting = true },
  { src = "digger/state.lua",  dst = "/home/maxim/digger/state.lua" },
  { src = "digger/tools.lua",  dst = "/home/maxim/digger/tools.lua" },
  { src = "digger/nav.lua",    dst = "/home/maxim/digger/nav.lua" },
  { src = "digger/tasks.lua",  dst = "/home/maxim/digger/tasks.lua" },
  { src = "digger/main.lua",   dst = "/home/maxim/digger/main.lua" },
}

local function download(url)
  -- Cache-buster query param so GitHub CDN never serves stale raw files
  local sep = url:find("?", 1, true) and "&" or "?"
  local fullUrl = url .. sep .. "cb=" .. tostring(os.time())
  local handle = internet.request(fullUrl)
  local chunks = {}
  for chunk in handle do
    table.insert(chunks, chunk)
  end
  return table.concat(chunks)
end

local function writeFile(fullPath, content)
  local dir = filesystem.path(fullPath)
  if dir and not filesystem.exists(dir) then
    filesystem.makeDirectory(dir)
  end
  local f, err = io.open(fullPath, "w")
  if not f then return false, err end
  f:write(content)
  f:close()
  return true
end

print("== MAXIM-ELECTRONICS INSTALLER ==")
print("Target: " .. (targetRoot == "" and "/" or targetRoot))

for i = 1, #FILES do
  local item = FILES[i]
  local fullDst = targetRoot .. item.dst
  if item.keepExisting and filesystem.exists(fullDst) and not opts["force-config"] then
    print("[SKIP] " .. item.dst .. " (keeping existing config)")
  else
    local url = baseUrl .. "/" .. item.src
    io.write("[GET ] " .. item.src .. " ... ")
    local ok, body = pcall(download, url)
    if not ok or not body or #body == 0 then
      print("FAILED!")
      io.stderr:write("  URL: " .. url .. "\n")
      return
    end
    local wok, werr = writeFile(fullDst, body)
    if not wok then
      print("WRITE ERR: " .. tostring(werr))
      return
    end
    print("OK (" .. #body .. " B)")
  end
end

-- Create top-level launcher: /home/digger.lua
local launcherPath = targetRoot .. "/home/digger.lua"
writeFile(launcherPath, 'dofile("/home/maxim/digger/main.lua")\n')
print("[OK  ] Created launcher: /home/digger.lua")

-- Auto-boot MAXIM-ELECTRONICS BIOS POST on robot startup (/home/.shrc)
local shrcPath = targetRoot .. "/home/.shrc"
writeFile(shrcPath, "/home/maxim/boot.lua\n")
print("[OK  ] Configured auto-boot: /home/.shrc")

-- If installing onto a floppy/external mount, create a 1-command robot deploy script
if targetRoot ~= "" then
  local deployScript = table.concat({
    '-- MAXIM-ELECTRONICS // Floppy-to-Robot Installer',
    'local shell = require("shell")',
    'local fs = require("filesystem")',
    'local srcRoot = fs.path(debug.getinfo(1, "S").source:sub(2))',
    'if srcRoot:sub(-1) == "/" then srcRoot = srcRoot:sub(1, -2) end',
    'print("Installing MAXIM-ELECTRONICS from " .. srcRoot .. " -> /home ...")',
    'shell.execute("cp -r " .. srcRoot .. "/home/* /home/")',
    'local f = io.open("/home/.shrc", "w")',
    'if f then f:write("/home/maxim/boot.lua\\n"); f:close() end',
    'print("Done! Remove floppy and run: reboot")',
  }, "\n") .. "\n"
  writeFile(targetRoot .. "/deploy.lua", deployScript)
  print("[OK  ] Created 1-step robot installer: " .. targetRoot .. "/deploy.lua")
end

print("")
print("Installation complete!")
if targetRoot ~= "" then
  print("Put this floppy in the Robot and run:  /mnt/<id>/deploy.lua")
else
  print("Reboot to enter MAXIM-ELECTRONICS BIOS automatically.")
end
