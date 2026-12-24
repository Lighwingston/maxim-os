-- MAXIM-ELECTRONICS // DIGGER v7.0 (Low-RAM 384KB-safe entrypoint)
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

-- Updaters older than 0.5.0 do not know these files: take them from the update floppy that is still inserted.
for _, name in ipairs({ "loot", "charger", "autopilot" }) do
  local dst = "/maxim/" .. name .. ".lua"
  if not fs.exists(dst) and fs.mounts then
    for _, path in fs.mounts() do
      local src = path .. dst
      if path:sub(1, 5) == "/mnt/" and fs.exists(src) and fs.copy(src, dst) then break end
    end
    if not fs.exists(dst) then
      io.stderr:write("Missing " .. dst .. ": insert the update floppy and run its deploy.lua\n")
      return
    end
  end
end

local ui = require("ui")
local sound = require("sound")
local cfg = require("config")
local stateStore = require("state")
local tools = require("tools")
computer.freeMemory()
local tasks = require("tasks")
local nav = require("nav")
local loot = require("loot")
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

-- Light and alarm follow the state: yellow = normal, red = low charge or an error.
-- Low charge also beeps like an alarm clock: every 3 s on a job, every 20 s in the menu, silent while charging.
local RED = { STUCK = true, ["NO CHEST"] = true, ["CHEST FULL"] = true, ["TOOL LOW"] = true, ["NO POWER"] = true, ["NO ROUTE"] = true }
local lastDug = nil -- blocks dug at the last low battery
local lowUntil, lastAlarm = nil, 0 -- lowUntil = battery % that ends the low charge alarm
local function alarm()
  if not lowUntil or curStateLabel == "CHARGING" then return end
  local now = computer.uptime()
  if now - lastAlarm >= (job.active and 3 or 20) then lastAlarm = now; sound.lowBattery() end
end
local function mood()
  local pct = ui.batteryPct()
  if pct <= (cfg.lowEnergyPct or 18) then lowUntil = lowUntil or pct + 15
  elseif lowUntil and pct >= lowUntil then lowUntil = nil end
  ui.light(lowUntil ~= nil or RED[curStateLabel])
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
  job.pose = nav.getPose()
  job.blocksDug = nav.blocksDug
  job.yaw = nav.compassYaw()
  job.moveCost = nav.moveCost
  stateStore.save(cfg.statePath, job)
end

nav.onPose = function(x, y, z, dir)
  if job.active then
    mood() -- before the position is written: the robot must not wait between the two
    stateStore.logPose(cfg.statePath, x, y, z, dir)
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
  return { passIdx = job.passIdx, startY = task.startY or 0, vertical = task.vertical or "down", baseY = job.baseY }
end

-- Error dialog: red light, alarm until somebody answers
local function alarmModal(title, lines, buttons, countdown)
  sound.alert(); ui.light(true)
  return ui.modal(title, lines, buttons, countdown, { danger = true, every = sound.alert })
end

-- Walk to the dock; never pretend to be there. Blocked paths are retried and reported instead of dumping in the pit.
local function goHome(task, plan)
  while not nav.returnHome(plan, navCtx(task)) do
    addLog(string.format("Way home blocked %d,%d,%d", nav.pos.x, nav.pos.y, nav.pos.z))
    drawTelemetry(task, plan, nil, "STUCK")
    saveCheckpoint()
    if alarmModal("RETURN BLOCKED", { string.format("At X:%d Y:%d Z:%d", nav.pos.x, nav.pos.y, nav.pos.z), "Clear the way, or install a Hover Upgrade." }, { "RETRY", "STOP HERE" }, 20) == 2 then
      return false
    end
  end
  job.atHome = true
  return true
end

-- Remote charger trip from the dock. Returns "ok" or a stop code.
local function chargeTrip()
  local yaw = nav.compassYaw()
  nav.releaseRadar() -- RAM for the route planner
  local res = charger.trip(job)
  nav.setCompassYaw(yaw)
  nav.reserve = charger.reserve(job)
  if res ~= "noroute" then return res end
  curStateLabel = "NO ROUTE"
  if alarmModal("NO ROUTE TO CHARGER", { "The robot is back at the dock.", "Clear a way, or charge it here." }, { "RETRY", "ABORT" }, 60) == 2 then return "abort" end
  return ui.batteryPct() < cfg.fullEnergyPct and chargeTrip() or "ok"
