-- MAXIM-ELECTRONICS // Remote Charger v1.1
-- One saved charger place. On low battery the digger goes home, dumps, flies to the charger with
-- the shared autopilot (never breaks a block), charges, and flies back. The energy for that trip is always kept in reserve.

local computer = require("computer")
local os = require("os")
local autopilot = require("autopilot")

local M = {}

local PLACE = "charger"
local DIR_NAMES = { [0] = "E", [1] = "S", [2] = "W", [3] = "N" }
local DIR_OF = { E = 0, S = 1, W = 2, N = 3 }

local cfg, ui, sound, nav, hooks = nil, nil, nil, nil, nil

-- hooks: log(msg), draw(state), save(), popCmd() -> remote command or nil, avoid(x, z) -> true over the pit, guard() = switch
-- the robot off before the battery is empty
function M.init(config, uiMod, soundMod, navMod, hookTable)
  cfg, ui, sound, nav, hooks = config, uiMod, soundMod, navMod, hookTable
end

function M.place() return autopilot.place(PLACE) end

-- Coordinates of the charger { x, y, z } in the frame of this job
local function target(job)
  local p, w = M.place(), job.world
  if not p or not w then return nil end
  w.frame = w.frame or (p.map and "map" or "typed") -- jobs saved by BUILD 0.5.0
  return p[w.frame]
end

-- job.world = position, facing and frame of the dock (0,0,0); local axes are turned by job.world.dir
local function toWorld(w, x, y, z)
  local d = w.dir
  if d == 1 then x, z = -z, x elseif d == 2 then x, z = -x, -z elseif d == 3 then x, z = z, -x end
  return w.x + x, w.y + y, w.z + z
end
local function toLocal(w, x, y, z)
  x, y, z = x - w.x, y - w.y, z - w.z
  local d = w.dir
  if d == 1 then return z, y, -x elseif d == 2 then return -x, y, -z elseif d == 3 then return -z, y, x end
  return x, y, z
end

function M.ready(job) return target(job) ~= nil end

-- Energy that must be left when the robot stands at the dock: enough to fly to the charger AND back again,
-- in case somebody walled it off. job.chargeCost = what the last trip really took.
function M.reserve(job)
  if not M.ready(job) then return 0 end
  autopilot.STEP_ENERGY = math.max(26, nav.moveCost * 1.7) -- measured on this server
  -- There and, if the charger cannot be reached, back again: twice the way. (What the robot keeps for the way out of the
  -- pit comes on top, and most of that is still there when it gets to the dock.)
  local t = target(job)
  t = { x = t[1], y = t[2], z = t[3] }
  local steps = not job.chargeCost and autopilot.known(job.world.frame, job.world, t)
  local cost = job.chargeCost or steps and steps * autopilot.STEP_ENERGY * 1.2 + 200
  if cost then return math.ceil(cost * 1.8 + 600) end
  return math.ceil(autopilot.estimate(job.world, t) * 1.8 + 500)
end

-------------------------------------------------------------------------------
-- Text input: "X Y Z" or "X Y Z N/E/S/W"
local function askCoords(title, lines, withDir)
  local text = ""
  while true do
    text = ui.prompt(title, "F3 COORDINATES", lines, withDir and "Example: 120 64 -35 E" or "Example: 120 64 -35", text, 30)
    if not text then return nil end
    local x, y, z, d = text:upper():match("^%s*(%-?%d+)[%s,/]+(%-?%d+)[%s,/]+(%-?%d+)%s*([NESW]?)")
    if x and (d ~= "" or not withDir) then
      return { x = tonumber(x), y = tonumber(y), z = tonumber(z), dir = DIR_OF[d] }
    end
    sound.alert()
  end
end

-- World direction of the robot: from the Navigation Upgrade, else from the geolyzer compass (moves one block)
local function worldDir()
  local d = autopilot.facing()
  if d then return d end
  if nav.hasGeolyzer() and (nav.isCompassCalibrated() or nav.calibrateCompassByMove()) then return (nav.dir + nav.compassYaw()) % 4 end
  return nil
end

-- Find out where the robot (standing at 0,0,0) is. interactive = somebody is at the keyboard and may type it in.
-- Returns true, or false and the reason.
local function locateDock(job, interactive)
  job.world, job.chargeCost, job.trip = nil, nil, nil
  local p = M.place()
  if not p then return false, "No charger is saved" end
  local at, why = autopilot.locate(PLACE)
  if at then job.world = at; return true end
  if not p.typed then return false, why end
  if not interactive then return false, "The position must be typed at the robot" end
  local dir = worldDir()
  local d = askCoords("WHERE IS THE ROBOT NOW?", {
    "The charger was typed in, so the robot has to", "know its own block too: F3, 'Looking at'.",
    dir and "It knows its direction by itself." or "Add the side its face points to: N, E, S, W.", "Esc = cancel" }, not dir)
  if not d then return false, "No position was given" end
  d.dir, d.frame = d.dir or dir, "typed"
  job.world = d
  return true
