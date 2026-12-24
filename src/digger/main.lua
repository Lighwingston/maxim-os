-- MAXIM-ELECTRONICS // DIGGER-OS v1.0
-- 90s BIOS-style excavation controller for OpenComputers 1.12.2 (Lua 5.2).

package.path = "/home/maxim/lib/?.lua;/home/maxim/digger/?.lua;" .. package.path

local computer = require("computer")
local event = require("event")
local os = require("os")

local ui = require("maxim_ui")
local sound = require("sound")
local cfg = require("config")
local stateStore = require("state")
local tools = require("tools")
local nav = require("nav")
local tasks = require("tasks")

local APP_VER = "DIGGER-OS v1.0"

local logs = {}
local function addLog(msg)
  local sec = math.floor(computer.uptime())
  local m = math.floor(sec / 60) % 60
  local s = sec % 60
  local line = string.format("%02d:%02d %s", m, s, tostring(msg))
  table.insert(logs, line)
  if #logs > 6 then
    table.remove(logs, 1)
  end
end

-- Runtime job state
local job = {
  queue = {},
  activeIdx = 1,
  passIdx = 1,
  rowIdx = 0,
  colIdx = 0,
  trips = 0,
  blocksDug = 0,
  active = false,
}

local function saveCheckpoint()
  job.pose = nav.getPose()
  job.blocksDug = nav.blocksDug
  stateStore.save(cfg.statePath, job)
  collectgarbage("step")
end

local function clearCheckpoint()
  job.active = false
  stateStore.clear(cfg.statePath)
end

