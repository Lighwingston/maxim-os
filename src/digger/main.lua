-- MAXIM-ELECTRONICS // DIGGER
-- 3x3 AoE & 1x1 excavation controller with strict task-area tracking & resume.

do
  local fs = require("filesystem")
  if fs.exists("/tmp/.maxim_shell") then
    fs.remove("/tmp/.maxim_shell")
    return
  end
end

package.path = "/maxim/?.lua;" .. package.path

local computer = require("computer")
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

local function getLocalVersionLabel()
  local ok, v = pcall(dofile, "/maxim/version.lua")
  return (ok and type(v) == "table" and v.label) or "BUILD ?"
end

local function checkMediaUpdate(showNoUpdateModal)
  computer.freeMemory()
  local ok, upd = pcall(require, "updater")
  if not ok or not upd then return false end
  local updated = upd.promptIfAvailable(ui, sound)
  if not updated and showNoUpdateModal then
    ui.modal("SYSTEM UPDATE", {
      "Current : " .. upd.localVersion().label,
      "No newer update found on media.",
    }, { "OK" })
  end
  package.loaded["updater"] = nil
  computer.freeMemory()
  return updated
end

local APP_NAME = "DIGGER"
local AOE_MODES = { "auto", "3x3", "1x1" }

local logs = {}
local function addLog(msg)
  local sec = math.floor(computer.uptime())
  local m = math.floor(sec / 60) % 60
  local s = sec % 60
  table.insert(logs, string.format("%02d:%02d %s", m, s, tostring(msg)))
  if #logs > 6 then
    table.remove(logs, 1)
  end
end

local job = {
  queue = {},
  activeIdx = 1,
  passIdx = 1,
  laneIdx = 0,
  stepIdx = 0,
  trips = 0,
  blocksDug = 0,
  active = false,
  atHome = true,
}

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

