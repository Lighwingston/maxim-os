-- MAXIM-ELECTRONICS // DIGGER v6.1 (Low-RAM 384KB-safe entrypoint)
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

local ui = require("ui")
local sound = require("sound")
local cfg = require("config")
local stateStore = require("state")
local tools = require("tools")
computer.freeMemory()
local tasks = require("tasks")
local nav = require("nav")
computer.freeMemory()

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

local function sendTelem(st, force)
  if st then curStateLabel = st end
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

local function saveCheckpoint()
  job.pose = nav.getPose()
  job.blocksDug = nav.blocksDug
  stateStore.save(cfg.statePath, job)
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

  local totalSteps = (plan and (plan.laneCount * plan.stepCount)) or 1
  local doneSteps = (plan and (job.laneIdx * plan.stepCount + job.stepIdx)) or 0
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
  ui.footer(string.format("Y=%d | AoE:%s | Lanes:%d", passInfo and passInfo.walkY or nav.pos.y, aoeStr, plan and plan.laneCount or 0),
    "[P]Pause [Spc]Hold [H]Abort")
  sendTelem(curStateLabel, false)
end

local function navCtx(task)
  return { passIdx = job.passIdx, startY = task.startY or 0, vertical = task.vertical or "down" }
end

local function performHomeService(task, plan, reason)
  local savedPose = nav.getPose()
  local ctx = navCtx(task)
  addLog("Home: " .. reason)
  drawTelemetry(task, plan, nil, "TO HOME")
  if reason == "Low battery" then sound.lowBattery()
  elseif reason == "Tool low" then sound.alert()
  else sound.homeTrip() end

  nav.returnHome(plan, ctx)
  job.atHome = true; job.trips = job.trips + 1; saveCheckpoint()

  drawTelemetry(task, plan, nil, "DUMPING")
  local dumped, dumpSt = nav.dumpToChest()
  while dumpSt == "no_chest" and nav.usedSlots() > 0 do
    addLog("Chest missing!")
    drawTelemetry(task, plan, nil, "NO CHEST")
    sound.alert()
    if ui.modal("CHEST MISSING", { "No container on " .. string.upper(cfg.chestSide) .. " side.", "Place chest at Home, then RETRY." }, { "RETRY", "ABORT" }) == 2 then
      return "abort"
    end
    dumped, dumpSt = nav.dumpToChest()
  end
  addLog("Dumped " .. dumped .. " stacks")

  if ui.batteryPct() < cfg.fullEnergyPct and reason == "Low battery" then
    drawTelemetry(task, plan, nil, "CHARGING")
    addLog("Charging -> " .. cfg.fullEnergyPct .. "%")
    while ui.batteryPct() < cfg.fullEnergyPct do
      drawTelemetry(task, plan, nil, "CHARGING")
      local k = ui.waitKey(1.0)
      local rc = popRemoteCmd()
      if rc then if rc.cmd == "ABORT" then k = "h" elseif rc.cmd == "PAUSE" then k = "p" end end
      if k == "h" then return "abort" end
      if k == "p" then return "pause" end
    end
    addLog("Charged")
  end

  tools.scanInventory()
  if not tools.ensureHealthy(cfg.minToolDurability, plan.aoe) then
    addLog("Tool low/missing")
    drawTelemetry(task, plan, nil, "TOOL LOW")
    sound.alert()
    if ui.modal("TOOL ALERT", { "Tool critical or missing.", "Replace tool, then press RETRY." }, { "RETRY", "ABORT" }) == 2 then
      return "abort"
    end
    tools.inspectEquipped(); tools.scanInventory(); tools.ensureHealthy(cfg.minToolDurability, plan.aoe)
  end

  if nav.freeSlots() < cfg.minFreeSlots then
    drawTelemetry(task, plan, nil, "CHEST FULL")
    sound.alert()
    if ui.modal("CHEST FULL", { "Dump chest appears full.", "Empty chest, then press RETRY." }, { "RETRY", "ABORT" }) == 2 then
      return "abort"
    end
    nav.dumpToChest()
  end

  drawTelemetry(task, plan, nil, "RESUMING")
  job.atHome = false
  nav.goToWork(savedPose, plan, ctx)
  saveCheckpoint()
  return "ok"