-- Draw live excavation telemetry (50x16 friendly)
local function drawTelemetry(task, passInfo, stateLabel)
  local w, h = ui.size()
  local title = string.format("RUN [%d/%d]", job.activeIdx, #job.queue)
  ui.header(title, string.format("BAT:%3d%%", ui.batteryPct()))

  ui.box(1, 2, w, h - 3, "EXCAVATION TELEMETRY")
  local bounds = tasks.computeBounds(task)
  local totalCells = bounds.width * bounds.length
  local doneCells = job.rowIdx * bounds.width + job.colIdx
  local ratio = (totalCells > 0) and (doneCells / totalCells) or 0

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

  ui.hline(1, 8, w, "EVENT LOG")
  local maxLogRows = h - 11
  local startIdx = math.max(1, #logs - maxLogRows + 1)
  local row = 9
  for i = startIdx, #logs do
    if row <= h - 2 then
      ui.dimText(3, row, "> " .. logs[i], w - 4)
      row = row + 1
    end
  end

  ui.footer(
    string.format("Y=%d | %s", passInfo and passInfo.walkY or nav.pos.y, stateLabel or "ACTIVE"),
    "[P]Pause+Home [Space]Hold [H]Abort"
  )
end

-- Check keyboard non-blocking during excavation
local function pollControlKey()
  local k = ui.waitKey(0)
  return k
end

-- Service trip: return Home, dump items, recharge battery, check tools
local function performHomeService(task, bounds, reason)
  local savedPose = nav.getPose()
  addLog("Home: " .. reason)
  drawTelemetry(task, nil, "TO HOME")
  if reason == "Low battery" then
    sound.lowBattery()
  elseif reason == "Tool low" then
    sound.alert()
  else
    sound.homeTrip()
  end

  nav.returnHome(bounds)
  job.trips = job.trips + 1

  drawTelemetry(task, nil, "DUMPING")
  local dumped = nav.dumpToChest()
  addLog("Dumped " .. dumped .. " stacks")

  -- Recharge if below threshold
  if ui.batteryPct() < cfg.fullEnergyPct and reason == "Low battery" then
    drawTelemetry(task, nil, "CHARGING")
    addLog("Charging to " .. cfg.fullEnergyPct .. "%...")
    while ui.batteryPct() < cfg.fullEnergyPct do
      drawTelemetry(task, nil, "CHARGING")
      local k = ui.waitKey(1.0)
      if k == "h" then
        return "abort"
      elseif k == "p" then
        return "pause"
      end
    end
    addLog("Battery charged")
  end

  -- Check tool health
  if not tools.ensureHealthy(cfg.minToolDurability) then
    addLog("Tool low/missing! Waiting...")
    sound.alert()
    local choice = ui.modal("TOOL ALERT", {
      "Tool durability critical or missing.",
      "Replace tool in robot, then press OK.",
    }, { "RETRY", "ABORT" })
    if choice == 2 then
      return "abort"
    end
    tools.scanInventory()
    tools.ensureHealthy(cfg.minToolDurability)
  end

  -- Check if chest was full (still no free slots)
  if nav.freeSlots() < cfg.minFreeSlots then
    sound.alert()
    local choice = ui.modal("CHEST FULL", {
      "Dump chest appears full!",
      "Empty chest, then press RETRY.",
    }, { "RETRY", "ABORT" })
    if choice == 2 then
      return "abort"
    end
    nav.dumpToChest()
  end

  drawTelemetry(task, nil, "RESUMING")
  nav.goToWork(savedPose, bounds)
  return "ok"
end

-- Execute a single task from current (passIdx, rowIdx, colIdx)
local function runTask(task)
  local bounds = tasks.computeBounds(task)
  addLog("Start: " .. tasks.formatSummary(task))

  while true do
    local passInfo = tasks.planPass(task, job.passIdx)
    if not passInfo then
      addLog("Task complete!")
      return "done"
    end

    local bedrockHits = 0
    local passCells = bounds.width * bounds.length

    -- Move to pass start (or resume point)
    local startX, startZ = tasks.serpentineXZ(bounds, job.rowIdx, job.colIdx)
    drawTelemetry(task, passInfo, "MOVING")
    local okMove, errMove = nav.goToWork({ x = startX, y = passInfo.walkY, z = startZ }, bounds)
    if not okMove and errMove == "bedrock" then
      addLog("Bedrock reached at Y=" .. passInfo.walkY)
      return "done"
    end

    for r = job.rowIdx, bounds.length - 1 do
      local cStart = (r == job.rowIdx) and job.colIdx or 0
      for c = cStart, bounds.width - 1 do
        job.rowIdx = r
        job.colIdx = c

        local tx, tz = tasks.serpentineXZ(bounds, r, c)
        local okXZ, errXZ = nav.moveToXZ(tx, tz, true)
        if not okXZ and errXZ == "bedrock" then
          bedrockHits = bedrockHits + 1
        end

        if passInfo.digUp then
          nav.digUp()
        end
        if passInfo.digDown then
          local okD, errD = nav.digDown()
          if not okD and errD == "bedrock" then
            bedrockHits = bedrockHits + 1
          end
        end

        -- Periodic telemetry & checkpoint (every 4 cells to keep TPS & disk light)
        if (c % 4) == 0 then
          drawTelemetry(task, passInfo, "DIGGING")
          saveCheckpoint()
        end

        -- Check hotkeys
        local key = pollControlKey()
        if key == "space" then
          addLog("Held in place")
          drawTelemetry(task, passInfo, "HOLD")
          while true do
            local hk = ui.waitKey(0.5)
            if hk == "space" or hk == "enter" then break end
            if hk == "p" then key = "p"; break end
            if hk == "h" then key = "h"; break end
          end
        end
        if key == "p" then
          addLog("Paused -> returning Home")
          saveCheckpoint()
          nav.returnHome(bounds)
          return "paused"
        elseif key == "h" then
          addLog("Aborted -> returning Home")
          nav.returnHome(bounds)
          return "aborted"
        end

        -- Optional junk drop before checking inventory full
        if task.trashJunk and nav.freeSlots() <= cfg.minFreeSlots then
          nav.dropJunk()
        end

        -- Resource checks (battery, inventory, tool)
        local needReason = nil
        if ui.batteryPct() <= cfg.lowEnergyPct then
          needReason = "Low battery"
        elseif nav.freeSlots() <= cfg.minFreeSlots then
          needReason = "Inventory full"
        elseif not tools.ensureHealthy(cfg.minToolDurability) then
          needReason = "Tool low"
        end

        if needReason then
          saveCheckpoint()
          local res = performHomeService(task, bounds, needReason)
          if res == "abort" then
            return "aborted"
          elseif res == "pause" then
            return "paused"
          end
        end
      end
    end

    -- End of pass: check if quarry hit bedrock across significant area
    if task.mode == "quarry" and bedrockHits >= math.max(1, math.floor(passCells * 0.25)) then
      addLog("Bedrock floor detected!")
      return "done"
    end

    job.passIdx = job.passIdx + 1
    job.rowIdx = 0
    job.colIdx = 0
    saveCheckpoint()
    collectgarbage("collect")
  end
end

-- Execute all tasks in job.queue
local function runQueue()
  if #job.queue == 0 then return end
  job.active = true
  saveCheckpoint()
  sound.taskStart()

  while job.activeIdx <= #job.queue do
    local task = job.queue[job.activeIdx]
    local res = runTask(task)
    if res == "done" then
      job.activeIdx = job.activeIdx + 1
      job.passIdx = 1
      job.rowIdx = 0
      job.colIdx = 0
      saveCheckpoint()
    elseif res == "paused" then
      ui.modal("JOB PAUSED", {
        "Robot parked at Home.",
        "Progress saved to HDD.",
        "Restart app to resume anytime.",
      }, { "OK" })
      return
    else
      clearCheckpoint()
      sound.alert()
      ui.modal("JOB ABORTED", {
        "Excavation aborted.",
        "Robot returned to Home.",
      }, { "OK" })
      return
    end
  end

  -- All tasks finished -> return Home & final dump
  local lastBounds = tasks.computeBounds(job.queue[#job.queue])
  nav.returnHome(lastBounds)
  nav.dumpToChest()
  clearCheckpoint()
  sound.complete()
  ui.modal("ALL TASKS COMPLETE", {
    "Dug: " .. nav.blocksDug .. " blocks",
    "Home trips: " .. job.trips,
    "Inventory dumped at Home.",
  }, { "OK" })
end

-- Tools & Diagnostics Screen
local function showToolsScreen()
  local sel = 1
  local actions = { "RESCAN TOOLS", "SWAP HAMMER/SHOVEL", "DUMP TO CHEST", "BACK" }
  while true do
    local w, h = ui.size()
    ui.header("TOOLS & DOCK", string.format("BAT:%3d%%", ui.batteryPct()))
    ui.box(1, 2, w, h - 3, "HARDWARE STATUS")

    local icStr = tools.hasController() and "ONLINE" or "MISSING!"
    ui.text(3, 3, "Inv Controller : " .. icStr, false, w - 4)
    ui.text(3, 4, "Equipped Tool  : " .. tools.statusText(), false, w - 4)
    ui.text(3, 5, string.format("Slots Used     : %d / %d", nav.usedSlots(), nav.usedSlots() + nav.freeSlots()), false, w - 4)
    ui.text(3, 6, string.format("Dock Chest     : %s | Hover: %s",
      string.upper(cfg.chestSide), cfg.hasHoverUpgrade and "ON" or "OFF"), false, w - 4)

    ui.hline(1, 7, w, "ACTIONS")
    for i = 1, #actions do
      ui.menuRow(3, 7 + i, w - 4, actions[i], "", sel == i, w - 8)
    end

    ui.footer("Tools in inventory are auto-protected from dump", "[Up/Dn]Nav [Enter]Run [Q]Back")
    local k = ui.waitKey()
    if k == "up" then
      sel = (sel - 2) % #actions + 1
    elseif k == "down" then
      sel = sel % #actions + 1
    elseif k == "q" or k == "back" then
      return
    elseif k == "enter" or k == "space" then
      if sel == 1 then
        tools.scanInventory()
      elseif sel == 2 then
        tools.swapAlternate(cfg.minToolDurability)
      elseif sel == 3 then
        nav.dumpToChest()
      else
        return
      end
    end
  end
end

-- Queue Viewer Screen
local function showQueueScreen()
  local sel = 1
  while true do
    local w, h = ui.size()
    ui.header("TASK QUEUE", string.format("TASKS:%d", #job.queue))
    ui.box(1, 2, w, h - 3, "QUEUED OPERATIONS")

    if #job.queue == 0 then
      ui.text(4, 5, "(Queue is empty. Add tasks from Setup.)", false, w - 6)
    else
      local maxShow = h - 7
      for i = 1, math.min(#job.queue, maxShow) do
        local label = string.format("%d. %s", i, tasks.formatSummary(job.queue[i]))
        ui.menuRow(3, 2 + i, w - 4, label, "", sel == i, w - 8)
      end
    end

    ui.footer("Tasks run sequentially from Home (0,0,0)", "[Enter]RunAll [Del/X]Remove [Q]Back")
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
      job.rowIdx = 0
      job.colIdx = 0
      job.trips = 0
      nav.blocksDug = 0
      runQueue()
      return
    elseif k == "q" or k == "back" then
      return
    end
  end
end

-- Main BIOS Task Setup Menu
local function mainMenu()
  local draft = tasks.newTask({
    mode = "quarry",
    width = 16,
    length = 16,
    height = 6,
    vertical = "down",
    origin = "center",
    stepY = 3,
    trashJunk = false,
  })

  local sel = 1
  local btnSel = 1
  local BUTTONS = { "START", "+QUEUE", "QUEUE", "TOOLS" }

  local function adjustVal(row, delta)
    if row == 1 then
      draft.mode = (draft.mode == "quarry") and "room" or "quarry"
      if draft.mode == "quarry" then draft.vertical = "down" end
    elseif row == 2 then
      draft.width = math.max(1, math.min(64, draft.width + delta))
    elseif row == 3 then
      draft.length = math.max(1, math.min(64, draft.length + delta))
    elseif row == 4 then
      if draft.mode == "room" then
        draft.height = math.max(1, math.min(64, draft.height + delta))
      end
    elseif row == 5 then
      if draft.mode == "room" then
        draft.vertical = (draft.vertical == "down") and "up" or "down"
      else
        draft.origin = (draft.origin == "center") and "corner" or "center"
      end
    elseif row == 6 then
      if draft.mode == "room" then
        draft.origin = (draft.origin == "center") and "corner" or "center"
      else
        draft.stepY = (draft.stepY == 3) and 1 or 3
      end
    elseif row == 7 then
      if draft.mode == "room" then
        draft.stepY = (draft.stepY == 3) and 1 or 3
      else
        draft.trashJunk = not draft.trashJunk
      end
    elseif row == 8 then
      draft.trashJunk = not draft.trashJunk
    end
  end

  while true do
    local w, h = ui.size()
    local isRoom = (draft.mode == "room")
    local fieldCount = isRoom and 8 or 7
    local actionRow = fieldCount + 1

    ui.header(APP_VER, string.format("BAT:%3d%%", ui.batteryPct()))
    ui.box(1, 2, w, h - 3, "TASK CONFIGURATOR")

    local rows = {
      { "Mode", isRoom and "< ROOM (FIXED) >" or "< QUARRY->BEDROCK >" },
      { "Width  (X)", string.format("< %2d >  (blocks)", draft.width) },
      { "Length (Z)", string.format("< %2d >  (blocks)", draft.length) },
    }
    if isRoom then
      table.insert(rows, { "Height (Y)", string.format("< %2d >  (blocks)", draft.height) })
      table.insert(rows, { "Direction", draft.vertical == "down" and "< DOWN >" or "< UP >" })
    else
      table.insert(rows, { "Depth", "AUTO TO BEDROCK" })
    end
    table.insert(rows, { "Origin", draft.origin == "center" and "< CENTER >" or "< CORNER >" })
    table.insert(rows, { "Dig Step", draft.stepY == 3 and "< 3-HIGH FAST >" or "< 1-HIGH >" })
    table.insert(rows, { "Trash Junk", draft.trashJunk and "< ON >" or "< OFF >" })

    for i = 1, #rows do
      ui.menuRow(3, 2 + i, w - 4, rows[i][1], rows[i][2], sel == i, 11)
    end

    -- Action buttons row near bottom of box
    local btnY = h - 3
    ui.hline(1, btnY - 1, w)
    local bx = 3
    for i = 1, #BUTTONS do
      local label = BUTTONS[i]
      if label == "QUEUE" then
        label = string.format("QUEUE(%d)", #job.queue)
      end
      local txt = "[" .. label .. "]"
      local active = (sel == actionRow and btnSel == i)
      ui.text(bx, btnY, txt, active)
      bx = bx + #txt + 2
    end

    local est = tasks.estimateBlocks(draft)
    ui.footer(
      string.format("Est:~%d blks | Tool:%s | Free:%d", est, tools.statusText(), nav.freeSlots()),
      "[Up/Dn]Nav [Lt/Rt]Edit [Enter]OK [Q]Quit"
    )

    local k = ui.waitKey()
    if k == "up" then
      sel = (sel - 2) % actionRow + 1
    elseif k == "down" then
      sel = sel % actionRow + 1
    elseif k == "left" then
      if sel == actionRow then
        btnSel = (btnSel - 2) % #BUTTONS + 1
      else
        adjustVal(sel, -1)
      end
    elseif k == "right" or k == "tab" then
      if sel == actionRow then
        btnSel = btnSel % #BUTTONS + 1
      else
        adjustVal(sel, 1)
      end
    elseif k == "[" then
      if sel == 2 or sel == 3 or (isRoom and sel == 4) then adjustVal(sel, -4) end
    elseif k == "]" then
      if sel == 2 or sel == 3 or (isRoom and sel == 4) then adjustVal(sel, 4) end
    elseif k == "enter" or k == "space" then
      if sel < actionRow then
        sel = actionRow
        btnSel = 1
      else
        sound.confirm()
        if btnSel == 1 then
          -- START immediately with current draft
          job.queue = { tasks.newTask(draft) }
          job.activeIdx = 1
          job.passIdx = 1
          job.rowIdx = 0
          job.colIdx = 0
          job.trips = 0
          nav.blocksDug = 0
          runQueue()
        elseif btnSel == 2 then
          -- +QUEUE
          table.insert(job.queue, tasks.newTask(draft))
        elseif btnSel == 3 then
          showQueueScreen()
        elseif btnSel == 4 then
          showToolsScreen()
        end
      end
    elseif k == "q" then
      local c = ui.modal("EXIT DIGGER-OS", { "Return to OpenOS shell?" }, { "YES", "NO" })
      if c == 1 then return end
    end
  end
end

-- Entrypoint
local function main()
  local ok, err = ui.init()
  if not ok then
    io.stderr:write("UI init failed: " .. tostring(err) .. "\n")
    return
  end

  sound.enabled = (cfg.soundEnabled ~= false)
  tools.init()
  nav.init(cfg, tools)
  collectgarbage("collect")

  -- Check for interrupted job (chunk unload / server restart recovery)
  local saved = stateStore.load(cfg.statePath)
  if saved and saved.active and saved.queue and #saved.queue > 0 then
    local choice = ui.modal("AUTO-RESUME", {
      "Interrupted job detected!",
      "Task: " .. tasks.formatSummary(saved.queue[saved.activeIdx or 1]),
      "Resuming automatically...",
    }, { "RESUME", "DISCARD" }, cfg.autoResumeSec)

    if choice == 1 then
      job = saved
      if job.pose then
        nav.setPose(job.pose.x, job.pose.y, job.pose.z, job.pose.dir)
      end
      nav.blocksDug = job.blocksDug or 0
      addLog("Resumed from saved state")
      runQueue()
    else
      clearCheckpoint()
    end
  end

  mainMenu()
  ui.cleanup()
end

local ok, err = xpcall(main, debug.traceback)
if not ok then
  ui.cleanup()
  io.stderr:write("MAXIM DIGGER-OS CRASH:\n" .. tostring(err) .. "\n")
end