end

local function performHomeService(task, plan, passInfo, reason)
  local savedPose = nav.getPose()
  if task.trashJunk then loot.dropJunk(true) end -- the chest gets useful items only
  addLog("Home: " .. reason)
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
  local dumped, dumpSt = nav.dumpToChest(task.trashJunk and loot.fillerSlot or nil)
  while dumpSt == "no_chest" and nav.usedSlots() > tools.slotCount() + (loot.fillerSlot and 1 or 0) do
    addLog("Chest missing!")
    drawTelemetry(task, plan, passInfo, "NO CHEST")
    if alarmModal("CHEST MISSING", { "No container on " .. string.upper(cfg.chestSide) .. " side.", "Place chest at Home, then RETRY." }, { "RETRY", "ABORT" }) == 2 then
      return "abort"
    end
    dumped, dumpSt = nav.dumpToChest(task.trashJunk and loot.fillerSlot or nil)
  end
  loot.reset()
  addLog("Dumped " .. dumped .. " stacks"); sound.arrived()

  -- Top up on every visit (saves whole trips). Only a low battery waits for a charger that is not working.
  local lastE, topUp = computer.energy(), true
  if reason == "Low battery" and not charger.ready(job) and fs.exists("/maxim/places.txt") then -- the dock could not be located at the start: try again
    loadCharger(); charger.prepare(job, false); nav.reserve = charger.reserve(job)
  end
  if (reason == "Low battery" or ui.batteryPct() < 60) and charger.ready(job) then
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
    addLog(worn and "Excavator worn out" or "Tool low/missing")
    drawTelemetry(task, plan, passInfo, "TOOL LOW")
    if alarmModal("TOOL ALERT", { worn and "The excavator/shovel is worn out." or "Tool critical or missing.", "Replace tool, then press RETRY." }, { "RETRY", "ABORT" }) == 2 then
      return "abort"
    end
    tools.inspectEquipped(); tools.scanInventory(); tools.ensureHealthy(cfg.minToolDurability, plan.aoe)
  end

  tools.worn = nil
  if nav.freeSlots() < cfg.minFreeSlots then
    drawTelemetry(task, plan, passInfo, "CHEST FULL")
    if alarmModal("CHEST FULL", { "Dump chest appears full.", "Empty chest, then press RETRY." }, { "RETRY", "ABORT" }) == 2 then
      return "abort"
    end
    nav.dumpToChest()
  end

  if lowUntil then sound.charged() else sound.back() end
  lowUntil = nil
  drawTelemetry(task, plan, passInfo, "RESUMING")
  job.atHome = false
  local ok, err = nav.goToWork(savedPose, plan, passInfo, navCtx(task), false, false)
  if not ok then addLog("Back to work: " .. tostring(err)) end
  nav.face(savedPose.dir)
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
  end
end

local warnedBlind = false
local STOP = { abort = "aborted", pause = "paused", stuck = "stuck" }
local FAR, REACH = 130, 9 -- next blocks more than 13 moves away: look what is left below within 9 blocks first