end

-- Robot stands at the dock of a new job
function M.prepare(job, interactive)
  if not M.place() then job.world, job.chargeCost, job.trip = nil, nil, nil; return end
  local ok, why = locateDock(job, interactive)
  if not ok then
    hooks.log("Charger off: " .. why)
    if interactive then
      sound.alert()
      ui.modal("WORKING WITHOUT CHARGER", { why .. "." }, { "OK" }, 15)
    end
    return
  end
  local need = M.reserve(job)
  local pct = math.ceil(need / math.max(1, computer.maxEnergy()) * 100)
  hooks.log("Charger: keeps " .. pct .. "% for the trip")
  if pct > 60 then
    job.world = nil
    sound.alert()
    ui.modal("CHARGER TOO FAR", { "The trip needs ~" .. pct .. "% of the battery.", "Working without it. Move it closer", "or add battery upgrades." }, { "OK" }, 15)
  end
end

-- After a reboot: the Navigation Upgrade knows better than any file where the robot is.
-- atDock = the robot was left at the dock, so the dock is wherever it stands now.
function M.verifyPose(job, atDock)
  if not M.place() then return end
  local at = autopilot.locate(PLACE)
  if not at then return end
  local w = job.world
  if w and not w.frame then target(job) end
  if atDock or not w then -- job started without a charger: work out the dock from the saved position
    w = { dir = (at.dir - nav.dir) % 4, x = 0, y = 0, z = 0, frame = at.frame }
    local x, y, z = toWorld(w, nav.pos.x, nav.pos.y, nav.pos.z)
    w.x, w.y, w.z = at.x - x, at.y - y, at.z - z
    job.world = w
    return
  end
  if w.frame ~= at.frame then return end
  local x, y, z = toLocal(w, at.x, at.y, at.z)
  local dir = (at.dir - w.dir) % 4
  if x ~= nav.pos.x or y ~= nav.pos.y or z ~= nav.pos.z or dir ~= nav.dir then
    hooks.log(string.format("Position corrected: %d,%d,%d", x, y, z))
    nav.setPose(x, y, z, dir)
  end
end

local function drive(job, state, outbound, fromCharger)
  local n, e0 = 0, (fromCharger or outbound and nav.atHome()) and computer.energy() or nil
  local x0, y0, z0 = 0, 0, 0
  if fromCharger then x0, y0, z0 = nav.pos.x, nav.pos.y, nav.pos.z end
  -- Point of no return: is there just enough left for the way back to where it started?
  local function turnBack(stepsLeft)
    local e, p = computer.energy(), nav.pos
    if job.chargeCost and stepsLeft * autopilot.STEP_ENERGY * 1.4 + 500 < e then return false end -- known route, close
    local back = (math.abs(p.x - x0) + math.abs(p.y - y0) + math.abs(p.z - z0)) * autopilot.STEP_ENERGY * 1.4
    if e0 then back = math.min(back, (e0 - e) * 1.1) end
    return e < back + 600
  end
  return {
    frame = job.world.frame,
    where = function()
      local x, y, z = toWorld(job.world, nav.pos.x, nav.pos.y, nav.pos.z)
      return x, y, z, (nav.dir + job.world.dir) % 4
    end,
    face = function(d) nav.face(d - job.world.dir) end,
    move = nav.fly,
    extra = function(x, y, z)
      local lx, _, lz = toLocal(job.world, x, y, z)
      return hooks.avoid(lx, lz) and 60 or 0 -- flying over the open pit would run into the flight limit
    end,
    onStep = function(stepsLeft)
      n = n + 1
      if n % 4 ~= 0 then return nil end
      if job.test then M.drawTest(job, state, stepsLeft) else hooks.draw(state) end
      local k, rc = ui.waitKey(0), hooks.popCmd()
      if not outbound then return fromCharger and turnBack(stepsLeft) and "not found in time" or nil end
      if k == "h" or (rc and rc.cmd == "ABORT") then return "abort" end
      if turnBack(stepsLeft) then return "not found in time" end
    end,
  }
end

-- The robot could only get next to the saved spot, and that works as well (the spot was the charger itself): keep it.
local function keepPlace(job, a)
  local t = target(job)
  local x, y, z = toWorld(job.world, nav.pos.x, nav.pos.y, nav.pos.z)
  local dx, dy, dz, new = x - t[1], y - t[2], z - t[3], {}
  for f, c in pairs(M.place()) do new[f] = { c[1] + dx, c[2] + dy, c[3] + dz } end
  autopilot.savePlace(PLACE, new)
  a.beside = nil