end

local function enterHoldLoop(task, plan, passInfo)
  addLog("Hold"); saveCheckpoint(); drawTelemetry(task, plan, passInfo, "HOLD")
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

local function runTask(task)
  local plan = tasks.buildScanPlan(task, tools.getMaxAoe())
  curPlan = plan
  addLog(string.format("Area X:%d..%d Z:%d..%d %s%s", plan.bounds.minX, plan.bounds.maxX, plan.bounds.minZ, plan.bounds.maxZ,
    plan.aoe == 3 and "3x3" or "1x1", nav.hasGeolyzer() and " GEO" or ""))

  if nav.hasGeolyzer() and not nav.isCompassCalibrated() then nav.calibrateCompassByMove() end
  if not nav.hasGeolyzer() and job.passIdx == 1 and (task.startY or 0) >= -2 and task.vertical == "down" then
    if tools.hasKind("soft", cfg.minToolDurability) then tools.equipKind("soft", cfg.minToolDurability, plan.aoe) end
  end

  local lastDraw, lastDurDug = 0, nav.blocksDug

  while true do
    local passInfo = tasks.planPass(task, job.passIdx, plan.aoe)
    curPassInfo = passInfo
    if not passInfo then addLog("Task complete"); return "done" end

    local ctx = navCtx(task)
    local bedrockHits, passSteps, finalBedrockPass = 0, plan.laneCount * plan.stepCount, false
    local resumeLane, resumeStep = job.laneIdx, job.stepIdx
    local preGrid = nil

    if nav.hasGeolyzer() and nav.isCompassCalibrated() then
      drawTelemetry(task, plan, passInfo, "GEO SCAN")
      preGrid = nav.scanPassGrid(plan, passInfo)
      if preGrid and preGrid.complete then
        if preGrid.count == 0 then
          addLog("P" .. job.passIdx .. " empty -> skip")
          job.passIdx = job.passIdx + 1; job.laneIdx = 0; job.stepIdx = 0
          saveCheckpoint(); computer.freeMemory(); goto next_pass
        elseif preGrid.count <= 36 then
          addLog("P" .. job.passIdx .. " sparse (" .. preGrid.count .. ")")
          drawTelemetry(task, plan, passInfo, "SNIPING")
          job.atHome = false
          local cleared, geoB = nav.cleanPassLeftovers(plan, passInfo, function(m) addLog(m); drawTelemetry(task, plan, passInfo, "SNIPING") end, preGrid)
          if cleared > 0 then addLog("Sniped " .. cleared) end
          bedrockHits = bedrockHits + geoB
          if task.mode == "quarry" and bedrockHits >= math.max(2, math.floor(passSteps * 0.25)) then addLog("Bedrock reached"); return "done" end
          job.passIdx = job.passIdx + 1; job.laneIdx = 0; job.stepIdx = 0
          saveCheckpoint(); computer.freeMemory(); goto next_pass
        end
      end
    end

    local firstL, firstS = resumeLane, resumeStep
    if preGrid and preGrid.complete then
      local found = false
      for l = resumeLane, plan.laneCount - 1 do
        local s0 = (l == resumeLane) and resumeStep or 0
        local lDir = tasks.laneDir(plan, job.passIdx, l)
        for s = s0, plan.stepCount - 1 do
          local cx, cz = tasks.cellXZ(plan, job.passIdx, l, s)
          if nav.cellHasSolid(preGrid, plan, passInfo, cx, cz, s == 0, s == plan.stepCount - 1, lDir) then
            firstL, firstS, found = l, s, true; break
          end
        end
        if found then break end
      end
    end

    local startX, startZ = tasks.cellXZ(plan, job.passIdx, firstL, firstS)
    drawTelemetry(task, plan, passInfo, "MOVING")
    job.atHome = false
    local descendedAtStart = (nav.pos.y > passInfo.walkY)
    local okMove, errMove = nav.goToWork({ x = startX, y = passInfo.walkY, z = startZ }, plan, ctx)
    saveCheckpoint()

    if not okMove and errMove == "bedrock" then
      if task.mode == "quarry" and nav.pos.y > passInfo.walkY and nav.pos.y < (task.startY or 0) then
        passInfo.walkY = nav.pos.y; passInfo.yMin = nav.pos.y - 1; passInfo.yMax = nav.pos.y + 1
        finalBedrockPass = true
      else
        addLog("Bedrock at Y=" .. passInfo.walkY); return "done"
      end
    end

    if nav.hasGeolyzer() and (not preGrid or not preGrid.complete) and nav.isCompassCalibrated() then
      preGrid = nav.scanPassGrid(plan, passInfo)
      if preGrid and preGrid.complete and preGrid.count == 0 then
        job.passIdx = job.passIdx + 1; job.laneIdx = 0; job.stepIdx = 0
        saveCheckpoint(); computer.freeMemory(); goto next_pass
      end
    end

    local activeGrid = (preGrid and preGrid.complete) and preGrid or nil

    for l = firstL, plan.laneCount - 1 do
      local sStart = (l == firstL) and firstS or 0
      local sEnd = plan.stepCount - 1
      local laneDir = tasks.laneDir(plan, job.passIdx, l)

      if activeGrid then
        local tF, tL = nil, nil
        for s = sStart, sEnd do
          local cx, cz = tasks.cellXZ(plan, job.passIdx, l, s)
          if nav.cellHasSolid(activeGrid, plan, passInfo, cx, cz, s == 0, s == plan.stepCount - 1, laneDir) then
            if not tF then tF = s end
            tL = s
          end
        end
        if not tF then goto next_lane end
        sStart, sEnd = tF, tL
      end

      for s = sStart, sEnd do
        job.laneIdx, job.stepIdx = l, s
        local tx, tz = tasks.cellXZ(plan, job.passIdx, l, s)
        local isS, isE = (s == 0), (s == plan.stepCount - 1)
        local moveOpts = { preferAoe = plan.aoe, bounds = plan.bounds, allowHop = (task.mode == "quarry"), maxHopY = passInfo.yMax }

        if isS and l > firstL and plan.aoe == 3 and plan.stepCount >= 3 then
          local inX = (plan.axis == "x") and (tx + ((laneDir == 0) and 1 or -1)) or nav.pos.x
          local inZ = (plan.axis == "z") and (tz + ((laneDir == 1) and 1 or -1)) or nav.pos.z
          if nav.pos.x ~= inX or nav.pos.z ~= inZ then nav.moveToXZ(inX, inZ, true, moveOpts) end
          nav.moveToXZ((plan.axis == "x") and inX or tx, (plan.axis == "z") and inZ or tz, true, moveOpts)
        end

        local okXZ, errXZ = nav.moveToXZ(tx, tz, true, moveOpts)
        if not okXZ and errXZ == "bedrock" then bedrockHits = bedrockHits + 1 end

        if okXZ or (nav.pos.x == tx and nav.pos.z == tz) then
          local skipBack = (l == firstL and s == firstS and descendedAtStart and plan.stepCount > 1)
          local checkVert = ((s - sStart) % 3 == 0) or (s == sEnd) or (not nav.hasGeolyzer())
          local okC, errC = nav.cleanStep(plan, passInfo, laneDir, isS, isE, skipBack, checkVert, activeGrid)
          if not okC and errC == "bedrock" then bedrockHits = bedrockHits + 1 end
        end

        if (s % 8) == 7 then saveCheckpoint() end
        local now = computer.uptime()
        if (now - lastDraw) >= 1.0 then drawTelemetry(task, plan, passInfo, "DIGGING"); lastDraw = now end

        local key = ui.waitKey(0)
        local rc = popRemoteCmd()
        if rc then
          if rc.cmd == "HOLD" then key = "space"
          elseif rc.cmd == "PAUSE" then key = "p"
          elseif rc.cmd == "ABORT" then key = "h"
          elseif rc.cmd == "SERVICE" then
            saveCheckpoint()
            local resS = performHomeService(task, plan, "Remote dump")
            if resS == "abort" then return "aborted" end
            if resS == "pause" then return "paused" end
            lastDraw = 0
          end
        end

        if key == "space" then key = enterHoldLoop(task, plan, passInfo) end
        if key == "p" then
          addLog("Paused -> Home"); drawTelemetry(task, plan, passInfo, "TO HOME")
          nav.returnHome(plan, navCtx(task)); job.atHome = true; saveCheckpoint(); sendTelem("PAUSED", true)
          return "paused"
        elseif key == "h" then
          addLog("Aborted -> Home"); drawTelemetry(task, plan, passInfo, "ABORTING")
          nav.returnHome(plan, navCtx(task)); job.atHome = true; sendTelem("IDLE", true)
          return "aborted"
        end

        if task.trashJunk and nav.freeSlots() <= cfg.minFreeSlots then nav.dropJunk() end

        local needReason = nil
        if ui.batteryPct() <= cfg.lowEnergyPct then needReason = "Low battery"
        elseif nav.freeSlots() <= cfg.minFreeSlots then needReason = "Inventory full"
        elseif (nav.blocksDug - lastDurDug) >= 27 then
          lastDurDug = nav.blocksDug
          if not tools.ensureHealthy(cfg.minToolDurability, plan.aoe) then needReason = "Tool low" end
        end

        if needReason then
          saveCheckpoint()
          local res = performHomeService(task, plan, needReason)
          if res == "abort" then return "aborted" end
          if res == "pause" then return "paused" end
          lastDraw = 0
        end
      end

      saveCheckpoint()
      ::next_lane::
    end

    preGrid, activeGrid = nil, nil; computer.freeMemory()

    if nav.hasGeolyzer() then
      drawTelemetry(task, plan, passInfo, "GEO RADAR")
      local cleared, geoB = nav.cleanPassLeftovers(plan, passInfo, function(m) addLog(m); drawTelemetry(task, plan, passInfo, "CLEANUP") end)
      if cleared > 0 then addLog("Cleaned " .. cleared) end
      bedrockHits = bedrockHits + geoB
    end

    if finalBedrockPass or (task.mode == "quarry" and bedrockHits >= math.max(2, math.floor(passSteps * 0.25))) then
      addLog("Bedrock reached"); return "done"
    end

    job.passIdx = job.passIdx + 1; job.laneIdx = 0; job.stepIdx = 0
    saveCheckpoint(); computer.freeMemory(); os.sleep(0)
    ::next_pass::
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
  if isFresh then nav.setPose(0, 0, 0, 0); job.atHome = true end
  job.active = true; saveCheckpoint(); sound.taskStart()

  while job.activeIdx <= #job.queue do
    local res = runTask(job.queue[job.activeIdx])
    if res == "done" then
      job.activeIdx = job.activeIdx + 1; job.passIdx = 1; job.laneIdx = 0; job.stepIdx = 0; saveCheckpoint()
    elseif res == "paused" then
      nav.releaseRadar()
      local act = waitPausedModal()
      if act == "resume" then sound.taskStart()
      elseif act == "fresh" then nav.setPose(0, 0, 0, 0); job.atHome = true; job.active = true; saveCheckpoint(); sound.taskStart()
      else return end
    else
      nav.releaseRadar(); clearCheckpoint(); curPlan, curPassInfo = nil, nil; sendTelem("IDLE", true); sound.alert()
      ui.modal("JOB ABORTED", { "Returned to Home." }, { "OK" }, 4)
      return
    end
  end

  nav.releaseRadar()
  local lastTask = job.queue[#job.queue]
  nav.returnHome(tasks.buildScanPlan(lastTask, tools.getMaxAoe()), { passIdx = math.max(2, job.passIdx), startY = lastTask.startY or 0, vertical = lastTask.vertical or "down" })
  nav.dumpToChest(); clearCheckpoint(); curPlan, curPassInfo = nil, nil; sendTelem("COMPLETE", true); sound.complete()
  ui.modal("TASKS COMPLETE", { "Cleared: " .. nav.blocksDug, "Trips: " .. job.trips }, { "OK" }, 6)
  sendTelem("IDLE", true)
end

local function showToolsScreen()
  local sel = 1
  while true do
    ensureRemoteLoaded(true)
    local isPaired = remote and remote.isPaired()
    local actions = { isPaired and ("UNPAIR (" .. remote.baseName() .. ")") or "CONNECT TO COMPLEX", "RESCAN TOOLS", "SWAP TOOL", "DUMP TO CHEST", "CHECK UPDATE", "BACK" }
    local w, h = ui.size()
    ui.header("SYSTEM & LINK", string.format("BAT:%3d%%", ui.batteryPct()))
    ui.box(1, 2, w, h - 3, "HARDWARE")
    ui.text(3, 3, string.format("Inv:%s Geo:%s AoE:%dx%d", tools.hasController() and "OK" or "NO", nav.hasGeolyzer() and "OK" or "NO", tools.getMaxAoe(), tools.getMaxAoe()), false, w - 4)
    ui.text(3, 4, "Tool : " .. tools.statusText(), false, w - 4)
    ui.text(3, 5, "Link : " .. (remote and remote.statusLine() or (hasRadioHw() and ("ERR: " .. tostring(remoteErr or "INIT")) or "NO RADIO")), false, w - 4)
    ui.hline(1, 6, w, "ACTIONS")
    for i = 1, #actions do ui.menuRow(3, 6 + i, w - 4, actions[i], "", sel == i, w - 8) end
    ui.footer("Shift+Dig 1x1 active on edges", "[Up/Dn]Nav [Ent]Run [Q]Back")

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
      elseif sel == 5 then checkMediaUpdate(true)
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
      runQueue(true); return
    elseif k == "q" or k == "back" then return end
  end
end

local function cycle(list, cur, d)
  local idx = 1
  for i = 1, #list do if list[i] == cur then idx = i; break end end
  return list[(idx - 1 + d) % #list + 1]
end

local function mainMenu()
  local draft = tasks.newTask({ mode = "quarry", width = 16, length = 16, height = 6, startY = 0, vertical = "down", origin = "bot_left", aoeMode = "auto", stepY = 3, trashJunk = false })
  local sel, btnSel = 1, 1
  local BUTTONS = { "START", "+QUEUE", "QUEUE", "SYSTEM" }

  local function adjust(fk, d)
    if fk == "mode" then draft.mode = (draft.mode == "room") and "quarry" or "room"; if draft.mode == "quarry" then draft.vertical = "down" end
    elseif fk == "width" then draft.width = math.max(1, math.min(64, draft.width + d))
    elseif fk == "length" then draft.length = math.max(1, math.min(64, draft.length + d))
    elseif fk == "height" then draft.height = math.max(1, math.min(64, draft.height + d))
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
      { key = "width",  label = "Fwd Len(X)", val = string.format("< %2d >", draft.width) },
      { key = "length", label = "Side W (Z)", val = string.format("< %2d >", draft.length) },
    }
    if isRoom then
      table.insert(fields, { key = "height",   label = "Height (Y)", val = string.format("< %2d >", draft.height) })
      table.insert(fields, { key = "vertical", label = "Direction",  val = draft.vertical == "down" and "< DOWN >" or "< UP >" })
    end
    table.insert(fields, { key = "startY", label = "Start Y",    val = string.format("< %3d >", draft.startY) })
    table.insert(fields, { key = "origin", label = "Origin",     val = "< " .. tasks.originLabel(draft.origin) .. " >" })
    table.insert(fields, { key = "aoe",    label = "Tool AoE",   val = (draft.aoeMode == "auto") and string.format("< AUTO (%dx%d) >", det, det) or ("< " .. string.upper(draft.aoeMode) .. " >") })
    table.insert(fields, { key = "trash",  label = "Trash Junk", val = draft.trashJunk and "< ON >" or "< OFF >" })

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

    local b = tasks.buildScanPlan(draft, det).bounds
    ui.footer(string.format("X:%d..%d Z:%d..%d | %s", b.minX, b.maxX, b.minZ, b.maxZ, tools.statusText()), "[Arrows]Edit [Ent]OK [Q]Quit")
    sendTelem("IDLE", false)

    local k = ui.waitKey(2.0)
    if k == "media_added" then os.sleep(0.3); checkMediaUpdate(false)
    elseif k == "up" then sel = (sel - 2) % actionRow + 1
    elseif k == "down" then sel = sel % actionRow + 1
    elseif k == "left" then if sel == actionRow then btnSel = (btnSel - 2) % #BUTTONS + 1 else adjust(fields[sel].key, -1) end
    elseif k == "right" or k == "tab" then if sel == actionRow then btnSel = btnSel % #BUTTONS + 1 else adjust(fields[sel].key, 1) end
    elseif (k == "[" or k == "]") and sel < actionRow then
      local fk, d = fields[sel].key, (k == "[") and -4 or 4
      if fk == "width" or fk == "length" or fk == "height" then adjust(fk, d) elseif fk == "startY" then adjust(fk, (k == "[") and -3 or 3) end
    elseif k == "enter" or k == "space" then
      if sel < actionRow then sel, btnSel = actionRow, 1
      else
        sound.confirm()
        if btnSel == 1 then
          job.queue = { tasks.newTask(draft) }
          job.activeIdx = 1; job.passIdx = 1; job.laneIdx = 0; job.stepIdx = 0; job.trips = 0; nav.blocksDug = 0
          runQueue(true)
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
  ui.setBuildLabel(getLocalVersionLabel())
  tools.init(); nav.init(cfg, tools); computer.freeMemory()
  ensureRemoteLoaded(false)
  checkMediaUpdate(false)
  sendTelem("BOOT", true)

  local saved = stateStore.load(cfg.statePath)
  if saved and saved.active and saved.queue and #saved.queue > 0 then
    local activeTask = saved.queue[saved.activeIdx or 1]
    local sp = saved.pose or { x = 0, y = 0, z = 0, dir = 0 }
    if saved.atHome then
      if ui.modal("RESUME TASK", { tasks.formatSummary(activeTask), string.format("At Home. P%d L%d", saved.passIdx or 1, (saved.laneIdx or 0) + 1) }, { "RESUME", "DISCARD" }, cfg.autoResumeSec) == 1 then
        job = saved; nav.setPose(0, 0, 0, 0); nav.blocksDug = job.blocksDug or 0; runQueue(false)
      else clearCheckpoint() end
    else
      local c = ui.modal("RESUME TASK", { tasks.formatSummary(activeTask), string.format("Pos X:%d Y:%d Z:%d P%d", sp.x, sp.y, sp.z, saved.passIdx or 1), "HERE=spot | HOME=dock" }, { "HERE", "HOME", "DISCARD" }, cfg.autoResumeSec)
      if c == 1 then job = saved; nav.setPose(sp.x, sp.y, sp.z, sp.dir); nav.blocksDug = job.blocksDug or 0; runQueue(false)
      elseif c == 2 then job = saved; nav.setPose(0, 0, 0, 0); job.atHome = true; nav.blocksDug = job.blocksDug or 0; runQueue(false)
      else clearCheckpoint() end
    end
  end

  mainMenu()
  ui.setMessageHandler(nil); ui.cleanup()
end

local ok, err = xpcall(main, debug.traceback)
if not ok then
  ui.setMessageHandler(nil); ui.cleanup()
  io.stderr:write("SYSTEM FAULT:\n" .. tostring(err) .. "\n")
end