local function drawTelemetry(task, plan, passInfo, stateLabel)
  local w, h = ui.size()
  ui.header(string.format("RUN [%d/%d]", job.activeIdx, #job.queue), string.format("BAT:%3d%%", ui.batteryPct()))
  ui.box(1, 2, w, h - 3, "EXCAVATION TELEMETRY")

  local totalSteps = (plan and (plan.laneCount * plan.stepCount)) or 1
  local doneSteps = (plan and (job.laneIdx * plan.stepCount + job.stepIdx)) or 0
  local ratio = (totalSteps > 0) and (doneSteps / totalSteps) or 0

  ui.text(3, 3, "Task : " .. tasks.formatSummary(task), false, w - 4)
  ui.text(3, 4, string.format("Pos  : X:%-3d Z:%-3d Y:%-3d Dir:%s",
    nav.pos.x, nav.pos.z, nav.pos.y, nav.dirName()), false, w - 4)

  ui.text(3, 5, "Pass : ", false)
  local barW = math.max(10, w - 26)
  ui.progressBar(10, 5, barW, ratio)
  ui.text(10 + barW + 8, 5, string.format("P%d", job.passIdx), false, 6)

  ui.text(3, 6, string.format("Dug  : %-6d Trips:%-3d Free:%2d",
    nav.blocksDug, job.trips, nav.freeSlots()), false, w - 4)
  ui.text(3, 7, string.format("Tool : %-11s St:%s",
    tools.statusText(), stateLabel or "DIGGING"), false, w - 4)

  ui.hline(1, 8, w, "LOG")
  local maxLogRows = h - 11
  local startIdx = math.max(1, #logs - maxLogRows + 1)
  local row = 9
  for i = startIdx, #logs do
    if row <= h - 2 then
      ui.dimText(3, row, "> " .. logs[i], w - 4)
      row = row + 1
    end
  end

  local aoeStr = (plan and plan.aoe == 3) and "3x3" or "1x1"
  ui.footer(
    string.format("Y=%d | AoE:%s | Lanes:%d", passInfo and passInfo.walkY or nav.pos.y, aoeStr, plan and plan.laneCount or 0),
    "[P]Pause [Spc]Hold [H]Abort"
  )
end

local function navCtx(task)
  return {
    passIdx = job.passIdx,
    startY = task.startY or 0,
    vertical = task.vertical or "down",
  }
end

local function performHomeService(task, plan, reason)
  local savedPose = nav.getPose()
  local ctx = navCtx(task)
  addLog("Home: " .. reason)
  drawTelemetry(task, plan, nil, "TO HOME")
  if reason == "Low battery" then
    sound.lowBattery()
  elseif reason == "Tool low" then
    sound.alert()
  else
    sound.homeTrip()
  end

  nav.returnHome(plan, ctx)
  job.atHome = true
  job.trips = job.trips + 1
  saveCheckpoint()

  drawTelemetry(task, plan, nil, "DUMPING")
  local dumped = nav.dumpToChest()
  addLog("Dumped " .. dumped .. " stacks")

  if ui.batteryPct() < cfg.fullEnergyPct and reason == "Low battery" then
    drawTelemetry(task, plan, nil, "CHARGING")
    addLog("Charging -> " .. cfg.fullEnergyPct .. "%")
    while ui.batteryPct() < cfg.fullEnergyPct do
      drawTelemetry(task, plan, nil, "CHARGING")
      local k = ui.waitKey(1.0)
      if k == "h" then return "abort" end
      if k == "p" then return "pause" end
    end
    addLog("Charged")
  end

  tools.scanInventory()
  if not tools.ensureHealthy(cfg.minToolDurability, plan.aoe) then
    addLog("Tool low/missing")
    sound.alert()
    local choice = ui.modal("TOOL ALERT", {
      "Tool durability critical or missing.",
      "Replace tool in robot, then press RETRY.",
    }, { "RETRY", "ABORT" })
    if choice == 2 then return "abort" end
    tools.inspectEquipped()
    tools.scanInventory()
    tools.ensureHealthy(cfg.minToolDurability, plan.aoe)
  end

  if nav.freeSlots() < cfg.minFreeSlots then
    sound.alert()
    local choice = ui.modal("CHEST FULL", {
      "Dump chest appears full.",
      "Empty chest, then press RETRY.",
    }, { "RETRY", "ABORT" })
    if choice == 2 then return "abort" end
    nav.dumpToChest()
  end

  drawTelemetry(task, plan, nil, "RESUMING")
  job.atHome = false
  nav.goToWork(savedPose, plan, ctx)
  saveCheckpoint()
  return "ok"
end

local function runTask(task)
  local detectedAoe = tools.getMaxAoe()
  local plan = tasks.buildScanPlan(task, detectedAoe)

  addLog(string.format("Area X:%d..%d Z:%d..%d %s%s",
    plan.bounds.minX, plan.bounds.maxX, plan.bounds.minZ, plan.bounds.maxZ,
    plan.aoe == 3 and "3x3" or "1x1", nav.hasGeolyzer() and " GEO" or ""))

  -- Calibrate Geolyzer 3D compass up-front (0-move 4-side match, or 1-step open-air probe)
  if nav.hasGeolyzer() and not nav.isCompassCalibrated() then
    nav.calibrateCompassByMove()
  end

  -- Without Geolyzer, pre-equip Excavator for surface topsoil (Y >= -2);
  -- with Geolyzer, smartDig analyzes every block directly before swinging!
  if not nav.hasGeolyzer() and job.passIdx == 1 and (task.startY or 0) >= -2 and task.vertical == "down" then
    if tools.hasKind("soft", cfg.minToolDurability) then
      tools.equipKind("soft", cfg.minToolDurability, plan.aoe)
    end
  end

  local lastDraw = 0
  local lastDurCheckDug = nav.blocksDug

  while true do
    local passInfo = tasks.planPass(task, job.passIdx, plan.aoe)
    if not passInfo then
      addLog("Task complete")
      return "done"
    end

    local ctx = navCtx(task)
    local bedrockHits = 0
    local passSteps = plan.laneCount * plan.stepCount
    local finalBedrockPass = false

    -- Capture resume indices BEFORE the loop so start-of-pass checks are accurate
    local resumeLane = job.laneIdx
    local resumeStep = job.stepIdx

    -- PRE-PASS 3D GEOLYZER RADAR (flat integer grid, ~6 KB RAM!):
    -- 1) Empty pass (count == 0) -> skip instantly (0 moves!)
    -- 2) Sparse pass (count <= 36) -> skip snake, snipe 3x3 wall centers directly!
    -- 3) Partial/full pass -> trim empty lanes & leading/trailing air cells!
    local preGrid = nil
    if nav.hasGeolyzer() and nav.isCompassCalibrated() then
      drawTelemetry(task, plan, passInfo, "GEO SCAN")
      preGrid = nav.scanPassGrid(plan, passInfo)
      if preGrid and preGrid.complete then
        if preGrid.count == 0 then
          addLog("P" .. job.passIdx .. " empty -> skip")
          job.passIdx = job.passIdx + 1
          job.laneIdx = 0
          job.stepIdx = 0
          saveCheckpoint()
          computer.freeMemory()
          goto next_pass
        elseif preGrid.count <= 36 then
          addLog("P" .. job.passIdx .. " sparse (" .. preGrid.count .. ") -> snipe")
          drawTelemetry(task, plan, passInfo, "SNIPING")
          job.atHome = false
          local cleared, geoBedrock = nav.cleanPassLeftovers(plan, passInfo, function(msg)
            addLog(msg)
            drawTelemetry(task, plan, passInfo, "SNIPING")
          end, preGrid)
          if cleared > 0 then
            addLog("Sniped " .. cleared .. " blocks")
          end
          bedrockHits = bedrockHits + geoBedrock
          if task.mode == "quarry" and bedrockHits >= math.max(2, math.floor(passSteps * 0.25)) then
            addLog("Bedrock floor reached")
            return "done"
          end
          job.passIdx = job.passIdx + 1
          job.laneIdx = 0
          job.stepIdx = 0
          saveCheckpoint()
          computer.freeMemory()
          goto next_pass
        end
      end
    end

    -- Find first active (non-empty) cell in the pass so we don't fly to an empty start corner
    local firstActiveLane, firstActiveStep = resumeLane, resumeStep
    if preGrid and preGrid.complete then
      local foundFirst = false
      for l = resumeLane, plan.laneCount - 1 do
        local s0 = (l == resumeLane) and resumeStep or 0
        local lDir = tasks.laneDir(plan, job.passIdx, l)
        for s = s0, plan.stepCount - 1 do
          local cx, cz = tasks.cellXZ(plan, job.passIdx, l, s)
          if nav.cellHasSolid(preGrid, plan, passInfo, cx, cz, s == 0, s == plan.stepCount - 1, lDir) then
            firstActiveLane, firstActiveStep = l, s
            foundFirst = true
            break
          end
        end
        if foundFirst then break end
      end
    end

    -- Drive cleanly from current pose (Home or previous pass end) to exact first solid cell
    local startX, startZ = tasks.cellXZ(plan, job.passIdx, firstActiveLane, firstActiveStep)
    drawTelemetry(task, plan, passInfo, "MOVING")
    job.atHome = false
    local descendedAtStart = (nav.pos.y > passInfo.walkY)
    local okMove, errMove = nav.goToWork({ x = startX, y = passInfo.walkY, z = startZ }, plan, ctx)
    saveCheckpoint()

    if not okMove then
      if errMove == "bedrock" then
        if task.mode == "quarry" and nav.pos.y > passInfo.walkY and nav.pos.y < (task.startY or 0) then
          addLog("Bedrock near Y=" .. passInfo.walkY .. " -> final sweep at Y=" .. nav.pos.y)
          passInfo.walkY = nav.pos.y
          passInfo.yMin = nav.pos.y - 1
          passInfo.yMax = nav.pos.y + 1
          finalBedrockPass = true
        else
          addLog("Bedrock at Y=" .. passInfo.walkY)
          return "done"
        end
      end
    end

    -- If compass just calibrated during goToWork (or pass was out of range from Home), scan now!
    if nav.hasGeolyzer() and (not preGrid or not preGrid.complete) and nav.isCompassCalibrated() then
      preGrid = nav.scanPassGrid(plan, passInfo)
      if preGrid and preGrid.complete and preGrid.count == 0 then
        addLog("P" .. job.passIdx .. " empty -> skip")
        job.passIdx = job.passIdx + 1
        job.laneIdx = 0
        job.stepIdx = 0
        saveCheckpoint()
        computer.freeMemory()
        goto next_pass
      end
    end

    local activeGrid = (preGrid and preGrid.complete) and preGrid or nil

    for l = firstActiveLane, plan.laneCount - 1 do
      local sStart = (l == firstActiveLane) and firstActiveStep or 0
      local sEnd = plan.stepCount - 1
      local laneDir = tasks.laneDir(plan, job.passIdx, l)

      -- Trim empty leading/trailing cells (or skip entire empty lane!) using pre-pass 3D radar grid
      if activeGrid then
        local trimFirst, trimLast = nil, nil
        for s = sStart, sEnd do
          local cx, cz = tasks.cellXZ(plan, job.passIdx, l, s)
          if nav.cellHasSolid(activeGrid, plan, passInfo, cx, cz, s == 0, s == plan.stepCount - 1, laneDir) then
            if not trimFirst then trimFirst = s end
            trimLast = s
          end
        end
        if not trimFirst then
          goto next_lane
        end
        sStart = trimFirst
        sEnd = trimLast
      end

      for s = sStart, sEnd do
        job.laneIdx = l
        job.stepIdx = s

        local tx, tz = tasks.cellXZ(plan, job.passIdx, l, s)
        local isLaneStart = (s == 0)
        local isLaneEnd = (s == plan.stepCount - 1)

        local moveOpts = {
          preferAoe = plan.aoe,
          allowHop = (task.mode == "quarry"),
          maxHopY = passInfo.yMax,
        }

        -- Preserve the next lane's end-cap anchor (3x3 corner pillar!) when transitioning
        -- onto a new lane at stepMin/stepMax: step 1 block inward before crossing lanes!
        if isLaneStart and l > firstActiveLane and plan.aoe == 3 and plan.stepCount >= 3 then
          local inX = (plan.axis == "x") and (tx + ((laneDir == 0) and 1 or -1)) or nav.pos.x
          local inZ = (plan.axis == "z") and (tz + ((laneDir == 1) and 1 or -1)) or nav.pos.z
          if nav.pos.x ~= inX or nav.pos.z ~= inZ then
            nav.moveToXZ(inX, inZ, true, moveOpts)
          end
          local crossX = (plan.axis == "x") and inX or tx
          local crossZ = (plan.axis == "z") and inZ or tz
          nav.moveToXZ(crossX, crossZ, true, moveOpts)
        end

        local okXZ, errXZ = nav.moveToXZ(tx, tz, true, moveOpts)
        if not okXZ and errXZ == "bedrock" then
          bedrockHits = bedrockHits + 1
        end

        if okXZ or (nav.pos.x == tx and nav.pos.z == tz) then
          local skipFirstBack = (l == firstActiveLane and s == firstActiveStep and descendedAtStart and plan.stepCount > 1)
          local checkVert = ((s - sStart) % 3 == 0) or (s == sEnd) or (not nav.hasGeolyzer())
          local okClean, errClean = nav.cleanStep(plan, passInfo, laneDir, isLaneStart, isLaneEnd, skipFirstBack, checkVert, activeGrid)
          if not okClean and errClean == "bedrock" then
            bedrockHits = bedrockHits + 1
          end
        end

        -- Periodic checkpoint every 16 steps (reduces disk I/O stutter)
        if (s % 16) == 15 then
          saveCheckpoint()
        end

        -- Throttled 1 Hz telemetry redraw
        local now = computer.uptime()
        if (now - lastDraw) >= 1.0 then
          drawTelemetry(task, plan, passInfo, "DIGGING")
          lastDraw = now
        end

        local key = ui.waitKey(0)
        if key == "space" then
          addLog("Hold")
          saveCheckpoint()
          drawTelemetry(task, plan, passInfo, "HOLD")
          while true do
            local hk = ui.waitKey(0.5)
            if hk == "space" or hk == "enter" then break end
            if hk == "p" then key = "p"; break end
            if hk == "h" then key = "h"; break end
          end
        end
        if key == "p" then
          addLog("Paused -> Home")
          nav.returnHome(plan, navCtx(task))
          job.atHome = true
          saveCheckpoint()
          return "paused"
        elseif key == "h" then
          addLog("Aborted -> Home")
          nav.returnHome(plan, navCtx(task))
          job.atHome = true
          return "aborted"
        end

        if task.trashJunk and nav.freeSlots() <= cfg.minFreeSlots then
          nav.dropJunk()
        end

        local needReason = nil
        if ui.batteryPct() <= cfg.lowEnergyPct then
          needReason = "Low battery"
        elseif nav.freeSlots() <= cfg.minFreeSlots then
          needReason = "Inventory full"
        elseif (nav.blocksDug - lastDurCheckDug) >= 27 then
          lastDurCheckDug = nav.blocksDug
          if not tools.ensureHealthy(cfg.minToolDurability, plan.aoe) then
            needReason = "Tool low"
          end
        end

        if needReason then
          saveCheckpoint()
          local res = performHomeService(task, plan, needReason)
          if res == "abort" then return "aborted" end
          if res == "pause" then return "paused" end
          lastDraw = 0
        end
      end

      -- Save checkpoint at end of each active lane
      saveCheckpoint()
      ::next_lane::
    end

    -- Release pass grid before end-of-pass verification & next pass to keep 512KB RAM clean
    preGrid = nil
    activeGrid = nil
    computer.freeMemory()

    -- 3D Geolyzer Area Radar: scan the entire pass volume and snipe ANY remaining blocks!
    if nav.hasGeolyzer() then
      drawTelemetry(task, plan, passInfo, "GEO RADAR")
      local cleared, geoBedrock = nav.cleanPassLeftovers(plan, passInfo, function(msg)
        addLog(msg)
        drawTelemetry(task, plan, passInfo, "CLEANUP")
      end)
      if cleared > 0 then
        addLog("Radar cleaned " .. cleared .. " blocks")
      end
      bedrockHits = bedrockHits + geoBedrock
    end

    if finalBedrockPass or (task.mode == "quarry" and bedrockHits >= math.max(2, math.floor(passSteps * 0.25))) then
      addLog("Bedrock floor reached")
      return "done"
    end

    job.passIdx = job.passIdx + 1
    job.laneIdx = 0
    job.stepIdx = 0
    saveCheckpoint()
    computer.freeMemory()
    os.sleep(0)
    ::next_pass::
  end
