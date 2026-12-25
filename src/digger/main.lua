-- MAXIM-ELECTRONICS // DIGGER v8.0 (Low-RAM 384KB-safe entrypoint)
-- Lazy-loads `remote.lua` ONLY when paired or when Link menu is opened,
-- and keeps core runner compact so 384KB robots never OOM at boot!

do
  local fs = require("filesystem")
  if fs.exists("/tmp/.maxim_shell") then
    fs.remove("/tmp/.maxim_shell")
    return
  end
end

package.path = "/maxim/?.lua;" .. package.path

local computer = require("computer")
local component = require("component")
local fs = require("filesystem")
local os = require("os")

-- Is a program file missing or damaged (an older updater did not know it, the floppy was taken out too early, the disk
-- was full)? Every module compiles and ends with "return M", this file with "return 0". What is not complete is fetched again.
for _, name in ipairs({ "digger", "version", "boot", "updater", "ui", "sound", "net", "state", "tools", "tasks", "nav", "loot", "miner", "fluid", "radar", "autopilot", "charger", "keep", "remote" }) do
  local path = "/maxim/" .. name .. ".lua"
  if not fs.exists(path) and fs.exists(path .. ".tmp") then fs.rename(path .. ".tmp", path) end -- power cut while swapping: the new file is complete
  if name ~= "version" and name ~= "boot" then
    local f = io.open(path, "rb")
    local tail = f and f:seek("end", -9) and f:read(9)
    if f then f:close() end
    if tail ~= (name == "digger" and "return 0\n" or "return M\n") or not loadfile(path) then
      print("Repairing " .. path .. ", leave the floppy in...")
      local ok, upd = pcall(require, "updater")
      local done, err = false, "Then run its deploy.lua"
      if ok then done, err = upd.repair(path) end
      if not done then
        io.stderr:write(path .. " is damaged.\n" .. tostring(err) .. "\nInsert the update floppy and type: reboot\n")
        return
      end
      if name == "digger" then computer.shutdown(true) end -- (what runs now is the damaged one)
    end
  end
end
package.loaded["updater"] = nil

local ui = require("ui")
local sound = require("sound")
local cfg = require("config")
local stateStore = require("state")
local tools = require("tools")
computer.freeMemory()
local tasks = require("tasks")
local nav = require("nav")
local loot = require("loot")
local miner = require("miner")
computer.freeMemory()

-- The autopilot is loaded only when a charger is saved or its screen is opened (RAM).
local charger = {
  ready = function() return false end, reserve = function() return 0 end, place = function() return nil end,
  prepare = function(j) j.world, j.trip = nil, nil end, verifyPose = function() end,
}
local chargerHooks = nil

local remote, remoteErr, curPlan, curPassInfo = nil, nil, nil, nil
local curStateLabel = "IDLE"
local AOE_MODES = { "auto", "3x3", "1x1" }
local logs = {}
local job = {
  queue = {}, activeIdx = 1, passIdx = 1, laneIdx = 0, stepIdx = 0,
  trips = 0, blocksDug = 0, active = false, atHome = true,
}

local function getLocalVersionLabel()
  local ok, v = pcall(dofile, "/maxim/version.lua")
  return (ok and type(v) == "table" and v.label) or "BUILD ?"
end

local function checkMediaUpdate(showModal)
  computer.freeMemory()
  local ok, upd = pcall(require, "updater")
  if not ok or not upd then return false end
  local updated = upd.promptIfAvailable(ui, sound)
  if not updated and showModal then
    ui.modal("SYSTEM UPDATE", {
      "Current : " .. upd.localVersion().label,
      "No newer update found on media.",
    }, { "OK" })
  end
  package.loaded["updater"] = nil
  computer.freeMemory()
  return updated
end

local function addLog(msg)
  local sec = math.floor(computer.uptime())
  table.insert(logs, string.format("%02d:%02d %s", math.floor(sec / 60) % 60, sec % 60, tostring(msg)))
  if #logs > 6 then table.remove(logs, 1) end
end

-- Light and alarm follow the state: yellow = normal, red = an error, blinking red = low charge.
-- Low charge also beeps: pi-pi every 2 s on the way home and to the charger, every 20 s in the menu, silent while charging.
local RED = { STUCK = true, ["NO CHEST"] = true, ["CHEST FULL"] = true, ["TOOL LOW"] = true, ["NO POWER"] = true, ["NO ROUTE"] = true }
local lastDug = nil -- blocks dug at the last low battery
local lowUntil, lastAlarm = nil, 0 -- lowUntil = battery % that ends the low charge alarm
local function alarm()
  if not lowUntil or curStateLabel == "CHARGING" then return end
  local now = computer.uptime()
  if now - lastAlarm >= (job.active and 2 or 20) then lastAlarm = now; sound.lowBattery() end
end
local blinkAt, dark = 0, false
local function mood()
  local pct = ui.batteryPct()
  if pct <= (cfg.lowEnergyPct or 18) then lowUntil = lowUntil or pct + 15
  elseif lowUntil and pct >= lowUntil then lowUntil = nil end
  if lowUntil and curStateLabel ~= "CHARGING" then
    if computer.uptime() - blinkAt >= 0.7 then blinkAt, dark = computer.uptime(), not dark end
    ui.light(true, dark)
  else ui.light(lowUntil ~= nil or RED[curStateLabel]) end
  alarm()
end

local function sendTelem(st, force)
  if st then curStateLabel = st end
  mood()
  if remote then remote.sendTelemetry(job, curPlan, curPassInfo, logs, curStateLabel, force) end
end

local function popRemoteCmd()
  return remote and remote.popCmd() or nil
end

local function hasRadioHw()
  return component.isAvailable("modem") or component.isAvailable("tunnel")
end

local function ensureRemoteLoaded(forceLoad)
  if remote then return remote end
  if not hasRadioHw() then remoteErr = "NO RADIO"; return nil end
  if (not forceLoad) and (not fs.exists("/maxim/paired.lua")) then return nil end
  computer.freeMemory()
  local ok, mod = pcall(require, "remote")
  if ok and mod then
    remote = mod
    remoteErr = nil
    remote.init(ui, sound, tools, nav, addLog, function(f) sendTelem(curStateLabel, f) end)
    computer.freeMemory()
  else
    remoteErr = tostring(mod or "load failed"):match("([^\r\n]+)") or "load failed"
  end
  return remote
end

local function loadCharger()
  if charger.trip then return end
  computer.freeMemory()
  charger = require("charger")
  charger.init(cfg, ui, sound, nav, chargerHooks)
end

