-- MAXIM-ELECTRONICS // 90s PC-Speaker Sound Effects Library
-- Uses OpenComputers built-in computer.beep(frequency, duration) (20-2000 Hz).

local computer = require("computer")

local M = {}

M.enabled = true

local function tone(freq, dur)
  if not M.enabled then return end
  pcall(computer.beep, freq, dur)
end

local function playSeq(notes)
  if not M.enabled then return end
  for i = 1, #notes do
    local n = notes[i]
    if n[1] and n[1] > 0 then
      tone(n[1], n[2] or 0.08)
    else
      os.sleep(n[2] or 0.05)
    end
  end
end

-- Classic 90s BIOS POST OK beep
function M.bootPost()
  playSeq({
    { 1000, 0.10 },
    { 0, 0.04 },
    { 1400, 0.06 },
  })
end

-- Dropped to OpenOS shell during POST
function M.bootShell()
  playSeq({
    { 880, 0.07 },
    { 520, 0.10 },
  })
end

-- Short confirmation chirp
function M.confirm()
  tone(1500, 0.05)
end

-- Excavation / task started
function M.taskStart()
  playSeq({
    { 600, 0.07 },
    { 900, 0.07 },
    { 1200, 0.10 },
  })
end

-- Returning to Home dock (inventory full / dump)
function M.homeTrip()
  playSeq({
    { 750, 0.08 },
    { 1050, 0.08 },
  })
end

-- Low battery warning
function M.lowBattery()
  playSeq({
    { 440, 0.12 },
    { 0, 0.06 },
    { 440, 0.12 },
    { 0, 0.06 },
    { 360, 0.18 },
  })
end

-- Critical alert (Tool missing/broken, Chest full, Abort)
function M.alert()
  playSeq({
    { 1100, 0.10 },
    { 550, 0.10 },
    { 1100, 0.12 },
  })
end

-- All tasks finished
function M.complete()
  playSeq({
    { 800, 0.08 },
    { 1000, 0.08 },
    { 1200, 0.08 },
    { 1600, 0.16 },
  })
end

return M
