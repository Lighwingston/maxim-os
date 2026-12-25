-- MAXIM-ELECTRONICS // Universal Deployment Installer v3.0 (DIGGER + COMPLEX)
-- Run on a Base PC with Internet Card to:
--   1) Write universal MAXIM-OS media onto a Floppy Disk (installs DIGGER on robots, COMPLEX on PCs!):
--        install.lua
--   2) Install COMPLEX Base Control System directly onto this Base PC's HDD:
--        install.lua --local --complex
--   3) Install DIGGER directly onto local HDD:
--        install.lua --local --digger

local component = require("component")
local filesystem = require("filesystem")
local internet = require("internet")
local shell = require("shell")

local DEFAULT_URL = "https://raw.githubusercontent.com/Lighwingston/maxim-os/main/src"

local args, opts = shell.parse(...)
local baseUrl = DEFAULT_URL
local targetRoot = ""

if args[1] and args[1]:sub(1, 4) == "http" then
  baseUrl = args[1]
  targetRoot = args[2] or ""
elseif args[1] then
  targetRoot = args[1]
end

if not component.isAvailable("internet") then
  io.stderr:write("ERROR: Internet Card required.\n")
  return
end

local function findFloppyMount()
  local rootFs = filesystem.get("/")
  local tmpFs = filesystem.get("/tmp")
  local rootAddr = rootFs and rootFs.address or nil
  local tmpAddr = tmpFs and tmpFs.address or nil
  for proxy, path in filesystem.mounts() do
    if path and path:sub(1, 5) == "/mnt/" then
      local addr = proxy.address
      if addr ~= rootAddr and addr ~= tmpAddr then
        local okRo, ro = pcall(function() return proxy.isReadOnly() end)
        local okTot, tot = pcall(function() return proxy.spaceTotal() end)
        if okRo and not ro and okTot and tot and tot > 0 and tot <= 600000 then
          return path
        end
      end
    end
  end
  return nil
end

if targetRoot == "" and not opts["local"] then
  local detected = findFloppyMount()
  if detected then
    targetRoot = detected
  else
    io.stderr:write("ERROR: No writable floppy detected.\n")
    io.stderr:write("  - To create a universal Robot/PC Floppy: insert floppy and run: install.lua\n")
    io.stderr:write("  - To install COMPLEX Base OS on this PC: run: install.lua --local --complex\n")
    return
  end
end

if not opts["local"] and targetRoot ~= "" then
  local rootFs = filesystem.get("/")
  local tgtFs = filesystem.get(targetRoot)
  if rootFs and tgtFs and rootFs.address == tgtFs.address then
    io.stderr:write("ERROR: Target '" .. targetRoot .. "' is this PC's root drive! Pass --local --complex (or --digger) to install locally.\n")
    return
  end
end

if baseUrl:sub(-1) == "/" then baseUrl = baseUrl:sub(1, -2) end
if targetRoot ~= "" and targetRoot:sub(-1) == "/" then targetRoot = targetRoot:sub(1, -2) end

local localRole = nil
if opts["local"] then
  if opts["complex"] then
    localRole = "complex"
  elseif opts["digger"] then
    localRole = "digger"
  else
    localRole = component.isAvailable("robot") and "digger" or "complex"
  end
end

print("MAXIM-ELECTRONICS // INSTALLER v3.0")
print("TARGET: " .. (localRole and "/maxim on this drive, role " .. localRole:upper() or targetRoot .. " (floppy for DIGGER and COMPLEX)"))

-- The updater knows the list of files and how to write them safely
local chunks = {}
local ok, err = pcall(function()
  for chunk in internet.request(baseUrl .. "/lib/updater.lua?cb=" .. os.time()) do chunks[#chunks + 1] = chunk end
end)
local updater = ok and load(table.concat(chunks), "=updater", "t", _ENV)
if not updater then
  io.stderr:write("[FAIL] Download of the updater: " .. tostring(err or "incomplete, try again") .. "\n")
  return
end

ok, err = updater().download(baseUrl, localRole, targetRoot, opts["force-config"], function(i, total, file)
  print(string.format("[%2d/%d] %s", i, total, file))
end)
if not ok then
  io.stderr:write("[FAIL] " .. tostring(err) .. "\n")
elseif localRole then
  print("[DONE] " .. localRole:upper() .. " installed. Now run: reboot")
else
  print("[DONE] Floppy ready. Robot: insert it and reboot, or run its deploy.lua")
end
