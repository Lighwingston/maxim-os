-- MAXIM-ELECTRONICS // BIOS POST Bootloader v1.0
-- Runs on OpenOS startup via /home/.shrc.
-- Shows hardware POST and waits briefly for DEL/ESC to drop to OpenOS shell;
-- otherwise boots the configured MAXIM-ELECTRONICS OS module automatically.

package.path = "/home/maxim/lib/?.lua;/home/maxim/digger/?.lua;" .. package.path

local computer = require("computer")
local component = require("component")
local filesystem = require("filesystem")
local ui = require("maxim_ui")
local sound = require("sound")

local TARGET_APP = "/home/maxim/digger/main.lua"
local TARGET_NAME = "DIGGER-OS v1.0"
local STATE_PATH = "/home/maxim/digger_state.lua"
local BOOT_DELAY_SEC = 3

local function runPost()
  if not ui.init() then
    -- Headless / no GPU fallback: boot directly
    dofile(TARGET_APP)
    return
  end

  local w, h = ui.size()
  local totalMemKB = math.floor((computer.totalMemory() or 0) / 1024)
  local freeMemKB = math.floor((computer.freeMemory() or 0) / 1024)
  local bat = ui.batteryPct()
  local hasIC = component.isAvailable("inventory_controller")
  local hasRobot = component.isAvailable("robot")
  local hasState = filesystem.exists(STATE_PATH)

  local deadline = computer.uptime() + BOOT_DELAY_SEC
  sound.bootPost()

  while true do
    local rem = math.max(0, math.ceil(deadline - computer.uptime()))
    ui.header("BIOS POST v1.0", string.format("BAT:%3d%%", bat))
    ui.box(1, 2, w, h - 3, "MAXIM-ELECTRONICS SYSTEM")

    ui.text(3, 3, "MAXIM-ELECTRONICS BIOS (C) 1994", false, w - 4)
    ui.dimText(3, 4, "Hardware Power-On Self-Test:", w - 4)

    ui.text(3, 6, string.format("  RAM    : %d KB Free / %d KB Total", freeMemKB, totalMemKB), false, w - 4)
    ui.text(3, 7, string.format("  SCREEN : %dx%d Terminal", w, h), false, w - 4)
    ui.text(3, 8, "  ROBOT  : " .. (hasRobot and "DETECTED" or "NOT FOUND"), false, w - 4)
    ui.text(3, 9, "  INV-CTL: " .. (hasIC and "ONLINE" or "MISSING"), false, w - 4)
    ui.text(3, 10, "  JOB    : " .. (hasState and "PENDING AUTO-RESUME" or "NONE"), false, w - 4)

    ui.footer(
      string.format("Booting %s in %ds...", TARGET_NAME, rem),
      "[DEL/ESC] OpenOS Shell   [ENTER] Boot Now"
    )

    if rem <= 0 then
      break
    end

    local k = ui.waitKey(0.2)
    if k == "delete" or k == "back" or k == "q" then
      sound.bootShell()
      ui.cleanup()
      print("MAXIM-ELECTRONICS BIOS: Dropped to OpenOS shell.")
      print("Run 'digger' anytime to launch " .. TARGET_NAME .. ".")
      return
    elseif k == "enter" or k == "space" then
      break
    end
  end

  if filesystem.exists(TARGET_APP) then
    -- Free bootloader memory before handing off (OpenComputers triggers GC via freeMemory)
    computer.freeMemory()
    local chunk, err = loadfile(TARGET_APP)
    if chunk then
      return chunk()
    else
      ui.cleanup()
      io.stderr:write("BOOT LOAD ERROR: " .. tostring(err) .. "\n")
    end
  else
    ui.cleanup()
    io.stderr:write("BOOT ERROR: Missing " .. TARGET_APP .. "\n")
  end
end

local ok, err = xpcall(runPost, debug.traceback)
if not ok then
  ui.cleanup()
  io.stderr:write("MAXIM BIOS PANIC:\n" .. tostring(err) .. "\n")
end
