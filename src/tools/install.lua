-- MAXIM-ELECTRONICS // Deployment Installer v1.1
-- Run on your Tier 3 PC (with Internet Card) to install/update onto a Floppy Disk.
--
-- Usage:
--   /tmp/install.lua                  (auto-detects floppy & uses default GitHub repo)
--   /tmp/install.lua <target_mount>   (e.g. /tmp/install.lua /mnt/bae)
--   /tmp/install.lua <url> <mount> [--force-config]

local component = require("component")
local filesystem = require("filesystem")
local internet = require("internet")
local shell = require("shell")

local DEFAULT_BASE_URL = "https://raw.githubusercontent.com/Lighwingston/maxim-os/main/src"

local args, opts = shell.parse(...)
local baseUrl = DEFAULT_BASE_URL
local targetRoot = ""

if args[1] and args[1]:sub(1, 4) == "http" then
  baseUrl = args[1]
  targetRoot = args[2] or ""
elseif args[1] then
  targetRoot = args[1]
end

if not component.isAvailable("internet") then
  io.stderr:write("Error: Internet Card required on this PC.\n")
  return
end

-- Auto-detect writable floppy disk (~512 KB) in /mnt/ when targetRoot is omitted
local function findFloppyMount()
  for proxy, path in filesystem.mounts() do
    if path and path:sub(1, 5) == "/mnt/" then
      local okRo, ro = pcall(function() return proxy.isReadOnly() end)
      local okTot, tot = pcall(function() return proxy.spaceTotal() end)
      if okRo and not ro and okTot and tot and tot > 0 and tot <= 600000 then
        return path
      end
    end
  end
  return nil
end

if targetRoot == "" and not opts["local"] then
  local detected = findFloppyMount()
  if detected then
    targetRoot = detected
    print("[AUTO] Detected floppy at " .. targetRoot)
  else
    io.stderr:write("Error: No writable floppy found in /mnt/!\n")
    io.stderr:write("Insert a blank floppy, or pass --local to install on this PC.\n")
    return
  end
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

print("== MAXIM-ELECTRONICS INSTALLER v1.1 ==")
print("Target: " .. (targetRoot == "" and "/ (local)" or targetRoot))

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
writeFile(targetRoot .. "/home/digger.lua", 'dofile("/home/maxim/digger/main.lua")\n')
print("[OK  ] Created launcher: /home/digger.lua")

-- Auto-boot MAXIM-ELECTRONICS BIOS POST on robot startup (/home/.shrc)
writeFile(targetRoot .. "/home/.shrc", "/home/maxim/boot.lua\n")
print("[OK  ] Configured auto-boot: /home/.shrc")

-- Create ultra-low-RAM 1-step robot deploy script on floppy
if targetRoot ~= "" then
  local deployScript = table.concat({
    '-- MAXIM-ELECTRONICS // Low-RAM Floppy-to-Robot Installer',
    'local fs = require("filesystem")',
    'local srcRoot = fs.path(debug.getinfo(1, "S").source:sub(2))',
    'if srcRoot:sub(-1) == "/" then srcRoot = srcRoot:sub(1, -2) end',
    'local list = {',
    '  "/home/maxim/lib/maxim_ui.lua",',
    '  "/home/maxim/lib/sound.lua",',
    '  "/home/maxim/boot.lua",',
    '  "/home/maxim/digger/config.lua",',
    '  "/home/maxim/digger/state.lua",',
    '  "/home/maxim/digger/tools.lua",',
    '  "/home/maxim/digger/nav.lua",',
    '  "/home/maxim/digger/tasks.lua",',
    '  "/home/maxim/digger/main.lua",',
    '  "/home/digger.lua",',
    '}',
    'print("Installing MAXIM-ELECTRONICS -> /home ...")',
    'for i = 1, #list do',
    '  local dst = list[i]',
    '  local src = srcRoot .. dst',
    '  local dir = fs.path(dst)',
    '  if dir and not fs.exists(dir) then fs.makeDirectory(dir) end',
    '  local fin = io.open(src, "rb")',
    '  if fin then',
    '    local fout = io.open(dst, "wb")',
    '    while true do',
    '      local buf = fin:read(4096)',
    '      if not buf then break end',
    '      fout:write(buf)',
    '    end',
    '    fin:close(); fout:close()',
    '    print("[OK] " .. dst)',
    '  else',
    '    print("[MISS] " .. src)',
    '  end',
    '  collectgarbage("collect")',
    'end',
    'local f = io.open("/home/.shrc", "w")',
    'if f then f:write("/home/maxim/boot.lua\\n"); f:close() end',
    'print("[OK] /home/.shrc")',
    'print("Done! Remove floppy and run: reboot")',
  }, "\n") .. "\n"
  writeFile(targetRoot .. "/deploy.lua", deployScript)
  print("[OK  ] Created 1-step robot installer: " .. targetRoot .. "/deploy.lua")
end

print("")
print("Installation complete!")
if targetRoot ~= "" then
  print("Put this floppy in the Robot and run:  " .. targetRoot .. "/deploy.lua")
else
  print("Reboot to enter MAXIM-ELECTRONICS BIOS automatically.")
end