local function runTask(task)
  local det = tools.getMaxAoe()
  local isQuarry, up = task.mode == "quarry", task.vertical == "up"
  local ctx = navCtx(task)
  local plan, passInfo = nil, nil
  local lastDraw, lastDurDug, stepCnt = 0, nav.blocksDug, 0
  local eyes = nil

  local function service(reason)
    saveCheckpoint()
    local res = performHomeService(task, plan, passInfo, reason)
    if eyes then eyes = nav.eyes() or eyes end -- the scanner module is loaded anew after a trip to the charger
    lastDraw = 0
    return res
  end

  -- Inventory / battery / tool check: "ok" or a stop code
  -- tx, ty, tz: where the robot wants to go next, so it leaves early enough for the way home from there
  local function checkService(tx, ty, tz)
    local free = nav.freeSlots()
    if task.trashJunk and free <= math.max(3, cfg.minFreeSlots) then
      if loot.dropJunk(false) < 4 then loot.dropJunk(true) end -- full stacks first: most room per throw
      free = nav.freeSlots()
    end
    if nav.needsLowEnergyReturn(tx, ty, tz) then return service("Low battery") end
    if free <= math.max(3, cfg.minFreeSlots) then return service("Inventory full") end
    if tools.worn then return service("Tool low") end
    if nav.blocksDug - lastDurDug >= 90 then
      lastDurDug = nav.blocksDug
      if not tools.ensureHealthy(cfg.minToolDurability, plan.aoe) then return service("Tool low") end
    end
    return "ok"
  end

  -- Everything that is not digging, throttled: polling keys costs a tick, so it runs every 3rd step (~2.5 s)
  local function housekeeping()
    stepCnt = stepCnt + 1
    if stepCnt % 8 == 0 then saveCheckpoint() end
    local now = computer.uptime()
    if now - lastDraw >= 5 then drawTelemetry(task, plan, passInfo, "DIGGING"); lastDraw = now end
    if stepCnt % 3 == 0 then
      local key = ui.waitKey(0)
      local rc = popRemoteCmd()
      if rc then
        if rc.cmd == "HOLD" then key = "space"
        elseif rc.cmd == "PAUSE" then key = "p"
        elseif rc.cmd == "ABORT" then key = "h"
        elseif rc.cmd == "SERVICE" then
          local r = service("Remote dump")
          if r ~= "ok" then return r end
        end
      end
      if key == "space" then key = enterHoldLoop(task, plan, passInfo) end
      if key == "p" or key == "h" then return key == "p" and "pause" or "abort" end
    end
    return checkService()
  end

  if nav.hasGeolyzer() and not nav.isCompassCalibrated() then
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

  nav.onLearn = function(info, kind)
    sound.learned()
    addLog((info.name:match(":(.+)$") or info.name) .. " -> " .. (kind == "soft" and "SHOVEL" or kind == "stone" and "HAMMER" or "one by one"))
  end

  local ahead = {} -- layer number -> map
  while true do
    -- Fresh layer: cheapest serpentine from here. Interrupted layer: the very same serpentine (saved key).
    local fresh = job.laneIdx == 0 and job.stepIdx == 0
    local known = fresh and ahead[job.passIdx] or nil -- this layer was already seen while flying over it
    plan = tasks.buildScanPlan(task, det, nav.pos.x, nav.pos.z, nav.dir, (not fresh or known) and job.planKey or nil)
    job.planKey = plan.key
    passInfo = tasks.planPass(task, job.passIdx, plan.aoe)
    curPlan, curPassInfo = plan, passInfo
    if not passInfo then addLog("Task complete"); return "done" end
    if fresh then
      addLog(string.format("P%d Y%d %d lanes%s", job.passIdx, passInfo.walkY, plan.laneCount, nav.eyes() and " GEO" or nav.hasGeolyzer() and "" or " BLIND"))
      sound.note()
    end
    passInfo.deep = isQuarry -- a quarry may dig below the current layer while travelling
    ctx.passIdx, ctx.baseY, job.baseY = job.passIdx + ((task.shift or 0) > 0 and 1 or 0), nil, nil -- (> 1: free way above this layer)
    nav.setPass(plan, passInfo, up)
    local final, stop = false, nil
    local big = math.max(plan.bounds.maxX - plan.bounds.minX, plan.bounds.maxZ - plan.bounds.minZ) > 31
    local partial = false -- some lane could not be finished: look at the layer again after the cleanup

    -- Bedrock in the walking row: walk one row higher for the rest of the layer and make it the last one.
    -- At most one row above the layer: that level is already open, so 3x3 swings down finish the bumpy floor.
    local topY = passInfo.yMax + 1
    local function walkAt(y)
      if not isQuarry or y > topY or not nav.moveToY(y) then return false end
      passInfo.walkY, passInfo.yMin, passInfo.yMax = y, y - 1, y + 1
      nav.setPass(plan, passInfo, up, true)
      final = true
      return true
    end
    local function raise() return walkAt(passInfo.walkY + 1) end

    eyes = nav.eyes()
    if not eyes and job.mapped then job.laneIdx, job.stepIdx = 0, 0 end -- blind now: the lanes were not dug in order
    job.mapped = eyes ~= nil

    -- Dig one run: from cell (run.x, run.z) run.n moves in direction run.dir. Returns a stop code or nil.
    local function digRun(run)
      local dir, wide, s0, s1 = run.dir, run.wide, 0, run.n
      local sdx, sdz = dir == 0 and 1 or dir == 2 and -1 or 0, dir == 1 and 1 or dir == 3 and -1 or 0
      local tx, tz = run.x, run.z
      local ok, err = true, nil
      stop = checkService(tx, passInfo.walkY, tz)
      if stop ~= "ok" then return STOP[stop] end
      if nav.pos.y ~= passInfo.walkY or nav.atHome() then
        drawTelemetry(task, plan, passInfo, "MOVING")
        job.atHome = false
        ok, err = nav.goToWork({ x = tx, y = passInfo.walkY, z = tz }, plan, passInfo, ctx, fresh, wide)
        fresh = false
        if not ok and err == "hard" and not up then -- an unbreakable block under the entry: go down a bit further along the lane
          for s = 2, math.min(s1, 8), 2 do
            local ex, ez = tx + sdx * s, tz + sdz * s
            if nav.moveToY(math.min((task.startY or 0) - 1, passInfo.walkY + 3))
              and nav.goToWork({ x = ex, y = passInfo.walkY, z = ez }, plan, passInfo, ctx, true, wide) then
              ok = nav.goTo(tx, passInfo.walkY, tz)
              if not ok and nav.goTo(ex, passInfo.walkY, ez) then ok, s0, partial = true, s, true end
              if ok then break end
            end
          end
        end
        if not ok and err == "bedrock" and isQuarry then
          -- Hit bedrock while going down: whatever is above it is the last layer
          if not walkAt(math.max(nav.pos.y, passInfo.walkY)) then return "bottom" end
          ok, err = nav.moveToXZ(tx, tz, plan.axis)
          if ok and nav.pos.y ~= passInfo.walkY then ok = nav.moveToY(passInfo.walkY) or walkAt(nav.pos.y) end
        end
      else
        -- Along the finished lane first, then dig sideways into the new one; the other way round if the lane is not free
        local alongX = plan.axis == "x"
        local legs = { alongX, not alongX }
        if run.map and eyes.laneBlocked(run.map, alongX and tx or tz) then legs = { not alongX, alongX } end
        for l = 1, 2 do
          local onX = legs[l]
          if ok and onX == alongX then
            ok, err = nav.moveToXZ(onX and tx or nav.pos.x, onX and nav.pos.z or tz)
            if ok then ok, err = nav.moveToY(passInfo.walkY) end
            if err == "bedrock" and walkAt(math.max(nav.pos.y, passInfo.walkY + 1)) then ok = true end
          end
          while ok and onX ~= alongX and (onX and nav.pos.x ~= tx or not onX and nav.pos.z ~= tz) do
            local d = onX and (tx > nav.pos.x and 0 or 2) or not onX and (tz > nav.pos.z and 1 or 3)
            if not wide then nav.face(d); nav.work(d, false, passInfo, false) end
            local left = onX and math.abs(tx - nav.pos.x) or math.abs(tz - nav.pos.z)
            ok, err = nav.advance(d, wide, passInfo, left == 1, wide)
            if not ok and err == "bedrock" and raise() then ok = true end
            if not ok and err == "hard" then ok = nav.goTo(tx, passInfo.walkY, tz) end -- walk around it
          end
        end
      end
      if not ok and err == "hover_limit" then -- a deep cave: cross it low, climb behind it
        if nav.moveToXZ(tx, tz) or nav.moveToXZ(tx, tz, "z") then ok = nav.moveToY(passInfo.walkY) end
        if not ok and nav.pos.x == tx and nav.pos.z == tz then -- even the start of the lane hangs over the cave
          local n, there = nav.cross(dir, s1 - s0, passInfo.walkY)
          if there then ok, s0 = true, s0 + n end
        end
      end
      if not ok then
        addLog("Lane " .. run.i .. ": " .. tostring(err))
        partial = true
      end
      if run.step then job.stepIdx = run.step + s0 end
      stop = checkService()
      if stop ~= "ok" then return STOP[stop] end
      if not ok then
        if run.map then eyes.checkRun(run.map, run, true) end -- not again; the cleanup tries what is left
        return
      end

      local ahead = nav.work(dir, wide, passInfo, s0 == s1)
      local s, crossed = s0, false
      while s < s1 do
        if ahead == "bedrock" and not raise() then break end
        local n = 1
        if ahead == "hard" then
          -- Unbreakable but not bedrock (warded, too hard): climb over it, the lane goes on behind it
          n, partial = 2, true
          if s + 2 > s1 or not nav.hop(dir) then break end
          ok, ahead = true, nav.work(dir, wide, passInfo, s + 2 == s1)
        else
          ok, ahead = nav.advance(dir, wide, passInfo, s + 1 == s1)
          if not ok and ahead == "hover_limit" then
            n, ok = nav.cross(dir, s1 - s, passInfo.walkY)
            crossed = true
            if ok then ahead = nav.work(dir, wide, passInfo, s + n == s1) end
          end
        end
        if ok then
          s = s + n
          if run.step then job.stepIdx = run.step + s end
          if run.map then eyes.passed(run.map, run, (sdx ~= 0 and nav.pos.x or nav.pos.z) - sdx - sdz) end
          stop = housekeeping()
          if stop ~= "ok" then return STOP[stop] end
          if not run.map and nav.eyes() then return "eyes" end
          if nav.pos.x ~= tx + sdx * s or nav.pos.z ~= tz + sdz * s or nav.pos.y ~= passInfo.walkY then
            partial = true; break -- could not get back into this lane after a home trip
          end
        elseif ahead ~= "bedrock" and ahead ~= "hard" then
          addLog("Blocked: " .. tostring(ahead)); partial = true; break
        end
      end
      if run.map then
        local here = sdx ~= 0 and nav.pos.x or nav.pos.z
        -- In a big area the last look at the layer does not reach everything: there every run is checked when it is done
        local clean = s == s1 and not partial and not crossed and s0 == 0 and not big
        eyes.checkRun(run.map, run, true, clean, s < s1 and partial and not final and here or nil, not final)
      end
      -- Finish this run before turning into the next one: lane ends and the area's edges stay clean
      if not final and nav.leftCount() > 0 then
        local p = nav.getPose()
        local _, st = nav.cleanLeftovers(wide, nil, housekeeping, 1)
        if st ~= "ok" then return STOP[st] end
        if not run.map then nav.goTo(p.x, p.y, p.z) end
      end
    end

    -- Fly to a place from where more of the layer can be seen. Returns a stop code or nil.
    local function scout(map, run)
      -- Right above the place but far too high (at the dock of a deep pit): go down there first
      if nav.pos.x == run.x and nav.pos.z == run.z and math.abs(nav.pos.y - passInfo.walkY) <= 3 then eyes.giveUp(map, run) return end
      stop = checkService(run.x, passInfo.walkY, run.z)
      if stop ~= "ok" then return STOP[stop] end
      drawTelemetry(task, plan, passInfo, "SCOUTING"); lastDraw = computer.uptime()
      job.atHome = false
      if not nav.goToWork({ x = run.x, y = passInfo.walkY, z = run.z }, plan, passInfo, ctx, false, false)
        and (nav.pos.x ~= run.x or nav.pos.z ~= run.z or map.noWay) then eyes.giveUp(map, run)
      elseif nav.pos.y ~= passInfo.walkY then map.noWay = true end
      fresh = false
      stop = housekeeping()
      if stop ~= "ok" then return STOP[stop] end
    end

    -- With eyes: nearest blocks first, and everything around and below before leaving for a distant place.
    -- depth = how many layers below the current one this is, box = the part of that layer to dig
    local function digMapped(map, box, depth)
      local y = passInfo.walkY
      local lookedAt = nil
      while true do
        if passInfo.walkY ~= y then map.yMin, map.yMax, y = passInfo.yMin, passInfo.yMax, passInfo.walkY end -- raised over bedrock
        eyes.look(map, box)
        stop = checkService() -- looking around costs energy too
        if stop ~= "ok" then return STOP[stop] end
        if depth == 0 then nav.map = map end
        local run = eyes.nextRun(map, box)
        local here = math.floor(nav.pos.x / 8) .. ":" .. math.floor(nav.pos.z / 8)
        if (not run or run.cost > FAR) and not up and not final and depth < (cfg.hasHoverUpgrade and 8 or 2) and here ~= lookedAt
          and not nav.atHome() and nav.pos.y <= y + 1 then
          lookedAt = here
          local sub = tasks.planPass(task, job.passIdx + depth + 1, plan.aoe)
          if sub then
            local along, across = nav.pos.x, nav.pos.z
            if plan.axis == "z" then along, across = across, along end
            local near = { u0 = along - REACH, u1 = along + REACH, v0 = across - REACH, v1 = across + REACH }
            local below = ahead[job.passIdx + depth + 1] or eyes.newMap(plan, sub.yMin, sub.yMax)
            eyes.look(below, near)
            local fill = eyes.fill(below, near)
            if fill > 0 and fill < 0.4 then -- a mound, not the ground
              local base, baseTop = passInfo, topY
              sub.deep = isQuarry
              passInfo, curPassInfo, topY = sub, sub, sub.yMax + 1
              ctx.baseY = ctx.baseY or base.walkY
              job.baseY = ctx.baseY
              nav.setPass(plan, sub, up)
              local r = digMapped(below, near, depth + 1)
              passInfo, curPassInfo, topY, final = base, base, baseTop, false
              if depth == 0 then ctx.baseY, job.baseY = nil, nil end
              nav.setPass(plan, base, up)
              nav.moveToY(base.walkY) -- back up first: next to the pile there may be solid ground
              if r and r ~= "bottom" then return r end
              run = eyes.nextRun(map, box)
            end
          end
        end
        if not run and not eyes.again(map) then return end
        if not run then os.sleep(0) -- failed runs are back: choose again
        elseif run.look then
          local r = scout(map, run)
          if r then return r end
        elseif run.cost < 40 + run.i * 3 and run.n > 6 or not eyes.checkRun(map, run) then -- a long run right here was just looked at
          run.map = map
          if depth == 0 then -- progress = the lanes that are really finished, plus the current one if it is next in line
            local seg = plan.segments[run.i]
            job.laneIdx, job.stepIdx = eyes.firstOpen(map) - 1, 0
            if job.laneIdx == run.i - 1 and run.dir == seg.dir then run.step = math.abs(run.x - seg.x1) + math.abs(run.z - seg.z1) end
          end
          local before = partial
          partial = false
          local r = digRun(run)
          if r then return r end
          if partial then eyes.fail(map, run) end
          partial = partial or before
        end
      end
    end

    if not eyes then
      for sg = job.laneIdx, plan.segCount - 1 do
        local seg = plan.segments[sg + 1]
        local s0 = (sg == job.laneIdx) and job.stepIdx or 0
        local x, z, dir = tasks.segCellXZ(plan, sg, s0)
        job.laneIdx, job.stepIdx = sg, s0
        local r = digRun({ x = x, z = z, dir = dir, n = seg.steps - 1 - s0, wide = seg.wide, i = sg + 1, step = s0 })
        if r == "bottom" then addLog("Bedrock reached"); return "done" end
        if r and r ~= "eyes" then return r end
        eyes = nav.eyes() -- the first dug block shows the scanner its direction: use the map from here on
        if eyes then job.mapped = true; break end
      end
    end
    ahead[job.passIdx], nav.map = nil, nil
    local map = eyes and (known or eyes.newMap(plan, passInfo.yMin, passInfo.yMax))
    local again, shift = false, 0
    if map then
      local first = not task.shift and not up and passInfo.aoe3 and job.laneIdx == 0
      if first then map.high = map.high or { {}, {} } end
      eyes.look(map)
      -- The ground may start lower than the dock. The layers begin at its real top, so that the robot stands in the
      -- middle of the wall instead of in front of the air above it. Decided once, in the first layer with ground; a big
      -- area is looked at completely for that.
      if first and map.count > 0 then
        local most = isQuarry and 2 or math.min(2, passInfo.yMin - passInfo.taskYMin)
        while map.unseen > 0 and eyes.emptyRows(map, most) > 0 do
          local r = scout(map, eyes.nextRun(map, nil, true))
          if r then return r end
          eyes.look(map)
        end
        shift = eyes.emptyRows(map, most)
        if shift > 0 then
          addLog("Ground starts " .. shift .. " lower")
          again = true
        elseif eyes.isGround(map) then task.shift = 0 end -- (only air so far: decide in the next layer)
      end
      if not again then map.high = nil end
    end
    if map and not again then
      if map.unseen > 0 and map.count < map.seen * 0.35 and not next(ahead) then -- wide and mostly air: look at the next layers on the same flight
        map = eyes.newMap(plan, passInfo.yMin, passInfo.yMax)
        map.ahead = {}
        for i = 1, 3 do
          local p = tasks.planPass(task, job.passIdx + i, plan.aoe)
          if p then
            local m = eyes.newMap(plan, p.yMin, p.yMax)
            if not task.shift and not up then m.high = { {}, {} } end
            map.ahead[i], ahead[job.passIdx + i] = m, m
          end
        end
        eyes.look(map)
      end
      -- just a few blocks and all of them in sight: the cleanup takes them one by one
      if not (map.unseen == 0 and map.count <= math.min(24, map.seen / 4) and eyes.checkLayer(map)) then
        local r = digMapped(map, nil, 0)
        if r == "bottom" then addLog("Bedrock reached"); return "done" end
        if r then return r end
      end
    end
    fresh = false

    if again then -- take the few blocks above the ground, then start over with the lower layers
      local lift = passInfo.yMax - shift + 1
      passInfo.yMin = lift
      nav.setPass(plan, passInfo, up)
      eyes.markHigh(map, shift)
      if nav.leftCount() > 0 then
        job.atHome = false
        local _, st = nav.cleanLeftovers(false, nil, housekeeping, 1)
        if st ~= "ok" then return STOP[st] end
      end
      -- Plan all layers again from the real top of the ground (only now: after a power cut in between it is decided again)
      task.shift = math.floor(task.startY or 0) - lift
      job.passIdx, ahead = 1, {}
    else

    -- Leftovers (other material, cave edges). The bumpy bedrock floor is best effort: 3+ blocks per swing only.
    -- Every layer is scanned once more when its lanes are done, so nothing is taken for granted.
    for _ = 1, 3 do
      if not final and map then
        for _ = 1, 3 do
          local _, low = eyes.checkLayer(map)
          if not low then break end
          stop = checkService()
          if stop ~= "ok" then return STOP[stop] end
        end
      end
      if nav.leftCount() == 0 then break end
      drawTelemetry(task, plan, passInfo, "CLEANUP")
      if nav.atHome() then nav.moveToY(passInfo.walkY) end
      job.atHome = false
      local n, st = nav.cleanLeftovers(plan.aoe == 3 and passInfo.aoe3, addLog, housekeeping, final and 3 or 1)
      if st ~= "ok" then return STOP[st] end
      if n > 0 then addLog("Cleaned " .. n) end
      if final or (n == 0 and not partial) then break end
    end

    if final then addLog("Bedrock reached"); return "done" end
    job.passIdx = job.passIdx + 1; job.laneIdx = 0; job.stepIdx = 0
    end
    saveCheckpoint(); computer.freeMemory(); os.sleep(0)
  end