end

-- a = the stats of the flight. a.beside: something stands on the spot. The charger itself? Then there is power next to it as
-- well. Another robot? Then wait until it has gone.
local function chargeUp(job, a)
  local best, since, warned, pause = computer.energy(), computer.uptime(), false, 45
  while ui.batteryPct() < cfg.fullEnergyPct do
    hooks.draw(warned and "NO POWER" or "CHARGING")
    local k, rc = ui.waitKey(1.0), hooks.popCmd()
    if k == "h" or (rc and rc.cmd == "ABORT") then return "abort" end
    if k == "p" or (rc and rc.cmd == "PAUSE") then return "pause" end
    if computer.energy() > best then
      best, since, warned = computer.energy(), computer.uptime(), false
      if a.beside then keepPlace(job, a) end
    elseif computer.uptime() - since > 15 then -- no power or no redstone signal: keep waiting, but say so
      if not warned then hooks.log(a.beside and "Charger is taken: waiting" or "Charger gives no power"); hooks.draw("NO POWER") end
      warned, since, pause = true, computer.uptime() + pause, math.min(300, pause * 1.5)
      sound.alert()
      if a.beside then
        local t = target(job)
        local ok, b = autopilot.go(drive(job, "TO CHARGER", true), t[1], t[2], t[3], true)
        if ok then a.beside = b.beside end
      end
      best = computer.energy()
    end
    if warned then hooks.guard() end
  end
  sound.charged()
  return "ok"
end

-- Fly to the charger. Returns true, stats | false, reason
local function flyOut(job)
  local t, fromDock = target(job), nav.atHome()
  job.trip = "out"; job.atHome = false; hooks.save()
  hooks.log("To charger")
  local ok, a = autopilot.go(drive(job, "TO CHARGER", true), t[1], t[2], t[3], true)
  if not ok then return false, a end
  if fromDock and a.energy > 0 then job.chargeCost = a.energy end
  hooks.log("At charger, " .. a.steps .. " steps"); sound.arrived()
  return true, a
end

local function flyHome(job, fromCharger)
  job.trip = "back"; hooks.save()
  local w, t = job.world, target(job)
  local ok, a
  for try = 1, 3 do -- did not get home? Back to the charger: there is power there, and by now it knows more of the way
    ok, a = autopilot.go(drive(job, "FROM CHARGER", false, fromCharger), w.x, w.y, w.z)
    if ok or not fromCharger then break end
    hooks.log("Way back: " .. tostring(a))
    if not autopilot.go(drive(job, "TO CHARGER", false), t[1], t[2], t[3], true) or try == 3 then break end
    if chargeUp(job, {}) ~= "ok" then break end
  end
  if not ok then return false, a end
  if fromCharger then job.chargeCost = math.max(job.chargeCost or 0, a.energy) end
  nav.face(0)
  job.trip = nil; job.atHome = true; hooks.save()
  return true
end

-- Fly out, charge, fly back. Starts anywhere (also in the middle of an interrupted trip).
-- Returns "ok" | "abort" | "pause" (all at the dock) | "noroute" (at the dock, not charged) | "stuck"
function M.trip(job)
  local res, charged = "ok", false
  if target(job) and job.trip ~= "back" then
    hooks.draw("TO CHARGER")
    local ok, a = flyOut(job)
    if ok then
      res, charged = chargeUp(job, a), true
    else
      hooks.log("Charger: " .. a)
      res = (a == "abort") and "abort" or "noroute"
    end
  end
  local home, why = flyHome(job, charged)
  if not home then hooks.log("Way back: " .. tostring(why)); return "stuck" end
  return res
end

-------------------------------------------------------------------------------
-- Test flight: from where the robot stands to the charger, check the power, then back or stay
function M.drawTest(job, state, stepsLeft)
  local w, h = ui.size()
  local t = target(job)
  local x, y, z = toWorld(job.world, nav.pos.x, nav.pos.y, nav.pos.z)
  ui.header("TEST FLIGHT", string.format("BAT:%3d%%", ui.batteryPct()))
  ui.box(1, 2, w, h - 3, state)
  ui.text(3, 4, string.format("Robot  : %d %d %d", x, y, z), false, w - 4)
  ui.text(3, 5, string.format("Charger: %d %d %d", t[1], t[2], t[3]), false, w - 4)
  ui.text(3, 6, string.format("To go  : %d blocks", stepsLeft or 0), false, w - 4)
  ui.footer("Never breaks blocks", "[H]Stop")