end

local function runQueue(isFreshStart)
  if #job.queue == 0 then return end
  if isFreshStart then
    -- Brand-new job always anchors Home at (0,0,0,0)
    nav.setPose(0, 0, 0, 0)
    job.atHome = true
  end
  job.active = true
  saveCheckpoint()
  sound.taskStart()

  while job.activeIdx <= #job.queue do
    local task = job.queue[job.activeIdx]
    local res = runTask(task)
    if res == "done" then
      job.activeIdx = job.activeIdx + 1
      job.passIdx = 1
      job.laneIdx = 0
      job.stepIdx = 0
      saveCheckpoint()
    elseif res == "paused" then
      nav.releaseRadar()
      ui.modal("JOB PAUSED", {
        "Robot parked at Home (0,0,0).",
        "Area & stop point saved to disk.",
      }, { "OK" })
      return
    else
      nav.releaseRadar()
      clearCheckpoint()
      sound.alert()
      ui.modal("JOB ABORTED", {
        "Excavation aborted.",
        "Robot returned to Home.",
      }, { "OK" })
      return
    end
  end

  nav.releaseRadar()
  local lastTask = job.queue[#job.queue]
  local lastPlan = tasks.buildScanPlan(lastTask, tools.getMaxAoe())
  nav.returnHome(lastPlan, { passIdx = math.max(2, job.passIdx), startY = lastTask.startY or 0, vertical = lastTask.vertical or "down" })
  nav.dumpToChest()
  clearCheckpoint()
  sound.complete()
  ui.modal("TASKS COMPLETE", {
    "Blocks cleared: " .. nav.blocksDug,
    "Home trips: " .. job.trips,
  }, { "OK" })
end

local function showToolsScreen()
  local sel = 1
  local actions = { "RESCAN TOOLS", "SWAP HAMMER/SHOVEL", "DUMP TO CHEST", "CHECK FOR UPDATE", "BACK" }
  while true do
    local w, h = ui.size()
    ui.header("TOOLS & SYSTEM", string.format("BAT:%3d%%", ui.batteryPct()))
    ui.box(1, 2, w, h - 3, "HARDWARE STATUS")

    local icStr = tools.hasController() and "OK" or "NO"
    local geoStr = nav.hasGeolyzer() and "OK" or "NO"
    ui.text(3, 3, string.format("Inv:%s Geo:%s | AoE:%dx%d", icStr, geoStr, tools.getMaxAoe(), tools.getMaxAoe()), false, w - 4)
    ui.text(3, 4, "Equipped : " .. tools.statusText(), false, w - 4)
    ui.text(3, 5, string.format("Slots    : %d / %d used", nav.usedSlots(), nav.usedSlots() + nav.freeSlots()), false, w - 4)
    ui.text(3, 6, string.format("Chest    : %s | Hover: %s",
      string.upper(cfg.chestSide), cfg.hasHoverUpgrade and "ON" or "OFF"), false, w - 4)

    ui.hline(1, 7, w, "ACTIONS")
    for i = 1, #actions do
      ui.menuRow(3, 7 + i, w - 4, actions[i], "", sel == i, w - 8)
    end

    ui.footer("Tool slots are protected from chest dump", "[Up/Dn]Nav [Ent]Run [Q]Back")
    local k = ui.waitKey()
    if k == "media_added" then
      os.sleep(0.3)
      checkMediaUpdate(false)
    elseif k == "up" then
      sel = (sel - 2) % #actions + 1
    elseif k == "down" then
      sel = sel % #actions + 1
    elseif k == "q" or k == "back" then
      return
    elseif k == "enter" or k == "space" then
      sound.confirm()
      if sel == 1 then
        tools.inspectEquipped()
        tools.scanInventory()
      elseif sel == 2 then
        tools.swapAlternate(cfg.minToolDurability)
      elseif sel == 3 then
        nav.dumpToChest()
      elseif sel == 4 then
        checkMediaUpdate(true)
      else
        return
      end
    end
  end
end

local function showQueueScreen()
  local sel = 1
  while true do
    local w, h = ui.size()
    ui.header("TASK QUEUE", string.format("COUNT:%d", #job.queue))
    ui.box(1, 2, w, h - 3, "QUEUED OPERATIONS")

    if #job.queue == 0 then
      ui.text(4, 5, "(Queue is empty.)", false, w - 6)
    else
      local maxShow = h - 7
      for i = 1, math.min(#job.queue, maxShow) do
        local label = string.format("%d. %s", i, tasks.formatSummary(job.queue[i]))
        ui.menuRow(3, 2 + i, w - 4, label, "", sel == i, w - 8)
      end
    end

    ui.footer("Runs sequentially from Home (0,0,0)", "[Ent]Run [X]Del [Q]Back")
    local k = ui.waitKey()
    if k == "up" and #job.queue > 0 then
      sel = (sel - 2) % #job.queue + 1
    elseif k == "down" and #job.queue > 0 then
      sel = sel % #job.queue + 1
    elseif (k == "delete" or k == "x") and #job.queue > 0 then
      table.remove(job.queue, sel)
      sel = math.max(1, math.min(sel, #job.queue))
    elseif k == "enter" and #job.queue > 0 then
      job.activeIdx = 1
      job.passIdx = 1
      job.laneIdx = 0
      job.stepIdx = 0
      job.trips = 0
      nav.blocksDug = 0
      runQueue(true)
      return
    elseif k == "q" or k == "back" then
      return
    end
  end
end

local function cycleList(list, cur, delta)
  local idx = 1
  for i = 1, #list do
    if list[i] == cur then idx = i; break end
  end
  return list[(idx - 1 + delta) % #list + 1]
end

local function mainMenu()
  local draft = tasks.newTask({
    mode = "quarry",
    width = 16,
    length = 16,
    height = 6,
    startY = 0,
    vertical = "down",
    origin = "bot_left",
    aoeMode = "auto",
    stepY = 3,
    trashJunk = false,
  })

  local sel = 1
  local btnSel = 1
  local BUTTONS = { "START", "+QUEUE", "QUEUE", "TOOLS" }

  local function buildFields()
    local isRoom = (draft.mode == "room")
    local detected = tools.getMaxAoe()
    local aoeLabel
    if draft.aoeMode == "auto" then
      aoeLabel = string.format("< AUTO (%dx%d) >", detected, detected)
    else
      aoeLabel = "< " .. string.upper(draft.aoeMode) .. " >"
    end

    local fields = {
      { key = "mode",   label = "Mode",       val = isRoom and "< ROOM (FIXED) >" or "< QUARRY->BEDROCK >" },
      { key = "width",  label = "Fwd Len(X)", val = string.format("< %2d >", draft.width) },
      { key = "length", label = "Side W (Z)", val = string.format("< %2d >", draft.length) },
    }
    if isRoom then
      table.insert(fields, { key = "height",   label = "Height (Y)", val = string.format("< %2d >", draft.height) })
      table.insert(fields, { key = "vertical", label = "Direction",  val = draft.vertical == "down" and "< DOWN >" or "< UP >" })
    end
    table.insert(fields, { key = "startY", label = "Start Y",    val = string.format("< %3d >", draft.startY) })
    table.insert(fields, { key = "origin", label = "Origin",     val = "< " .. tasks.originLabel(draft.origin) .. " >" })
    table.insert(fields, { key = "aoe",    label = "Tool AoE",   val = aoeLabel })
    table.insert(fields, { key = "trash",  label = "Trash Junk", val = draft.trashJunk and "< ON >" or "< OFF >" })
    return fields, detected
  end

  local function adjustField(fkey, delta)
    if fkey == "mode" then
      draft.mode = (draft.mode == "room") and "quarry" or "room"
      if draft.mode == "quarry" then draft.vertical = "down" end
    elseif fkey == "width" then
      draft.width = math.max(1, math.min(64, draft.width + delta))
    elseif fkey == "length" then
      draft.length = math.max(1, math.min(64, draft.length + delta))
    elseif fkey == "height" then
      draft.height = math.max(1, math.min(64, draft.height + delta))
    elseif fkey == "vertical" then
      draft.vertical = (draft.vertical == "down") and "up" or "down"
    elseif fkey == "startY" then
      draft.startY = math.max(-60, math.min(0, draft.startY + delta))
    elseif fkey == "origin" then
      draft.origin = cycleList(tasks.ORIGINS, draft.origin, delta)
    elseif fkey == "aoe" then
      draft.aoeMode = cycleList(AOE_MODES, draft.aoeMode, delta)
    elseif fkey == "trash" then
      draft.trashJunk = not draft.trashJunk
    end
  end

  while true do
    local w, h = ui.size()
    local fields, detected = buildFields()
    local actionRow = #fields + 1
    if sel > actionRow then sel = actionRow end

    ui.header(APP_NAME, string.format("BAT:%3d%%", ui.batteryPct()))
    ui.box(1, 2, w, h - 3, "TASK CONFIG")

    for i = 1, #fields do
      ui.menuRow(3, 2 + i, w - 4, fields[i].label, fields[i].val, sel == i, 11)
    end

    local btnY = h - 3
    ui.hline(1, btnY - 1, w)
    local bx = 3
    for i = 1, #BUTTONS do
      local label = BUTTONS[i]
      if label == "QUEUE" then
        label = string.format("QUEUE(%d)", #job.queue)
      end
      local txt = "[" .. label .. "]"
      ui.text(bx, btnY, txt, sel == actionRow and btnSel == i)
      bx = bx + #txt + 2
    end

    local plan = tasks.buildScanPlan(draft, detected)
    local b = plan.bounds
    ui.footer(
      string.format("X:%d..%d Z:%d..%d | %s", b.minX, b.maxX, b.minZ, b.maxZ, tools.statusText()),
      "[Arrows]Edit [Ent]OK [Q]Quit"
    )

    local k = ui.waitKey()
    if k == "media_added" then
      os.sleep(0.3)
      checkMediaUpdate(false)
    elseif k == "up" then
      sel = (sel - 2) % actionRow + 1
    elseif k == "down" then
      sel = sel % actionRow + 1
    elseif k == "left" then
      if sel == actionRow then
        btnSel = (btnSel - 2) % #BUTTONS + 1
      else
        adjustField(fields[sel].key, -1)
      end
    elseif k == "right" or k == "tab" then
      if sel == actionRow then
        btnSel = btnSel % #BUTTONS + 1
      else
        adjustField(fields[sel].key, 1)
      end
    elseif k == "[" then
      if sel < actionRow then
        local fk = fields[sel].key
        if fk == "width" or fk == "length" or fk == "height" then adjustField(fk, -4)
        elseif fk == "startY" then adjustField(fk, -3) end
      end
    elseif k == "]" then
      if sel < actionRow then
        local fk = fields[sel].key
        if fk == "width" or fk == "length" or fk == "height" then adjustField(fk, 4)
        elseif fk == "startY" then adjustField(fk, 3) end
      end
    elseif k == "enter" or k == "space" then
      if sel < actionRow then
        sel = actionRow
        btnSel = 1
      else
        sound.confirm()
        if btnSel == 1 then
          job.queue = { tasks.newTask(draft) }
          job.activeIdx = 1
          job.passIdx = 1
          job.laneIdx = 0
          job.stepIdx = 0
          job.trips = 0
          nav.blocksDug = 0
          runQueue(true)
        elseif btnSel == 2 then
          table.insert(job.queue, tasks.newTask(draft))
        elseif btnSel == 3 then
          showQueueScreen()
        elseif btnSel == 4 then
          showToolsScreen()
        end
      end
    elseif k == "q" then
      local c = ui.modal("EXIT", { "Return to OpenOS shell?" }, { "YES", "NO" })
      if c == 1 then return end
    end
  end
end

local function main()
  local ok, err = ui.init()
  if not ok then
    io.stderr:write("UI init failed: " .. tostring(err) .. "\n")
    return
  end

  sound.enabled = (cfg.soundEnabled ~= false)
  ui.setBuildLabel(getLocalVersionLabel())
  tools.init()
  nav.init(cfg, tools)
  computer.freeMemory()

  checkMediaUpdate(false)

  local saved = stateStore.load(cfg.statePath)
  if saved and saved.active and saved.queue and #saved.queue > 0 then
    local activeTask = saved.queue[saved.activeIdx or 1]
    local sp = saved.pose or { x = 0, y = 0, z = 0, dir = 0 }

    if saved.atHome then
      local choice = ui.modal("RESUME TASK", {
        tasks.formatSummary(activeTask),
        string.format("Parked at Home. Pass:%d Lane:%d", saved.passIdx or 1, (saved.laneIdx or 0) + 1),
        "Resume saved area?",
      }, { "RESUME", "DISCARD" }, cfg.autoResumeSec)

      if choice == 1 then
        job = saved
        nav.setPose(0, 0, 0, 0)
        nav.blocksDug = job.blocksDug or 0
        addLog("Resumed from Home")
        runQueue(false)
      else
        clearCheckpoint()
      end
    else
      -- Robot was interrupted / disabled mid-task
      local choice = ui.modal("RESUME TASK", {
        tasks.formatSummary(activeTask),
        string.format("Stopped at X:%d Y:%d Z:%d P%d", sp.x, sp.y, sp.z, saved.passIdx or 1),
        "HERE=same spot | HOME=at dock",
      }, { "HERE", "HOME", "DISCARD" }, cfg.autoResumeSec)

      if choice == 1 then
        job = saved
        nav.setPose(sp.x, sp.y, sp.z, sp.dir)
        nav.blocksDug = job.blocksDug or 0
        addLog("Resumed in-place")
        runQueue(false)
      elseif choice == 2 then
        job = saved
        nav.setPose(0, 0, 0, 0)
        job.atHome = true
        nav.blocksDug = job.blocksDug or 0
        addLog("Resumed from Home")
        runQueue(false)
      else
        clearCheckpoint()
      end
    end
  end

  mainMenu()
  ui.cleanup()
end

local ok, err = xpcall(main, debug.traceback)
if not ok then
  ui.cleanup()
  io.stderr:write("SYSTEM FAULT:\n" .. tostring(err) .. "\n")
end
