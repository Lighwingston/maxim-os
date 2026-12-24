-- MAXIM-ELECTRONICS // Remote Charger v1.0
-- One saved charger place in world coordinates. On low battery the digger goes home, dumps, flies to the charger with
-- the shared autopilot (never breaks a block), charges, and flies back. The energy for that trip is always kept in reserve.

local computer = require("computer")
local autopilot = require("autopilot")

local M = {}

local PLACE = "charger"
local DIR_NAMES = { [0] = "E", [1] = "S", [2] = "W", [3] = "N" }
local DIR_OF = { E = 0, S = 1, W = 2, N = 3 }

local cfg, ui, sound, nav, hooks = nil, nil, nil, nil, nil

-- hooks: log(msg), draw(state), save(), popCmd() -> remote command or nil, avoid(x, z) -> true over the pit
function M.init(config, uiMod, soundMod, navMod, hookTable)
  cfg, ui, sound, nav, hooks = config, uiMod, soundMod, navMod, hookTable
end

function M.place() return autopilot.place(PLACE) end

-- job.world = world position and facing of the dock (0,0,0); local axes are turned by job.world.dir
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

function M.ready(job) return job.world ~= nil and M.place() ~= nil end

-- Energy that must be left when the robot stands at the dock: enough to fly to the charger AND back again,
-- in case somebody walled it off. job.chargeCost = what the last trip really took.
function M.reserve(job)
  if not M.ready(job) then return 0 end
  if job.chargeCost then return math.ceil(job.chargeCost * 2.1 + 1000) end
  return math.ceil(autopilot.estimate(job.world, M.place()) * 2.5 + 500)
end