local function saveCheckpoint()
  job.pose, job.atHome = nav.getPose(), nav.atHome()
  job.blocksDug = nav.blocksDug
  job.yaw = nav.compassYaw()
  job.east, job.eastSure = tools.eastWest, tools.eastSure
  job.moveCost = nav.moveCost
  stateStore.save(cfg.statePath, job)
end

nav.onPose = function(x, y, z, dir, moving)
  if job.active then
    mood() -- before the position is written: the robot must not wait between the two
    stateStore.logPose(cfg.statePath, x, y, z, dir, moving)
  end
end

local function clearCheckpoint()
  job.active = false
  job.atHome = true
  stateStore.clear(cfg.statePath)
end

local function drawTelemetry(task, plan, passInfo, st)
  curStateLabel = st or "DIGGING"
  curPlan, curPassInfo = plan, passInfo
  local w, h = ui.size()
  local lTag = (remote and remote.linkTag()) or ""
  ui.header(string.format("RUN [%d/%d]", job.activeIdx, #job.queue), string.format("%sBAT:%3d%%", lTag, ui.batteryPct()))
  ui.box(1, 2, w, h - 3, "EXCAVATION TELEMETRY")

  local totalSteps, doneSteps = plan and plan.totalSteps or 1, job.stepIdx
  for i = 1, plan and math.min(job.laneIdx, plan.segCount) or 0 do doneSteps = doneSteps + plan.segments[i].steps end
  local ratio = (totalSteps > 0) and (doneSteps / totalSteps) or 0

  ui.text(3, 3, "Task : " .. tasks.formatSummary(task), false, w - 4)
  ui.text(3, 4, string.format("Pos  : X:%-3d Z:%-3d Y:%-3d Dir:%s", nav.pos.x, nav.pos.z, nav.pos.y, nav.dirName()), false, w - 4)
  ui.text(3, 5, "Pass : ", false)
  local barW = math.max(10, w - 26)
  ui.progressBar(10, 5, barW, ratio)
  ui.text(10 + barW + 8, 5, "P" .. job.passIdx, false, 6)
  ui.text(3, 6, string.format("Dug  : %-6d Trips:%-3d Free:%2d", nav.blocksDug, job.trips, nav.freeSlots()), false, w - 4)
  ui.text(3, 7, string.format("Tool : %-11s St:%s", tools.statusText(), curStateLabel), false, w - 4)

  ui.hline(1, 8, w, "LOG")
  local maxRows = h - 11
  local sIdx = math.max(1, #logs - maxRows + 1)
  local row = 9
  for i = sIdx, #logs do
    if row <= h - 2 then ui.dimText(3, row, "> " .. logs[i], w - 4); row = row + 1 end
  end

  local aoeStr = (plan and plan.aoe == 3) and "3x3" or "1x1"
  ui.footer(string.format("Y=%d | AoE:%s | EYES:%s", passInfo and passInfo.walkY or nav.pos.y, aoeStr, nav.eyes() and "32 BLOCKS" or nav.hasGeolyzer() and "STARTING" or "NONE"),
    "[P]Pause [Spc]Hold [H]Abort")
  sendTelem(curStateLabel, false)
end

local function navCtx(task)
  return { passIdx = job.passIdx, startY = task.startY or 0, vertical = task.vertical or "down", lane = job.laneIdx, kept = task.kept }
end

-- Waiting costs energy as well, a whole night of it more than a battery holds. So wherever the robot waits it asks here:
-- nearly empty and nobody charges it? Then it saves everything and switches itself off. Switched on again it goes on.
local offPct, lastSeenE = nil, 0
local function guard()
  local pct, e = ui.batteryPct(), computer.energy()
  offPct = offPct or math.max(1, math.min(5, pct - 2)) -- (switched on with less: a little later)
  local rising = e > lastSeenE
  lastSeenE = e
  if pct > offPct or rising then return end
  addLog("Battery nearly empty: switched off")
  if job.active then saveCheckpoint() end
  sendTelem("SWITCHED OFF", true); sound.alert(); os.sleep(0.5)
  computer.shutdown()
end

local chargeTrip
-- Error dialog: red light, alarm until somebody answers. Nobody does? At the dock the robot flies to its charger in time
-- and asks again when it is back; the base PC hears from it all the while.
local function alarmModal(title, lines, buttons, countdown)
  local tried = title == "NO ROUTE TO CHARGER"
  while true do
    sound.alert(); ui.light(true)
    local r = ui.modal(title, lines, buttons, countdown, { danger = true, every = sound.alert, stop = function()
      sendTelem(curStateLabel, false)
      if not tried and nav.atHome() and charger.ready(job) and computer.energy() <= math.max(computer.maxEnergy() * 0.25, nav.reserve * 1.05) then return true end
      guard()
    end })
    if r ~= 0 then return r end
    local st = curStateLabel
    tried = chargeTrip(true) ~= "ok"
    curStateLabel = st
  end
end

-- Walk to the dock; never pretend to be there. Blocked paths are retried and reported instead of dumping in the pit.
local function goHome(task, plan)
  local wait = 20
  while not nav.returnHome(plan, navCtx(task)) do
    addLog(string.format("Way home blocked %d,%d,%d", nav.pos.x, nav.pos.y, nav.pos.z))
    drawTelemetry(task, plan, nil, "STUCK")
    saveCheckpoint()
    if alarmModal("RETURN BLOCKED", { string.format("At X:%d Y:%d Z:%d", nav.pos.x, nav.pos.y, nav.pos.z), "Clear the way, or install a Hover Upgrade." }, { "RETRY", "STOP HERE" }, ui.batteryPct() > 10 and wait or nil) == 2 then
      return false
    end
    wait = math.min(600, wait * 2) -- every try costs energy
  end
  job.atHome = true
  return true
end

-- Remote charger trip from the dock. Returns "ok" or a stop code (once = no questions: "noroute" when it did not work).
-- It tries again by itself, but less and less often, and only as long as there is enough energy for the way.
function chargeTrip(once)
  local wait = 60
  while true do
    local yaw = nav.compassYaw()
    miner.reset(); nav.releaseRadar() -- RAM for the route planner
    local res = charger.trip(job)
    nav.setCompassYaw(yaw)
    nav.reserve = charger.reserve(job)
    if res ~= "noroute" or once then return res end
    drawTelemetry(job.queue[job.activeIdx] or job.queue[#job.queue], curPlan, curPassInfo, "NO ROUTE")
    local enough = computer.energy() > nav.reserve / 2
    if alarmModal("NO ROUTE TO CHARGER", { "The robot is back at the dock.", enough and "Clear a way, or charge it here." or "Not enough energy for another try: charge it here." }, { "RETRY", "ABORT" }, enough and wait or nil) == 2 then return "abort" end
    if ui.batteryPct() >= cfg.fullEnergyPct then return "ok" end
    wait = math.min(900, wait * 2)
  end
end

-- Junk does not go into the chest: it stays on board until the robot is full (loot.lua)
local function junkSlots(task) return task.trashJunk and loot.mode ~= "chest" and loot.junk() or {} end

-- Junk that comes back in the pit is thrown at the dock, to a side where nothing is dug
local function junkAtDock(task)
  if not task.trashJunk or loot.mode ~= "dock" then return end
  local b, chest = tasks.computeBounds(task), ({ front = 0, right = 1, back = 2, left = 3 })[cfg.chestSide or "back"]
  for d = 0, 3 do
    if d ~= chest and not tasks.inBoundsXZ(b, d == 0 and 1 or d == 2 and -1 or 0, d == 1 and 1 or d == 3 and -1 or 0) then
      nav.face(d)
      if loot.dropAhead() then nav.face(0); return end
    end
  end
  nav.face(0)
  loot.mode = "chest" -- walls all around
end
local TOP_UP = 0.06 -- share of the battery that must be left for digging, or it flies to the charger while it is at the dock
local FULL = math.max(2, cfg.minFreeSlots or 2) -- so few slots free = full (a swing rarely brings more than two new kinds)
local function countOf(set) local n = 0; for _ in pairs(set) do n = n + 1 end return n end

-- Home, empty the inventory, charge, check the tools. Ends at the dock: the miner picks the nearest work from there.
local function performHomeService(task, plan, passInfo, reason)
  addLog("Home: " .. reason)
  local wx, wy, wz = nav.pos.x, nav.pos.y, nav.pos.z -- where the work goes on
  drawTelemetry(task, plan, passInfo, "TO HOME")
  if reason == "Low battery" then
    lowUntil = ui.batteryPct() + 15; alarm()
    -- Hardly anything dug since the last charge: the margin eats the whole battery, so make it smaller
    if lastDug and nav.blocksDug - lastDug < 60 then nav.thrift = math.max(0.3, nav.thrift * 0.7) end
    lastDug = nav.blocksDug
  elseif reason == "Tool low" then sound.alert()
  else sound.homeTrip() end

  if not goHome(task, plan) then return "stuck" end
  job.trips = job.trips + 1; saveCheckpoint()

  drawTelemetry(task, plan, passInfo, "DUMPING")
  junkAtDock(task)
  local junk = junkSlots(task)
  local dumped, dumpSt = nav.dumpToChest(junk)
  while dumpSt == "no_chest" and nav.usedSlots() > tools.slotCount() + countOf(junk) do
    addLog("Chest missing!")
    drawTelemetry(task, plan, passInfo, "NO CHEST")
    if alarmModal("CHEST MISSING", { "No container on " .. string.upper(cfg.chestSide) .. " side.", "Place chest at Home, then RETRY." }, { "RETRY", "ABORT" }) == 2 then
      return "abort"
    end
    dumped, dumpSt = nav.dumpToChest(junk)
  end
  loot.reset()
  addLog("Dumped " .. dumped .. " stacks"); sound.arrived()

  -- Power at the dock: top up on every visit. A remote charger costs a flight, so on other visits (slots full, tool) it is
  -- used only when the rest of the battery would not last for a good while. Only a low battery waits for a dead charger.
  local lastE, topUp = computer.energy(), true
  if reason == "Low battery" and not charger.ready(job) and fs.exists("/maxim/places.txt") then -- the dock could not be located at the start: try again
    loadCharger(); charger.prepare(job, false); nav.reserve = charger.reserve(job)
  end
  if (reason == "Low battery" or nav.spare(wx, wy, wz) < computer.maxEnergy() * TOP_UP) and charger.ready(job) then
    os.sleep(1.5)
    if computer.energy() <= lastE then -- no charger at the dock: use the saved one
      local res = chargeTrip()
      if res ~= "ok" then return res end
      topUp = false
    end
    lastE = computer.energy()
  end
  if topUp and ui.batteryPct() < cfg.fullEnergyPct then addLog("Charging -> " .. cfg.fullEnergyPct .. "%") end
  local grew = computer.uptime()
  while topUp and ui.batteryPct() < cfg.fullEnergyPct do
    local dead = computer.uptime() - grew > 15
    drawTelemetry(task, plan, passInfo, dead and "NO POWER" or "CHARGING")
    if dead then guard() end
    if dead and computer.uptime() - grew > 60 then grew = computer.uptime() - 15; addLog("No power at the dock!"); sound.alert() end
    local k = ui.waitKey(1.0)
    local rc = popRemoteCmd()
    if rc then if rc.cmd == "ABORT" then k = "h" elseif rc.cmd == "PAUSE" then k = "p" end end
    if k == "h" then return "abort" end
    if k == "p" then return "pause" end
    if computer.energy() > lastE then grew = computer.uptime() elseif reason ~= "Low battery" then break end
    lastE = computer.energy()
  end

  tools.scanInventory()
  local worn = tools.worn
  if worn and tools.hasKind(worn, cfg.minToolDurability) then worn = nil end
  if worn or not tools.ensureHealthy(cfg.minToolDurability, plan.aoe) then
    addLog(worn and (worn == "soft" and "Excavator" or "Hammer") .. " worn out" or "Tool low/missing")
    drawTelemetry(task, plan, passInfo, "TOOL LOW")
    if alarmModal("TOOL ALERT", { worn and "The " .. (worn == "soft" and "excavator/shovel" or "hammer/pickaxe") .. " is worn out." or "Tool critical or missing.", "Replace tool, then press RETRY." }, { "RETRY", "ABORT" }) == 2 then
      return "abort"
    end
    tools.inspectEquipped(); tools.scanInventory(); tools.ensureHealthy(cfg.minToolDurability, plan.aoe)
  end

  tools.worn = nil
  -- (the same limit that sends it home, or it would come straight back for ever; junk on board is thrown out in the pit)
  while nav.freeSlots() + countOf(junk) <= FULL do
    drawTelemetry(task, plan, passInfo, "CHEST FULL")
    if alarmModal("CHEST FULL", { "Dump chest appears full.", "Empty chest, then press RETRY." }, { "RETRY", "ABORT" }) == 2 then
      return "abort"
    end
    nav.dumpToChest(junk)
  end

  if lowUntil then sound.charged() else sound.back() end
  lowUntil = nil
  drawTelemetry(task, plan, passInfo, "RESUMING")
  saveCheckpoint()
  return "ok"
end

local function enterHoldLoop(task, plan, passInfo)
  addLog("Hold"); sound.homeTrip(); saveCheckpoint(); drawTelemetry(task, plan, passInfo, "HOLD")
  while true do
    local hk = ui.waitKey(0.5)
    local rc = popRemoteCmd()
    if rc then
      if rc.cmd == "RESUME" or rc.cmd == "HOLD" then return nil end
      if rc.cmd == "PAUSE" then return "p" end
      if rc.cmd == "ABORT" then return "h" end
    end
    if hk == "space" or hk == "enter" then return nil end
    if hk == "p" or hk == "h" then return hk end
    sendTelem("HOLD", false)
    if not nav.atHome() and nav.needsLowEnergyReturn() then return "low" end
    guard()
  end
end

local warnedBlind = false
local WAY = 0.4 -- seconds per block of the way home and back
local STOP = { abort = "aborted", pause = "paused", stuck = "stuck" }

local function runTask(task)
  local det = tools.getMaxAoe()
  local isQuarry, up = task.mode == "quarry", task.vertical == "up"
  local ctx = navCtx(task)
  local plan, passInfo = nil, nil
  local lastDraw, lastSent, stepCnt, holding = 0, 0, 0, false

  -- "moved" = everything is fine, but the robot is at the dock now
  local function service(reason)
    saveCheckpoint()
    local res = performHomeService(task, plan, passInfo, reason)
    lastDraw = 0
    return res == "ok" and "moved" or res
  end

  -- Inventory / battery / tool check: "ok" or a stop code
  -- tx, ty, tz: where the robot wants to go next, so it leaves early enough for the way home from there
  local function checkService(tx, ty, tz)
    local free = loot.watch(tools.swings)
    if task.trashJunk and free <= FULL then
      local mode = loot.mode
      loot.makeRoom(tools.swings)
      if loot.mode ~= mode then addLog(loot.mode == "dock" and "Junk comes back: to the dock" or "Junk cannot be thrown: to the chest") end
      free = nav.freeSlots()
      -- Ores fill the slots, and the rest is thrown out stack by stack after every swing? As soon as that has cost more time
      -- than the way to the chest and back, go there. (a throw 0.6 s, a step 0.5 s)
      local p = nav.pos
      if loot.useful >= 4 and loot.waste * 0.6 > (math.abs(p.x) + math.abs(p.y) + math.abs(p.z)) * WAY + 8 + loot.useful * 0.6 then return service("Inventory full") end
    end
    if nav.needsLowEnergyReturn(tx, ty, tz) then return service("Low battery") end
    if free <= FULL then return service("Inventory full") end
    if tools.worn then return service("Tool low") end
    if tools.checkDue() then
      if not tools.ensureHealthy(cfg.minToolDurability, plan.aoe) then return service("Tool low") end
    end
    return "ok"
  end

  -- Everything that is not digging costs time as well, so it is done rarely: keys every 6th step (~4 s, none gets lost),
  -- the screen every 10 s (the base PC still hears from the robot every 5 s), saving every 32 steps (the position is
  -- logged with every move)
  local function housekeeping(tx, ty, tz)
    stepCnt = stepCnt + 1
    job.laneIdx, job.stepIdx = miner.lane, miner.done
    if stepCnt % 32 == 0 then saveCheckpoint() end
    local now = computer.uptime()
    if now - lastDraw >= 10 then drawTelemetry(task, plan, passInfo, miner.state); lastDraw, lastSent = now, now
    elseif now - lastSent >= 5 then curStateLabel = miner.state; sendTelem(curStateLabel, false); lastSent = now end
    if stepCnt % 6 == 0 or holding then
      local key = holding and "space" or ui.waitKey(0)
      local rc = popRemoteCmd()
      if rc then
        if rc.cmd == "HOLD" then key = "space"
        elseif rc.cmd == "PAUSE" then key = "p"
        elseif rc.cmd == "ABORT" then key = "h"
        elseif rc.cmd == "SERVICE" then
          return service("Remote dump")
        end
      end
      if key == "space" then
        key = enterHoldLoop(task, plan, passInfo)
        holding = key == "low" -- charged, it goes on waiting at the dock
        if holding then return service("Low battery") end
      end
      if key == "p" or key == "h" then return key == "p" and "pause" or "abort" end
    end
    return checkService(tx, ty, tz)
  end

  if not nav.isCompassCalibrated() then
    nav.calibrateCompassByMove()
    if nav.eyes() then saveCheckpoint() end -- known from now on, also after a power cut
  end
  if not nav.hasGeolyzer() and job.passIdx == 1 and (task.startY or 0) >= -2 and not up then
    tools.equipKind("soft", cfg.minToolDurability, 3)
  end

  if not nav.hasGeolyzer() and not warnedBlind then
    warnedBlind = true
    addLog("NO GEOLYZER: digging blind")
    sound.alert()
    ui.modal("NO GEOLYZER", { nav.radarError and "Not enough memory to use the Geolyzer. Add a memory stick." or "Without a Geolyzer the robot cannot see blocks. It digs slower and leaves some mixed blocks." }, { "DIG ANYWAY" }, 10)
  end

  tools.onLearn = function(info, kind)
    sound.learned()
    addLog((info.name:match(":(.+)$") or info.name) .. " -> " .. (kind == "soft" and "SHOVEL" or kind == "stone" and "HAMMER" or "one by one"))
  end
  miner.init(tools, nav, loot, housekeeping, addLog)
  miner.fluids = cfg.removeFluids ~= false
  loot.reserve(0)

  -- Less than 3 blocks wide or high: hammer and excavator would cut into what stands around. Ask before doing that.
  local size, flat = tasks.computeBounds(task), tasks.isFlat(task) and not tasks.isPeeled(task)
  while not tools.hasToolEquipped() and tools.slotCount() == 0 do
    if alarmModal("NO TOOL", { "There is no hammer, pickaxe or shovel in the robot.", "Put one in, then press RETRY." }, { "RETRY", "ABORT" }) == 2 then return "aborted" end
    tools.inspectEquipped(); tools.scanInventory(); det = tools.getMaxAoe()
  end
  if (math.min(size.width, size.length) < 3 or flat or tasks.resolveAoe(task, det) == 1) and not tools.canSingle("stone") and task.wider == nil then
    local why = (size.width < 3 or size.length < 3) and string.format("The area is only %d x %d.", size.width, size.length) or flat and "The room is only " .. (task.height or 1) .. " high." or "Tool AoE is set to 1x1."
    if alarmModal("NO 1x1 PICKAXE", { why .. " A 3x3 tool reaches out of it.", "Put a normal pickaxe in, or dig wider." }, { "ABORT", "DIG WIDER" }, 60) == 1 then
      tools.scanInventory()
      if not tools.canSingle("stone") then return "aborted" end
    else task.wider = true end
  end
  miner.wider = task.wider == true
  task.kept = task.kept or nav.dockBlocks(size, up, nav.atHome()) -- (saved with the task)
  nav.keep(task.kept)

  -- Water and lava that a layer could not get rid of. Leaks that stayed open: one layer deeper there are blocks on board and
  -- something for them to hold on to, so the robot goes back up then, the lowest layer first. Then the layers into which it
  -- ran are looked at again.
  if job.passIdx == 1 then job.wet, job.open = nil, nil end
  local wet, open, tries = job.wet or {}, job.open or {}, {} -- pass -> open leaks (0 = only look again); what stayed open; how often it was tried
  job.wet, job.open = wet, open -- (saved with the job)
  local function note(pass, before)
    local n = miner.flood
    open[pass] = n
    if miner.refused then wet[pass] = nil; return end -- (going back would not help)
    wet[pass] = n > 0 and (not before or before == 0 or n < before) and n or nil
    if n > 0 and not before then addLog("Water or lava: " .. n .. " leaks left open") end
    for p = 1, miner.source and pass - 1 or 0 do
      local L = tasks.planPass(task, p, plan.aoe)
      if L and miner.source >= L.workMin and miner.source <= L.workMax and (wet[p] or (tries[p] or 0) < 3) then
        wet[p], wet[pass] = wet[p] or 1, wet[pass] or 0
      end
    end
  end
  local function goBack(pass)
    for _ = 1, 20 do
      local at, most = nil, 0
      for p = pass, 1, -1 do
        most = math.max(most, wet[p] or 0)
        if (wet[p] or 0) > 0 and p < pass then at = at or p end
      end
      loot.reserve(most)
      if at and loot.plugs() < math.min(wet[at], 48) or not at and most > 0 then return "ok" end
      for p = pass, at and pass + 1 or 1, -1 do if wet[p] then at = p end end
      if not at then return "ok" end
      tries[at] = (tries[at] or 0) + 1
      local n = wet[at]
      if n > 0 then addLog("P" .. at .. ": back to close leaks") end
      miner.back = true
      local r = miner.dig(tasks.planPass(task, at, plan.aoe), plan, navCtx(task), isQuarry)
      miner.back = false
      if r ~= "ok" and r ~= "again" and r ~= "bottom" then return r end
      if r ~= "again" then note(at, n) end
      if tries[at] >= 3 then wet[at] = nil end
    end
    return "ok"
  end

  local function finish(why)
    addLog(why)
    job.leaks = 0 -- (for the last screen)
    for _, n in pairs(open) do job.leaks = job.leaks + n end
    return "done"
  end

  local empty = 0 -- layers in a row in which there was nothing to dig
  while true do
    miner.survey(task, det)
    local bad = tools.eastWest and { [tools.eastWest == 0 and "x" or "z"] = miner.quick } -- fast tools dig best to the north and south
    plan = tasks.buildScanPlan(task, det, nav.pos.x, nav.pos.z, nav.dir, job.laneIdx > 0 and job.planKey or nil, bad)
    job.planKey = plan.key
    passInfo = tasks.planPass(task, job.passIdx, plan.aoe)
    job.top = passInfo and not up and passInfo.workMax or nil -- everything above is dug (nav.compareWalls)
    curPlan, curPassInfo = plan, passInfo
    if not passInfo then return finish("Task complete") end
    addLog(string.format("P%d Y%d %d lanes%s", job.passIdx, passInfo.walkY, plan.laneCount, nav.eyes() and " GEO" or " BLIND"))
    sound.note()
    local dug = nav.blocksDug
    local r = miner.dig(passInfo, plan, navCtx(task), isQuarry)
    passInfo = miner.layer() or passInfo -- (one row higher over bedrock)
    if STOP[r] then return STOP[r] end
    if r == "shut" then
      if not goHome(task, plan) then return "stuck" end
      local c = alarmModal("WALLED IN", { "The robot cannot start: every 3x3 swing here would break blocks outside the area.", "Dig 2 blocks free: " .. nav.wayIn(plan.bounds) .. ". Or put a normal pickaxe in." }, { "ABORT", "RETRY", "DIG ANYWAY" }, 60)
      if c == 1 then return "aborted" end
      if c == 3 then nav.breakIn(plan.bounds, up) end
      tools.inspectEquipped(); tools.scanInventory(); miner.reset()
    end
    empty = nav.blocksDug == dug and empty + 1 or 0
    local last = r == "bottom" and "Bedrock reached" or r == "ok" and isQuarry and (miner.overVoid(tasks.planPass(task, job.passIdx + 1, plan.aoe)) or empty > 9) and "Void below: floor stays"
    if r == "ok" or r == "bottom" then
      note(job.passIdx)
      if next(wet) then
        local back = goBack(job.passIdx)
        if STOP[back] then return STOP[back] end
        if back ~= "ok" then r = "again" end
      end
    end
    if last and r ~= "again" then return finish(last) end
    if r == "ok" then job.passIdx, job.laneIdx, job.stepIdx = job.passIdx + 1, 0, 0 end -- else: once more, after a trip to the charger
    saveCheckpoint(); computer.freeMemory(); os.sleep(0)
  end
end

local function waitPausedModal()
  sendTelem("PAUSED", true)
  local w, h = ui.size()
  local bw, bh = math.min(w - 4, 44), 8
  local bx, by = math.floor((w - bw) / 2) + 1, math.floor((h - bh) / 2) + 1
  local sel, tried = 1, false
  while true do
    ui.box(bx, by, bw, bh, "JOB PAUSED")
    ui.text(bx + 2, by + 2, "Parked at Home (0,0,0).", false, bw - 4)
    ui.text(bx + 2, by + 3, "Resume locally or from COMPLEX.", false, bw - 4)
    ui.text(bx + 4, by + 6, "[ RESUME ]", sel == 1)
    ui.text(bx + 18, by + 6, "[ MENU ]", sel == 2)
    local k = ui.waitKey(1.0)
    local rc = popRemoteCmd()
    if rc then
      if rc.cmd == "RESUME" then return "resume" end
      if rc.cmd == "ABORT" then clearCheckpoint(); sendTelem("IDLE", true); return "menu" end
      if rc.cmd == "START_TASK" and type(rc.task) == "table" then
        job.queue = { tasks.newTask(rc.task) }
        job.activeIdx = 1; job.passIdx = 1; job.laneIdx = 0; job.stepIdx = 0; job.trips = 0; nav.blocksDug = 0
        return "fresh"
      end
    end
    if k == "left" or k == "right" or k == "tab" then sel = (sel == 1) and 2 or 1
    elseif k == "enter" or k == "space" then return (sel == 1) and "resume" or "menu"
    elseif k == "q" or k == "back" then return "menu" end
    sendTelem("PAUSED", false)
    if not tried and nav.atHome() and charger.ready(job) and ui.batteryPct() <= 25 then tried = chargeTrip(true) ~= "ok" end
    guard()
  end
end

local function runQueue(isFresh)
  if #job.queue == 0 then return end
  if isFresh then for _, t in ipairs(job.queue) do t.shift = nil end end -- new place, new ground
  tools.inspectEquipped(); tools.scanInventory() -- they may have been put in after the start
  if isFresh then nav.startHere(); job.atHome = true; charger.prepare(job, isFresh == "local") end
  nav.moveCost = job.moveCost or nav.moveCost
  nav.thrift, lastDug = 1, nil
  nav.reserve = charger.reserve(job)
  if nav.reserve > computer.maxEnergy() * 0.65 and not job.trip then addLog("Charger too far for this battery"); job.world, nav.reserve = nil, 0 end
  job.active = true; saveCheckpoint(); sound.taskStart()
  if job.trip then
    loadCharger() -- power was lost on the way to or from the charger
    local res = chargeTrip()
    if res == "stuck" or res == "abort" then
      if res == "abort" then clearCheckpoint() end
      sendTelem("IDLE", true); sound.alert(); ui.light(res == "stuck")
      ui.modal("JOB ABORTED", { res == "abort" and "Returned to Home." or "Autopilot found no way to the dock." }, { "OK" }, 10)
      return
    end
  end

  while job.activeIdx <= #job.queue do
    local task = job.queue[job.activeIdx]
    local res = runTask(task)
    if res == "paused" or res == "aborted" then
      addLog((res == "paused" and "Paused" or "Aborted") .. " -> Home")
      drawTelemetry(task, curPlan, curPassInfo, "TO HOME")
      if not goHome(task, curPlan) then res = "stuck" end
      saveCheckpoint()
    end
    if res == "done" then
      job.activeIdx = job.activeIdx + 1; job.passIdx = 1; job.laneIdx = 0; job.stepIdx = 0
      if job.activeIdx <= #job.queue and not goHome(task, curPlan) then res = "stuck" end
      saveCheckpoint()
    end
    if res == "paused" then
      nav.releaseRadar()
      local act = waitPausedModal()
      if act == "resume" then sound.taskStart()
      elseif act == "fresh" then nav.startHere(); job.atHome = true; job.active = true; saveCheckpoint(); sound.taskStart()
      else return end
    elseif res ~= "done" then
      nav.releaseRadar()
      if res ~= "stuck" then clearCheckpoint() end
      curPlan, curPassInfo = nil, nil; sendTelem("IDLE", true)
      if res == "stuck" then alarmModal("JOB ABORTED", { "Stopped on the way. Position is saved." }, { "OK" })
      else sound.alert(); ui.modal("JOB ABORTED", { "Returned to Home." }, { "OK" }, 4) end
      return
    end
  end

  local lastTask = job.queue[#job.queue]
  if lastTask.trashJunk and loot.mode == "pit" then loot.dropAll() end
  job.passIdx = math.max(2, job.passIdx)
  local home = goHome(lastTask, curPlan or tasks.buildScanPlan(lastTask, tools.getMaxAoe()))
  nav.releaseRadar()
  if home then
    junkAtDock(lastTask); nav.dumpToChest(junkSlots(lastTask)); loot.reset()
    if ui.batteryPct() < 50 and charger.ready(job) then chargeTrip(true) end -- it may have to wait long for the next job
    clearCheckpoint()
  end
  curPlan, curPassInfo = nil, nil; sendTelem("COMPLETE", true); sound.complete()
  local open = (job.leaks or 0) > 0 and "Water still runs in: " .. (miner.refused and "no blocks can be placed outside the area here." or "put " .. job.leaks .. " cobblestone in and START again.") or nil
  job.leaks = nil
  ui.modal("TASKS COMPLETE", { "Cleared: " .. nav.blocksDug, "Trips: " .. job.trips, open }, { "OK" }, open and 60 or 6)
  sendTelem("IDLE", true)
end

local KEEP_PATH = "/maxim/digger_keep.lua" -- what goes into the chest (loot.lua, keep.lua)
-- Which items go into the chest. Returns true when COMPLEX wants something.
local function showWhitelist()
  computer.freeMemory()
  local res = require("keep").screen(ui, sound, loot, function() return stateStore.save(KEEP_PATH, { types = loot.types, ids = loot.ids }) end, function() sendTelem("IDLE", false) end)
  package.loaded["keep"] = nil
  return res ~= nil
end

local function showToolsScreen()
  local sel = 1
  while true do
    ensureRemoteLoaded(true)
    local isPaired = remote and remote.isPaired()
    local actions = { isPaired and ("UNPAIR (" .. remote.baseName() .. ")") or "CONNECT TO COMPLEX", "RESCAN TOOLS", "SWAP TOOL", "ITEM WHITELIST", "DUMP TO CHEST", "CHARGER", "CHECK UPDATE" }
    local w, h = ui.size()
    ui.header("SYSTEM & LINK", string.format("BAT:%3d%%", ui.batteryPct()))
    ui.box(1, 2, w, h - 3, "HARDWARE")
    ui.text(3, 3, string.format("Inv:%s Geo:%s AoE:%dx%d", tools.hasController() and "OK" or "NO", nav.hasGeolyzer() and "OK" or "NO", tools.getMaxAoe(), tools.getMaxAoe()), false, w - 4)
    ui.text(3, 4, "Tool : " .. tools.statusText(), false, w - 4)
    ui.text(3, 5, "Link : " .. (remote and remote.statusLine() or (hasRadioHw() and ("ERR: " .. tostring(remoteErr or "INIT")) or "NO RADIO")), false, w - 4)
    ui.hline(1, 6, w, "ACTIONS")
    for i = 1, #actions do ui.menuRow(3, 6 + i, w - 4, actions[i], "", sel == i, w - 8) end
    ui.footer(charger.place() and "Charger: SAVED" or "Charger: NOT SET", "[Up/Dn]Nav [Ent]Run [Q]Back")

    local k = ui.waitKey(1.5); sendTelem("IDLE", false)
    if k == "remote_cmd" then return end
    if k == "media_added" then os.sleep(0.3); checkMediaUpdate(false)
    elseif k == "up" then sel = (sel - 2) % #actions + 1
    elseif k == "down" then sel = sel % #actions + 1
    elseif k == "q" or k == "back" then return
    elseif k == "enter" or k == "space" then
      sound.confirm()
      if sel == 1 then
        if not remote then
          sound.alert()
          if hasRadioHw() then
            ui.modal("LINK MODULE ERROR", { tostring(remoteErr or "Failed to load remote.lua"), "Re-run floppy deploy/update." }, { "OK" })
          else
            ui.modal("NO RADIO", { "Install Wireless or Linked Card." }, { "OK" })
          end
        elseif isPaired then
          if ui.modal("UNPAIR", { "Disconnect from " .. remote.baseName() .. "?" }, { "UNPAIR", "CANCEL" }) == 1 then remote.unpair() end
        else remote.runPairing() end
      elseif sel == 2 then tools.inspectEquipped(); tools.scanInventory()
      elseif sel == 3 then tools.swapAlternate(cfg.minToolDurability)
      elseif sel == 4 then if showWhitelist() then return end
      elseif sel == 5 then nav.dumpToChest()
      elseif sel == 6 then loadCharger(); charger.screen()
      elseif sel == 7 then checkMediaUpdate(true) end
    end
  end
end

local function showQueueScreen()
  local sel = 1
  while true do
    local w, h = ui.size()
    ui.header("QUEUE", "COUNT:" .. #job.queue)
    ui.box(1, 2, w, h - 3, "OPERATIONS")
    if #job.queue == 0 then ui.text(4, 5, "(Empty)", false, w - 6)
    else
      for i = 1, math.min(#job.queue, h - 7) do
        ui.menuRow(3, 2 + i, w - 4, string.format("%d. %s", i, tasks.formatSummary(job.queue[i])), "", sel == i, w - 8)
      end
    end
    ui.footer("Sequential from Home (0,0,0)", "[Ent]Run [X]Del [Q]Back")
    local k = ui.waitKey(1.5); sendTelem("IDLE", false)
    if k == "remote_cmd" then return end
    if k == "up" and #job.queue > 0 then sel = (sel - 2) % #job.queue + 1
    elseif k == "down" and #job.queue > 0 then sel = sel % #job.queue + 1
    elseif (k == "delete" or k == "x") and #job.queue > 0 then table.remove(job.queue, sel); sel = math.max(1, math.min(sel, #job.queue))
    elseif k == "enter" and #job.queue > 0 then
      job.activeIdx = 1; job.passIdx = 1; job.laneIdx = 0; job.stepIdx = 0; job.trips = 0; nav.blocksDug = 0
      runQueue("local"); return
    elseif k == "q" or k == "back" then return end
  end
end

local function cycle(list, cur, d)
  local idx = 1
  for i = 1, #list do if list[i] == cur then idx = i; break end end
  return list[(idx - 1 + d) % #list + 1]
end

local function mainMenu()
  local draft = tasks.newTask({ mode = "quarry", width = 16, length = 16, height = 6, startY = 0, vertical = "down", origin = "bot_left", aoeMode = "auto", stepY = 3 })
  local sel, btnSel = 1, 1
  local BUTTONS = { "START", "+QUEUE", "QUEUE", "WHITELIST", "SYSTEM" }

  local function adjust(fk, d)
    if (d == 1 or d == -1) and (fk == "width" or fk == "length" or fk == "height" or fk == "startY") then d = d * ui.step() end
    if fk == "mode" then draft.mode = (draft.mode == "room") and "quarry" or "room"; if draft.mode == "quarry" then draft.vertical = "down" end
    elseif fk == "width" then draft.width = math.max(1, math.min(128, draft.width + d))
    elseif fk == "length" then draft.length = math.max(1, math.min(128, draft.length + d))
    elseif fk == "height" then draft.height = math.max(1, math.min(128, draft.height + d))
    elseif fk == "vertical" then draft.vertical = (draft.vertical == "down") and "up" or "down"
    elseif fk == "startY" then draft.startY = math.max(-60, math.min(0, draft.startY + d))
    elseif fk == "origin" then draft.origin = cycle(tasks.ORIGINS, draft.origin, d)
    elseif fk == "aoe" then draft.aoeMode = cycle(AOE_MODES, draft.aoeMode, d)
    elseif fk == "trash" then draft.trashJunk = not draft.trashJunk end
  end

  while true do
    local rc = popRemoteCmd()
    if rc then
      if rc.cmd == "START_TASK" and type(rc.task) == "table" then
        addLog("Remote task"); job.queue = { tasks.newTask(rc.task) }
        job.activeIdx = 1; job.passIdx = 1; job.laneIdx = 0; job.stepIdx = 0; job.trips = 0; nav.blocksDug = 0
        runQueue(true)
      elseif rc.cmd == "QUEUE_TASK" and type(rc.task) == "table" then
        table.insert(job.queue, tasks.newTask(rc.task)); sendTelem("IDLE", true)
      elseif rc.cmd == "RUN_QUEUE" and #job.queue > 0 then
        job.activeIdx = 1; job.passIdx = 1; job.laneIdx = 0; job.stepIdx = 0; job.trips = 0; nav.blocksDug = 0
        runQueue(true)
      elseif rc.cmd == "DUMP" then nav.dumpToChest(); sendTelem("IDLE", true) end
    end

    local w, h = ui.size()
    local isRoom, det = (draft.mode == "room"), tools.getMaxAoe()
    local fields = {
      { key = "mode",   label = "Mode",       val = isRoom and "< ROOM >" or "< QUARRY >" },
      { key = "width",  label = "Fwd Len(X)", val = string.format("< %3d >", draft.width) },
      { key = "length", label = "Side W (Z)", val = string.format("< %3d >", draft.length) },
    }
    if isRoom then
      table.insert(fields, { key = "height",   label = "Height (Y)", val = string.format("< %3d >", draft.height) })
      table.insert(fields, { key = "vertical", label = "Direction",  val = draft.vertical == "down" and "< DOWN >" or "< UP >" })
    end
    table.insert(fields, { key = "startY", label = "Start Y",    val = string.format("< %3d >", draft.startY) })
    table.insert(fields, { key = "origin", label = "Origin",     val = "< " .. tasks.originLabel(draft.origin) .. " >" })
    table.insert(fields, { key = "aoe",    label = "Tool AoE",   val = (draft.aoeMode == "auto") and string.format("< AUTO (%dx%d) >", det, det) or ("< " .. string.upper(draft.aoeMode) .. " >") })
    table.insert(fields, { key = "trash",  label = "Keep Loot",  val = draft.trashJunk and (loot.isDefault() and "< ORES ONLY >" or "< WHITELIST >") or "< EVERYTHING >" })

    local actionRow = #fields + 1
    if sel > actionRow then sel = actionRow end
    ui.header("DIGGER", string.format("%sBAT:%3d%%", (remote and remote.linkTag()) or "", ui.batteryPct()))
    ui.box(1, 2, w, h - 3, "TASK CONFIG")
    for i = 1, #fields do ui.menuRow(3, 2 + i, w - 4, fields[i].label, fields[i].val, sel == i, 11) end

    local btnY = h - 3; ui.hline(1, btnY - 1, w)
    local bx = 3
    for i = 1, #BUTTONS do
      local txt = "[" .. ((BUTTONS[i] == "QUEUE") and ("Q:" .. #job.queue) or BUTTONS[i]) .. "]"
      ui.text(bx, btnY, txt, sel == actionRow and btnSel == i)
      bx = bx + #txt + 1
    end

    local b = tasks.computeBounds(draft)
    ui.footer(string.format("X:%d..%d Z:%d..%d | %s", b.minX, b.maxX, b.minZ, b.maxZ, tools.statusText()), fields[sel] and fields[sel].key == "trash" and "[Enter] ITEM WHITELIST" or "[Arrows]Edit [Shift]x10 [Ent]OK")
    sendTelem("IDLE", false)

    local k = ui.waitKey(2.0)
    if not k then guard() end
    if k == "media_added" then os.sleep(0.3); checkMediaUpdate(false)
    elseif k == "up" then sel = (sel - 2) % actionRow + 1
    elseif k == "down" then sel = sel % actionRow + 1
    elseif k == "left" then if sel == actionRow then btnSel = (btnSel - 2) % #BUTTONS + 1 else adjust(fields[sel].key, -1) end
    elseif k == "right" or k == "tab" then if sel == actionRow then btnSel = btnSel % #BUTTONS + 1 else adjust(fields[sel].key, 1) end
    elseif (k == "[" or k == "]") and sel < actionRow then
      local fk, d = fields[sel].key, (k == "[") and -8 or 8
      if fk == "width" or fk == "length" or fk == "height" then adjust(fk, d) elseif fk == "startY" then adjust(fk, (k == "[") and -3 or 3) end
    elseif k == "enter" or k == "space" then
      if sel < actionRow and fields[sel].key == "trash" then showWhitelist()
      elseif sel < actionRow then sel, btnSel = actionRow, 1
      else
        sound.confirm()
        if btnSel == 1 then
          job.queue = { tasks.newTask(draft) }
          job.activeIdx = 1; job.passIdx = 1; job.laneIdx = 0; job.stepIdx = 0; job.trips = 0; nav.blocksDug = 0
          runQueue("local")
        elseif btnSel == 2 then table.insert(job.queue, tasks.newTask(draft))
        elseif btnSel == 3 then showQueueScreen()
        elseif btnSel == 4 then showWhitelist()
        else showToolsScreen() end
      end
    elseif k == "q" then
      if ui.modal("EXIT", { "Return to OpenOS shell?" }, { "YES", "NO" }) == 1 then return end
    end
  end
end

local function main()
  local ok, err = ui.init()
  if not ok then io.stderr:write("UI init failed: " .. tostring(err) .. "\n"); return end
  sound.enabled = (cfg.soundEnabled ~= false)
  ui.keySound = sound.key
  ui.setBuildLabel(getLocalVersionLabel())
  tools.init(); tools.setMinDurability(cfg.minToolDurability); nav.init(cfg, tools)
  loot.init(cfg, tools, function(name) addLog("Kept unknown: " .. name); sound.note() end)
  loot.setKeep(stateStore.load(KEEP_PATH))
  nav.onPlace = loot.used
  chargerHooks = {
    log = addLog, save = saveCheckpoint, popCmd = popRemoteCmd, guard = guard,
    draw = function(st)
      local t = job.active and job.queue[job.activeIdx] or nil
      if t then drawTelemetry(t, curPlan, curPassInfo, st) else sendTelem(st, false) end
    end,
    avoid = function(x, z)
      local b = curPlan and curPlan.bounds
      return b ~= nil and tasks.inBoundsXZ(b, x, z) and not (x == 0 and z == 0)
    end,
  }
  if fs.exists("/maxim/places.txt") then loadCharger() end
  computer.freeMemory()
  ensureRemoteLoaded(false)
  checkMediaUpdate(false)
  sendTelem("BOOT", true)

  local saved = stateStore.load(cfg.statePath)
  if saved and saved.active and saved.queue and #saved.queue > 0 then
    local activeTask = saved.queue[saved.activeIdx or 1] or saved.queue[#saved.queue]
    local sp = saved.pose or { x = 0, y = 0, z = 0, dir = 0 }
    if saved.atHome then
      if ui.modal("RESUME TASK", { tasks.formatSummary(activeTask), string.format("At Home. P%d L%d", saved.passIdx or 1, (saved.laneIdx or 0) + 1) }, { "RESUME", "DISCARD" }, cfg.autoResumeSec) == 1 then
        job = saved; nav.setPose(0, 0, 0, sp.dir); nav.settle(sp.moving); job.atHome = nav.atHome(); charger.verifyPose(job, true); nav.blocksDug = job.blocksDug or 0; runQueue(false)
      else clearCheckpoint() end
    else
      local c = ui.modal("RESUME TASK", { tasks.formatSummary(activeTask), string.format("Pos X:%d Y:%d Z:%d P%d", sp.x, sp.y, sp.z, saved.passIdx or 1), "HERE=spot | HOME=dock" }, { "HERE", "HOME", "DISCARD" }, cfg.autoResumeSec)
      if c == 1 then job = saved; nav.setPose(sp.x, sp.y, sp.z, sp.dir); nav.settle(sp.moving); nav.setCompassYaw(saved.yaw); if not tools.eastSure then tools.eastWest, tools.eastSure = saved.east, saved.eastSure == true end; nav.compareWalls(tasks.computeBounds(activeTask), (activeTask.startY or 0) - 1, saved.top and saved.top + 1); charger.verifyPose(job); nav.blocksDug = job.blocksDug or 0; runQueue(false)
      elseif c == 2 then job = saved; nav.setPose(0, 0, 0, 0); job.atHome = true; charger.prepare(job, true); nav.blocksDug = job.blocksDug or 0; runQueue(false)
      else clearCheckpoint() end
    end
  end

  mainMenu()
  ui.setMessageHandler(nil); ui.cleanup()
end

local ok, err = xpcall(main, debug.traceback)
if not ok then
  pcall(ui.light, true); pcall(sound.alert)
  ui.setMessageHandler(nil); ui.cleanup()
  io.stderr:write("SYSTEM FAULT:\n" .. tostring(err) .. "\n")
end
return 0