end

local function waitPausedModal()
  sendTelem("PAUSED", true)
  local w, h = ui.size()
  local bw, bh = math.min(w - 4, 44), 8
  local bx, by = math.floor((w - bw) / 2) + 1, math.floor((h - bh) / 2) + 1
  local sel = 1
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
  end
end

local function runQueue(isFresh)
  if #job.queue == 0 then return end
  if isFresh then for _, t in ipairs(job.queue) do t.shift = nil end end -- new place, new ground
  if isFresh then nav.setPose(0, 0, 0, 0); job.atHome = true; charger.prepare(job, isFresh == "local") end
  nav.moveCost = job.moveCost or nav.moveCost
  nav.thrift, lastDug = 1, nil
  nav.reserve = charger.reserve(job)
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
      elseif act == "fresh" then nav.setPose(0, 0, 0, 0); job.atHome = true; job.active = true; saveCheckpoint(); sound.taskStart()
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
  if lastTask.trashJunk then loot.dropJunk(true) end
  job.passIdx = math.max(2, job.passIdx)
  local home = goHome(lastTask, curPlan or tasks.buildScanPlan(lastTask, tools.getMaxAoe()))
  nav.releaseRadar()
  if home then nav.dumpToChest(lastTask.trashJunk and loot.fillerSlot or nil); loot.reset(); clearCheckpoint() end
  curPlan, curPassInfo = nil, nil; sendTelem("COMPLETE", true); sound.complete()
  ui.modal("TASKS COMPLETE", { "Cleared: " .. nav.blocksDug, "Trips: " .. job.trips }, { "OK" }, 6)
  sendTelem("IDLE", true)