end

local function testFlight()
  local job = { test = true }
  nav.startHere()
  local ok, why = locateDock(job, true)
  if not ok then
    sound.alert(); ui.modal("NO TEST FLIGHT", { why .. "." }, { "OK" })
    return
  end
  M.drawTest(job, "TO CHARGER", 0)
  local lines
  ok, why = flyOut(job)
  if ok then
    local e0 = computer.energy()
    M.drawTest(job, "CHECKING POWER", 0)
    os.sleep(2)
    local power = computer.energy() > e0
    if power and why.beside then keepPlace(job, why) end
    if not power then sound.alert(); ui.light(true) end
    lines = { "Arrived in " .. why.steps .. " steps.", power and "The charger works." or "It gives NO power. It needs a redstone signal and must touch the robot." }
  else
    sound.alert(); ui.light(true)
    lines = { why == "abort" and "Stopped." or ("Charger not reached: " .. why .. ".") }
  end
  if ui.modal("TEST FLIGHT", lines, { "FLY BACK", "STAY HERE" }) == 1 then
    ok, why = flyHome(job, false)
    if not ok then sound.alert(); ui.modal("NO WAY BACK", { "Reason: " .. tostring(why) .. "." }, { "OK" }) end
  end
  nav.startHere()
  ui.light(false)
end

-------------------------------------------------------------------------------
-- Settings screen
function M.screen()
  local sel = 1
  local actions = { "SAVE THIS SPOT AS CHARGER", "TYPE COORDINATES (F3)", "TEST FLIGHT FROM HERE", "FORGET CHARGER", "BACK" }
  local seen, why, p, how, cost
  local function look() -- takes 0.5 s, so only when something changed
    seen, why = autopilot.frames()
    p = M.place()
    local at = p and autopilot.locate(PLACE)
    how = seen and (seen.map and "KNOWN (MAP)" or "KNOWN (WAYPOINT)") or "UNKNOWN"
    cost = "-"
    if at then
      local c = p[at.frame]
      local d = math.abs(c[1] - at.x) + math.abs(c[2] - at.y) + math.abs(c[3] - at.z)
      cost = d .. " blocks, ~" .. math.ceil(autopilot.estimate(at, { x = c[1], y = c[2], z = c[3] }) / math.max(1, computer.maxEnergy()) * 100) .. "% battery"
    elseif p and p.typed then cost = "asks where the robot is" end
  end
  look()
  while true do
    local w, h = ui.size()
    ui.header("CHARGER", string.format("BAT:%3d%%", ui.batteryPct()))
    ui.box(1, 2, w, h - 3, "AUTOPILOT")
    ui.text(3, 3, "Position: " .. how, false, w - 4)
    ui.text(3, 4, "Charger : " .. (p and (p.typed and string.format("%d %d %d (F3)", p.typed[1], p.typed[2], p.typed[3]) or "SAVED") or "NOT SET"), false, w - 4)
    ui.text(3, 5, "Trip    : " .. cost, false, w - 4)
    ui.hline(1, 6, w, "ACTIONS")
    for i = 1, #actions do ui.menuRow(3, 6 + i, w - 4, actions[i], "", sel == i, w - 8) end
    ui.footer("Never breaks blocks", "[Up/Dn]Nav [Ent]Run [Q]Back")

    local k = ui.waitKey(2.0)
    if k == "up" then sel = (sel - 2) % #actions + 1
    elseif k == "down" then sel = sel % #actions + 1
    elseif k == "q" or k == "back" or k == "remote_cmd" then return
    elseif k == "enter" or k == "space" then
      sound.confirm()
      if sel == 1 then
        look()
        if seen then
          autopilot.savePlace(PLACE, seen)
          ui.modal("CHARGER SAVED", { seen.map and "Position taken from the upgrade's map." or "Position taken from a Waypoint block.", "Now place the robot at its work spot." }, { "OK" }, 10)
        else
          sound.alert()
          ui.modal("POSITION UNKNOWN", { why .. ".", "Place a Waypoint block near the charger (up to 400 blocks from the work spot), or type the coordinates." }, { "OK" })
        end
      elseif sel == 2 then
        local c = askCoords("CHARGER POSITION", { "The block where the robot stands while charging", "(or the charger itself):  X Y Z" }, false)
        if c then autopilot.savePlace(PLACE, { typed = { c.x, c.y, c.z } }) end
      elseif sel == 3 then
        if p then testFlight() else sound.alert(); ui.modal("NO CHARGER", { "Save or type the charger's place first." }, { "OK" }) end
      elseif sel == 4 then autopilot.forgetPlace(PLACE)
      else return end
      look()
    end
  end
end

return M
