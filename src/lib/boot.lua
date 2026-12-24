-- MAXIM-ELECTRONICS // System Bootloader
-- Launched via /home/.shrc. Checks for media updates, waits 3s for shell interrupt, then boots DIGGER.

package.path = "/maxim/?.lua;" .. package.path

local computer = require("computer")
local component = require("component")
local filesystem = require("filesystem")
local ui = require("ui")
local sound = require("sound")
local updater = require("updater")

local TARGET_APP = "/maxim/digger.lua"
local TARGET_NAME = "DIGGER"
local STATE_PATH = "/maxim/digger_state.lua"
local BOOT_DELAY_SEC = 3

local function runBoot()
  if not ui.init() then
    dofile(TARGET_APP)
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
  local hasIC = component.isAvailable("inventory_controller")
  local hasGeo = component.isAvailable("geolyzer")
  local hasRobot = component.isAvailable("robot")
  local hasState = filesystem.exists(STATE_PATH)

  local deadline = computer.uptime() + BOOT_DELAY_SEC
  sound.bootPost()

  while true do
    local rem = math.max(0, math.ceil(deadline - computer.uptime()))
    ui.header("SYSTEM BOOT", string.format("BAT:%3d%%", bat))
    ui.box(1, 2, w, h - 3, "HARDWARE CHECK")

    ui.text(3, 4, string.format("RAM      : %d / %d KB FREE", freeMemKB, totalMemKB), false, w - 4)
    ui.text(3, 5, string.format("DISPLAY  : %dx%d", w, h), false, w - 4)
    ui.text(3, 6, "CHASSIS  : " .. (hasRobot and "ROBOT OK" or "NO ROBOT"), false, w - 4)
    ui.text(3, 7, "INV-CTRL : " .. (hasIC and "ONLINE" or "MISSING"), false, w - 4)
    ui.text(3, 8, "GEOLYZER : " .. (hasGeo and "ONLINE" or "NONE"), false, w - 4)
    ui.text(3, 9, "SESSION  : " .. (hasState and "RESUME PENDING" or "CLEAN"), false, w - 4)

    ui.footer(
      string.format("Loading %s in %ds...", TARGET_NAME, rem),
      "[DEL/ESC] Shell  [ENT] Boot"
    )

    if rem <= 0 then
      break
    end

    local k = ui.waitKey(0.2)
    if k == "delete" or k == "back" or k == "q" then
      sound.bootShell()
      ui.cleanup()
      print("MAXIM-ELECTRONICS: Shell mode. Run 'digger' to start.")
      return
    elseif k == "enter" or k == "space" then
      break
    end
  end

  if filesystem.exists(TARGET_APP) then
    -- Free bootloader-only modules before loading main app (critical on 512KB robots)
    package.loaded["updater"] = nil
    updater = nil
    computer.freeMemory()
    os.sleep(0)
    local chunk, err = loadfile(TARGET_APP)
    if chunk then
      return chunk()
    else
      ui.cleanup()
      io.stderr:write("BOOT ERROR: " .. tostring(err) .. "\n")
    end
  else
    ui.cleanup()
    io.stderr:write("BOOT ERROR: Missing " .. TARGET_APP .. "\n")
  end
end

local ok, err = xpcall(runBoot, debug.traceback)
if not ok then
  ui.cleanup()
  io.stderr:write("SYSTEM FAULT:\n" .. tostring(err) .. "\n")
end
