-- MAXIM-ELECTRONICS // Wrist-Watch Sound Library v2.0
-- Everything is made of the same tiny 1/20 s blip near the top of the speaker's range, like a digital watch; events
-- differ by rhythm. computer.beep() has no volume: how loud it is depends on `beepVolume` in each player's client config.
-- One beep call takes ~2 ticks (blip + gap by itself), so no sleeps are needed that would swallow key presses.

local computer = require("computer")

local M = {}

M.enabled = true

local HIGH, MID = 1976, 1760 -- Hz (2000 is the limit)

local function blips(n, freq)
  if not M.enabled then return end
  for _ = 1, n do pcall(computer.beep, freq or HIGH, 0.05) end
end

local function rest(sec) if M.enabled then os.sleep(sec) end end

-- Buttons and menus
function M.key() blips(1, MID) end
function M.confirm() blips(1) end

-- Small events while working
function M.note() blips(1) end                    -- new layer, unknown item
function M.learned() blips(1, MID); blips(1) end  -- other tool found for a block
function M.homeTrip() blips(2) end                -- on the way to the dock
function M.back() blips(1, MID); blips(1) end     -- back to work

-- Start, end, power
function M.bootPost() blips(2) end
function M.bootShell() blips(1, MID) end
function M.taskStart() blips(2, MID); blips(1) end
function M.arrived() blips(2) end
function M.charged() blips(2); rest(0.15); blips(2) end
function M.complete() for i = 1, 3 do blips(2); if i < 3 then rest(0.2) end end end

-- Low charge: one round of an alarm clock (pi-pi-pi-pi); the caller repeats it every few seconds
function M.lowBattery() blips(4) end
-- Error: three pairs
function M.alert() for i = 1, 3 do blips(2); if i < 3 then rest(0.1) end end end

return M
