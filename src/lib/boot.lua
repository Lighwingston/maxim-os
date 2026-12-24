-- MAXIM-ELECTRONICS // Universal System Bootloader (Robot & Base PC)
-- Launched via /home/.shrc. Checks for media updates, shows hardware POST,
-- waits 3s for [DEL/ESC/Q] OpenOS shell escape, then boots DIGGER (robot) or COMPLEX (PC)!

package.path = "/maxim/?.lua;" .. package.path

local computer = require("computer")
local component = require("component")
local filesystem = require("filesystem")
local ui = require("ui")
local sound = require("sound")
local updater = require("updater")

local BOOT_DELAY_SEC = 3

local function detectRole()
  if filesystem.exists("/maxim/role.lua") then
    local ok, r = pcall(dofile, "/maxim/role.lua")
    if ok and type(r) == "string" then return r end
  end
  if component.isAvailable("robot") then
    return "digger"
  end
  if filesystem.exists("/maxim/complex.lua") then
    return "complex"
  end
  return "digger"
end

local function runBoot()
  local role = detectRole()
  local isComplex = (role == "complex")
  local targetApp = isComplex and "/maxim/complex.lua" or "/maxim/digger.lua"
  local targetName = isComplex and "COMPLEX" or "DIGGER"
  local cmdHint = isComplex and "complex" or "digger"

  if not ui.init() then
    dofile(targetApp)
    return
  end

  local ver = updater.localVersion()
  ui.setBuildLabel(ver.label)

  -- Prompt immediately if a newer update floppy is inserted at boot
  updater.promptIfAvailable(ui, sound)

  local w, h = ui.size()
  local totalMemKB = math.floor((computer.totalMemory() or 0) / 1024)
  local freeMemKB = math.floor((computer.freeMemory() or 0) / 1024)
  local bat = ui.batteryPct()
  local hasModem = component.isAvailable("modem")
  local hasTunnel = component.isAvailable("tunnel")
  local radioStr = (hasModem and hasTunnel and "MODEM + LINKED")
    or (hasTunnel and "LINKED TUNNEL")
    or (hasModem and "WIRELESS MODEM")
    or "NONE"

  local hasRobot = component.isAvailable("robot")
  local hasIC = component.isAvailable("inventory_controller")
  local hasGeo = component.isAvailable("geolyzer")
  local hasData = component.isAvailable("data")
  local hasState = filesystem.exists("/maxim/digger_state.lua")
  local hasPaired = filesystem.exists("/maxim/paired.lua")

  local deadline = computer.uptime() + BOOT_DELAY_SEC
  sound.bootPost()

  while true do
    local rem = math.max(0, math.ceil(deadline - computer.uptime()))
    ui.header("SYSTEM BOOT // " .. targetName, string.format("PWR:%3d%%", bat))
    ui.box(1, 2, w, h - 3, "HARDWARE POST")

    ui.text(3, 4, string.format("RAM      : %d / %d KB FREE", freeMemKB, totalMemKB), false, w - 4)
    ui.text(3, 5, string.format("DISPLAY  : %dx%d (%s)", w, h, ui.isColor() and "COLOR" or "MONO"), false, w - 4)
    ui.text(3, 6, "RADIO    : " .. radioStr, false, w - 4)

    if isComplex then
      ui.text(3, 7, "ROLE     : BASE CONTROL STATION", false, w - 4)
      ui.text(3, 8, "SECURITY : " .. (hasData and "DATA CARD SHA-256" or "BIT32 KEYED MAC"), false, w - 4)
      ui.text(3, 9, "FLEET DB : " .. (hasPaired and "LOADED (/maxim/paired.lua)" or "EMPTY"), false, w - 4)
    else
      ui.text(3, 7, "CHASSIS  : " .. (hasRobot and "ROBOT OK" or "NO ROBOT") .. " | INV:" .. (hasIC and "OK" or "NO"), false, w - 4)
      ui.text(3, 8, "GEOLYZER : " .. (hasGeo and "ONLINE (3D+CORNERS)" or "NONE"), false, w - 4)
      ui.text(3, 9, "SESSION  : " .. (hasState and "RESUME PENDING" or "CLEAN"), false, w - 4)
    end

    ui.footer(
      string.format("Loading %s in %ds...", targetName, rem),
      "[DEL/ESC] OpenOS Shell  [ENT] Boot"
    )

    if rem <= 0 then
      break
    end

    local k = ui.waitKey(0.2)
    if k == "delete" or k == "back" or k == "q" then
      sound.bootShell()
      ui.cleanup()
      local f = io.open("/tmp/.maxim_shell", "w")
      if f then f:write("1"); f:close() end
      print(string.format("MAXIM-ELECTRONICS: OpenOS shell mode. Run '%s' to start.", cmdHint))
      return
    elseif k == "enter" or k == "space" then
      break
    end
  end

  if filesystem.exists("/tmp/.maxim_shell") then
    filesystem.remove("/tmp/.maxim_shell")
  end
  ui.cleanup()
  print("MAXIM-ELECTRONICS: Loading " .. targetName .. "...")
  package.loaded["updater"] = nil
  updater = nil
  computer.freeMemory()
end

local ok, err = xpcall(runBoot, debug.traceback)
if not ok then
  ui.cleanup()
  io.stderr:write("SYSTEM FAULT:\n" .. tostring(err) .. "\n")
end