-------------------------------------------------------------------------------
-- Text input: "X Y Z" or "X Y Z N/E/S/W"
local function askCoords(title, lines, withDir)
  local text = ""
  while true do
    local w, h = ui.size()
    ui.header(title, "")
    ui.box(1, 2, w, h - 3, "F3 COORDINATES")
    for i = 1, #lines do ui.text(3, 3 + i, lines[i], false, w - 4) end
    ui.text(3, 5 + #lines, "> " .. text .. "_", true, w - 4)
    ui.footer(withDir and "Example: 120 64 -35 E" or "Example: 120 64 -35", "[Ent]OK [Esc]Cancel")
    local k = ui.waitKey(nil, true)
    if k == "esc" then return nil end
    if k == "back" then text = text:sub(1, -2)
    elseif k == "enter" then
      local x, y, z, d = text:upper():match("^%s*(%-?%d+)[%s,/]+(%-?%d+)[%s,/]+(%-?%d+)%s*([NESW]?)")
      if x and (d ~= "" or not withDir) then
        return { x = tonumber(x), y = tonumber(y), z = tonumber(z), dir = DIR_OF[d] }
      end
      sound.alert()
    elseif k and #k == 1 and #text < 30 then text = text .. k end
  end
end

-- Robot stands at the dock of a new job: find out where that is. interactive = somebody is at the keyboard.
function M.prepare(job, interactive)
  job.world, job.chargeCost, job.trip = nil, nil, nil
  local p = M.place()
  if not p then return end
  if p.typed then
    local d = interactive and askCoords("DOCK POSITION", {
      "The charger was saved with F3 coordinates.", "Look at the robot: 'Looking at' = X Y Z,",
      "plus the side it faces: N, E, S or W.", "Esc = work without the charger." }, true)
    if not d then hooks.log("Charger off: dock unknown"); return end
    job.world = d
  else
    local at, why = autopilot.locate()
    if not at then hooks.log("Charger off: " .. why); return end
    job.world = at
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
  local p = M.place()
  if not p or p.typed then return end
  local at = autopilot.locate()
  if not at then return end
  local w = job.world
  if atDock or not w then -- job started without a charger: work out the dock from the saved position
    w = { dir = (at.dir - nav.dir) % 4, x = 0, y = 0, z = 0 }
    local x, y, z = toWorld(w, nav.pos.x, nav.pos.y, nav.pos.z)
    w.x, w.y, w.z = at.x - x, at.y - y, at.z - z
    job.world = w
    return
  end
  local x, y, z = toLocal(w, at.x, at.y, at.z)
  local dir = (at.dir - w.dir) % 4
  if x ~= nav.pos.x or y ~= nav.pos.y or z ~= nav.pos.z or dir ~= nav.dir then
    hooks.log(string.format("Position corrected: %d,%d,%d", x, y, z))
    nav.setPose(x, y, z, dir)
  end
end

local function drive(job, state, outbound)
  local n, e0 = 0, outbound and nav.atHome() and computer.energy() or nil
  -- Point of no return: is there just enough left for the way back to the dock?
  local function turnBack(stepsLeft)
    local e, p = computer.energy(), nav.pos
    if job.chargeCost and stepsLeft * autopilot.STEP_ENERGY * 1.4 + 500 < e then return false end -- known route, close
    local back = (math.abs(p.x) + math.abs(p.y) + math.abs(p.z)) * autopilot.STEP_ENERGY * 1.4
    if e0 then back = math.min(back, (e0 - e) * 1.1) end
    return e < back + 600
  end
  return {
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
      hooks.draw(state)
      local k, rc = ui.waitKey(0), hooks.popCmd()
      if not outbound then return nil end
      if k == "h" or (rc and rc.cmd == "ABORT") then return "abort" end
      if turnBack(stepsLeft) then return "not found in time" end
    end,
  }
end

local function flyHome(job, fromCharger)
  job.trip = "back"; hooks.save()
  local w = job.world
  local ok, a = autopilot.go(drive(job, "FROM CHARGER", false), w.x, w.y, w.z)
  if not ok then return false, a end
  if fromCharger then job.chargeCost = math.max(job.chargeCost or 0, a.energy) end
  nav.face(0)
  job.trip = nil; job.atHome = true; hooks.save()
  return true
end

local function chargeUp()
  local best, since, warned = computer.energy(), computer.uptime(), false
  while ui.batteryPct() < cfg.fullEnergyPct do
    hooks.draw(warned and "NO POWER" or "CHARGING")
    local k, rc = ui.waitKey(1.0), hooks.popCmd()
    if k == "h" or (rc and rc.cmd == "ABORT") then return "abort" end
    if k == "p" or (rc and rc.cmd == "PAUSE") then return "pause" end
    if computer.energy() > best then best, since, warned = computer.energy(), computer.uptime(), false
    elseif computer.uptime() - since > 15 then -- no power or no redstone signal: keep waiting, but say so
      if not warned then hooks.log("Charger gives no power") end
      warned, since = true, computer.uptime() + 45
      sound.alert()
    end
  end
  return "ok"
end

-- Fly out, charge, fly back. Starts anywhere (also in the middle of an interrupted trip).
-- Returns "ok" | "abort" | "pause" (all at the dock) | "noroute" (at the dock, not charged) | "stuck"
function M.trip(job)
  local res, charged = "ok", false
  local p = M.place()
  if p and job.trip ~= "back" then
    job.trip = "out"; job.atHome = false; hooks.save()
    hooks.log("To charger"); hooks.draw("TO CHARGER")
    local fromDock = nav.atHome()
    local ok, a, b = autopilot.go(drive(job, "TO CHARGER", true), p.x, p.y, p.z)
    if ok then
      if fromDock and a.energy > 0 then job.chargeCost = a.energy end
      hooks.log("At charger, " .. a.steps .. " steps")
      res, charged = chargeUp(), true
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
-- Settings screen
function M.screen()
  local sel = 1
  local actions = { "SAVE THIS SPOT AS CHARGER", "TYPE COORDINATES (F3)", "TEST: FLY THERE AND BACK", "FORGET CHARGER", "BACK" }
  while true do
    local w, h = ui.size()
    local at, why = autopilot.locate()
    local p = M.place()
    ui.header("CHARGER", string.format("BAT:%3d%%", ui.batteryPct()))
    ui.box(1, 2, w, h - 3, "AUTOPILOT")
    ui.text(3, 3, "Robot  : " .. (at and string.format("%d %d %d %s", at.x, at.y, at.z, DIR_NAMES[at.dir]) or why), false, w - 4)
    ui.text(3, 4, "Charger: " .. (p and string.format("%d %d %d%s", p.x, p.y, p.z, p.typed and " (F3)" or "") or "NOT SET"), false, w - 4)
    local cost = "-"
    if p and at and not p.typed then
      cost = "~" .. math.ceil(autopilot.estimate(at, p) / math.max(1, computer.maxEnergy()) * 100) .. "% battery from here"
    end
    ui.text(3, 5, "Trip   : " .. cost, false, w - 4)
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
        if at then
          autopilot.savePlace(PLACE, at.x, at.y, at.z, false)
          ui.modal("CHARGER SAVED", { string.format("X:%d Y:%d Z:%d", at.x, at.y, at.z), "Now place the robot at its work spot." }, { "OK" }, 10)
        else
          sound.alert()
          ui.modal("POSITION UNKNOWN", { why .. ".", "Install one, or type the coordinates." }, { "OK" })
        end
      elseif sel == 2 then
        local c = askCoords("CHARGER POSITION", { "Block where the robot stands while charging", "(next to the charger):  X Y Z" }, false)
        if c then autopilot.savePlace(PLACE, c.x, c.y, c.z, true) end
      elseif sel == 3 then
        if not p then sound.alert()
        else
          local job = {}
          nav.setPose(0, 0, 0, 0)
          M.prepare(job, true)
          if job.world then
            local res = M.trip(job)
            ui.modal("TEST RESULT", { res == "ok" and "Route works, robot is back." or ("Result: " .. res) }, { "OK" })
          end
        end
      elseif sel == 4 then autopilot.forgetPlace(PLACE)
      else return end
    end
  end
end

return M