end

local function showToolsScreen()
  local sel = 1
  while true do
    ensureRemoteLoaded(true)
    local isPaired = remote and remote.isPaired()
    local actions = { isPaired and ("UNPAIR (" .. remote.baseName() .. ")") or "CONNECT TO COMPLEX", "RESCAN TOOLS", "SWAP TOOL", "DUMP TO CHEST", "CHARGER", "CHECK UPDATE", "BACK" }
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
      elseif sel == 4 then nav.dumpToChest()
      elseif sel == 5 then loadCharger(); charger.screen()
      elseif sel == 6 then checkMediaUpdate(true)
      else return end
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
  local BUTTONS = { "START", "+QUEUE", "QUEUE", "SYSTEM" }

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
    table.insert(fields, { key = "trash",  label = "Keep Loot",  val = draft.trashJunk and "< ORES ONLY >" or "< EVERYTHING >" })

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
      bx = bx + #txt + 2
    end

    local b = tasks.computeBounds(draft)
    ui.footer(string.format("X:%d..%d Z:%d..%d | %s", b.minX, b.maxX, b.minZ, b.maxZ, tools.statusText()), "[Arrows]Edit [Shift]x10 [Ent]OK")
    sendTelem("IDLE", false)

    local k = ui.waitKey(2.0)
    if k == "media_added" then os.sleep(0.3); checkMediaUpdate(false)
    elseif k == "up" then sel = (sel - 2) % actionRow + 1
    elseif k == "down" then sel = sel % actionRow + 1
    elseif k == "left" then if sel == actionRow then btnSel = (btnSel - 2) % #BUTTONS + 1 else adjust(fields[sel].key, -1) end
    elseif k == "right" or k == "tab" then if sel == actionRow then btnSel = btnSel % #BUTTONS + 1 else adjust(fields[sel].key, 1) end
    elseif (k == "[" or k == "]") and sel < actionRow then
      local fk, d = fields[sel].key, (k == "[") and -8 or 8
      if fk == "width" or fk == "length" or fk == "height" then adjust(fk, d) elseif fk == "startY" then adjust(fk, (k == "[") and -3 or 3) end
    elseif k == "enter" or k == "space" then
      if sel < actionRow then sel, btnSel = actionRow, 1
      else
        sound.confirm()
        if btnSel == 1 then
          job.queue = { tasks.newTask(draft) }
          job.activeIdx = 1; job.passIdx = 1; job.laneIdx = 0; job.stepIdx = 0; job.trips = 0; nav.blocksDug = 0
          runQueue("local")
        elseif btnSel == 2 then table.insert(job.queue, tasks.newTask(draft))
        elseif btnSel == 3 then showQueueScreen()
        elseif btnSel == 4 then showToolsScreen() end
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
  tools.init(); nav.init(cfg, tools)
  loot.init(cfg, tools, function(name) addLog("Kept unknown: " .. name); sound.note() end)
  chargerHooks = {
    log = addLog, save = saveCheckpoint, popCmd = popRemoteCmd,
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
        job = saved; nav.setPose(0, 0, 0, sp.dir); charger.verifyPose(job, true); nav.blocksDug = job.blocksDug or 0; runQueue(false)
      else clearCheckpoint() end
    else
      local c = ui.modal("RESUME TASK", { tasks.formatSummary(activeTask), string.format("Pos X:%d Y:%d Z:%d P%d", sp.x, sp.y, sp.z, saved.passIdx or 1), "HERE=spot | HOME=dock" }, { "HERE", "HOME", "DISCARD" }, cfg.autoResumeSec)
      if c == 1 then job = saved; nav.setPose(sp.x, sp.y, sp.z, sp.dir); nav.setCompassYaw(saved.yaw); charger.verifyPose(job); nav.blocksDug = job.blocksDug or 0; runQueue(false)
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
