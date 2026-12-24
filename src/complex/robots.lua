-- MAXIM-ELECTRONICS // COMPLEX — Robots Fleet & Live Block-by-Block Map Module v1.0
-- Displays connected robots, accepts Bluetooth-like pairing requests, and renders a live
-- block-by-block Blue excavation map with a Red robot position dot, logs, and remote controls!

local computer = require("computer")
local tasks = require("tasks")

local M = {}

local COLOR_BG        = 0x000000
local COLOR_FG        = 0xDCDCDC
local COLOR_DIM       = 0x808080
local COLOR_ACCENT    = 0xFFB000
local COLOR_OK        = 0x33DD55
local COLOR_WARN      = 0xFF3333
local COLOR_BLUE_AREA = 0x1E56C8 -- Unmined task area (blue square, block-by-block)
local COLOR_BLUE_DONE = 0x0B2252 -- Cleared blocks inside task area (deep navy blue)
local COLOR_MAP_OUT   = 0x080808 -- Outside task bounds
local COLOR_ROBOT_RED = 0xFF2222 -- Live robot position dot (bright red)
local COLOR_HOME_MARK = 0xFFB000 -- Home dock (0,0,0) marker (amber)

local DIR_ARROWS = { [0] = ">", [1] = "v", [2] = "<", [3] = "^" }

local function padRight(s, w)
  s = tostring(s or "")
  if #s >= w then return s:sub(1, w) end
  return s .. string.rep(" ", w - #s)
end

local function setCol(gpu, bg, fg)
  if gpu.getBackground() ~= bg then gpu.setBackground(bg) end
  if gpu.getForeground() ~= fg then gpu.setForeground(fg) end
end

-- Determine if block `(bx, bz)` in the current pass has already been cleared by the serpentine sweep
local function isBlockClearedInPass(t, bx, bz)
  if not t or not t.active then return false end
  local minX, maxX = t.minX or 0, t.maxX or 0
  local minZ, maxZ = t.minZ or 0, t.maxZ or 0
  local w = maxX - minX + 1
  local l = maxZ - minZ + 1
  if w <= 0 or l <= 0 then return false end

  local pSteps = t.pSteps or 0
  local pDone = t.pDone or 0
  if pSteps <= 0 then return false end
  if pDone >= pSteps then return true end

  -- Reconstruct the exact scan plan geometry in O(1) using shared `tasks.lua`!
  local fakeTask = {
    mode = t.mode or "quarry",
    width = w,
    length = l,
    aoeMode = (t.aoe == 3) and "3x3" or "1x1",
    origin = "bot_left",
  }
  local plan = {
    axis = (w >= l) and "x" or "z",
    bounds = { minX = minX, maxX = maxX, minZ = minZ, maxZ = maxZ, width = w, length = l },
  }
  local laneMin = (plan.axis == "x") and minZ or minX
  local laneMax = (plan.axis == "x") and maxZ or maxX
  local stepMin = (plan.axis == "x") and minX or minZ
  local stepMax = (plan.axis == "x") and maxX or maxZ
  local effAoe = (t.aoe == 3 and (laneMax - laneMin + 1) >= 3 and (stepMax - stepMin + 1) >= 3) and 3 or 1
  local lanes = tasks.planLanes(laneMin, laneMax, effAoe)
  local walkMin = (effAoe == 3) and (stepMin + 1) or stepMin
  local walkMax = (effAoe == 3) and (stepMax - 1) or stepMax
  local startRevLane = math.abs(lanes[#lanes]) < math.abs(lanes[1])
  local startRevStep = math.abs(walkMax) < math.abs(walkMin)

  local flipPass = (((t.pIdx or 1) % 2) == 0)
  local revLane = startRevLane
  if flipPass then revLane = not revLane end

  local crossCoord = (plan.axis == "x") and bz or bx
  local stepCoord = (plan.axis == "x") and bx or bz
  local curLane = t.lIdx or 0
  local curStep = t.sIdx or 0
  local laneCount = #lanes
  local half = (effAoe == 3) and 1 or 0

  for lIdx = 0, math.min(curLane, laneCount - 1) do
    local actualIdx = revLane and (laneCount - 1 - lIdx) or lIdx
    local lc = lanes[actualIdx + 1]
    if lc and math.abs(crossCoord - lc) <= half then
      if lIdx < curLane then
        return true
      else
        local revStep = startRevStep
        if (lIdx % 2) == 1 then revStep = not revStep end
        if flipPass and ((laneCount % 2) == 1) then revStep = not revStep end
        if revStep then
          local curCenter = walkMax - curStep
          local reachLo = (curStep == (walkMax - walkMin)) and stepMin or (curCenter - half)
          if stepCoord >= reachLo then return true end
        else
          local curCenter = walkMin + curStep
          local reachHi = (curStep == (walkMax - walkMin)) and stepMax or (curCenter + half)
          if stepCoord <= reachHi then return true end
        end
      end
    end
  end
  return false
end

-- Draw live block-by-block Blue square map + Red robot dot inside `(mx, my, mw, mh)`!
-- Uses 2-char wide cells (`  `) when the quarry fits so blocks look genuinely square on screen,
-- or 1-char cells / auto-zoomed viewport for huge `64x64` areas!
local function drawTaskAreaMap(ui, unit, mx, my, mw, mh)
  local gpu = ui.getGpu()
  if not gpu or mw < 8 or mh < 6 then return end
  local isColor = ui.isColor()
  local t = unit.telem or {}

  ui.box(mx, my, mw, mh, "TASK AREA MAP (TOP-DOWN X/Z)")
  local innerX, innerY = mx + 2, my + 1
  local innerW, innerH = mw - 4, mh - 3

  local minX, maxX = t.minX or 0, t.maxX or 0
  local minZ, maxZ = t.minZ or 0, t.maxZ or 0
  local rx, rz = t.x or 0, t.z or 0

  -- Include Home `(0,0)` and robot `(rx, rz)` inside world bounds if idle or outside area
  local viewMinX = math.min(minX, 0, rx)
  local viewMaxX = math.max(maxX, 0, rx)
  local viewMinZ = math.min(minZ, 0, rz)
  local viewMaxZ = math.max(maxZ, 0, rz)

  if not t.active and maxX == 0 and minX == 0 and maxZ == 0 and minZ == 0 then
    -- Default idle preview around Home (0,0)
    viewMinX, viewMaxX = -2, 13
    viewMinZ, viewMaxZ = -2, 13
  end

  -- Map display axes:
  -- Forward (+X) goes UP on screen (or RIGHT); let's map:
  --   Vertical axis (Up = +X Forward, Down = -X Back)
  --   Horizontal axis (Left = -Z Left, Right = +Z Right) -> matches sitting behind robot at (0,0) facing +X!
  local spanX = viewMaxX - viewMinX + 1
  local spanZ = viewMaxZ - viewMinZ + 1

  -- Pick cell width (`2` chars per block makes true square blocks on terminal fonts!)
  local cellW = ((spanZ * 2) <= innerW) and 2 or 1
  local stepX = math.max(1, math.ceil(spanX / math.max(1, innerH)))
  local stepZ = math.max(1, math.ceil(spanZ / math.max(1, math.floor(innerW / cellW))))

  local gridCols = math.min(math.floor(innerW / cellW), math.ceil(spanZ / stepZ))
  local gridRows = math.min(innerH, math.ceil(spanX / stepX))

  local startScreenX = innerX + math.floor((innerW - (gridCols * cellW)) / 2)
  local startScreenY = innerY + math.floor((innerH - gridRows) / 2)

  for r = 0, gridRows - 1 do
    -- Top row is highest X (+X forward), bottom row is lowest X
    local bxHi = viewMaxX - (r * stepX)
    local bxLo = math.max(viewMinX, bxHi - stepX + 1)
    local sy = startScreenY + r

    for c = 0, gridCols - 1 do
      local bzLo = viewMinZ + (c * stepZ)
      local bzHi = math.min(viewMaxZ, bzLo + stepZ - 1)
      local sx = startScreenX + (c * cellW)

      local hasRobot = (rx >= bxLo and rx <= bxHi and rz >= bzLo and rz <= bzHi)
      local hasHome = (0 >= bxLo and 0 <= bxHi and 0 >= bzLo and 0 <= bzHi)
      local inTask = (t.active or (maxX > minX or maxZ > minZ))
        and (bxHi >= minX and bxLo <= maxX and bzHi >= minZ and bzLo <= maxZ)

      if hasRobot then
        local arrow = DIR_ARROWS[t.dir or 0] or "@"
        -- Remap arrow to screen orientation (+X=Up, +Z=Right, -X=Down, -Z=Left)
        local scrArrow = ((t.dir == 0) and "^") or ((t.dir == 1) and ">") or ((t.dir == 2) and "v") or "<"
        local glyph = (cellW == 2) and ("@" .. scrArrow) or "@"
        if isColor then
          setCol(gpu, COLOR_ROBOT_RED, 0xFFFFFF)
        else
          setCol(gpu, 0xFFFFFF, 0x000000)
        end
        gpu.set(sx, sy, glyph)
      elseif hasHome then
        local glyph = (cellW == 2) and "H " or "H"
        if isColor then
          setCol(gpu, inTask and COLOR_BLUE_AREA or COLOR_BG, COLOR_HOME_MARK)
        else
          setCol(gpu, 0x000000, 0xFFFFFF)
        end
        gpu.set(sx, sy, glyph)
      elseif inTask then
        local cleared = isBlockClearedInPass(t, bxLo, bzLo)
        if isColor then
          if cleared then
            setCol(gpu, COLOR_BLUE_DONE, 0x3A6EA5)
            gpu.set(sx, sy, (cellW == 2) and "· " or "·")
          else
            setCol(gpu, COLOR_BLUE_AREA, 0x7FB3FF)
            gpu.set(sx, sy, (cellW == 2) and "[]" or "#")
          end
        else
          setCol(gpu, 0x000000, 0xFFFFFF)
          gpu.set(sx, sy, cleared and ((cellW == 2) and ". " or ".") or ((cellW == 2) and "##" or "#"))
        end
      else
        if isColor then
          setCol(gpu, COLOR_MAP_OUT, 0x262626)
        else
          setCol(gpu, 0x000000, 0xFFFFFF)
        end
        gpu.set(sx, sy, (cellW == 2) and "  " or " ")
      end
    end
  end

  -- Map Legend line at bottom of map box
  local legY = my + mh - 2
  setCol(gpu, COLOR_BG, COLOR_DIM)
  gpu.set(mx + 2, legY, padRight("", mw - 4))
  if isColor then
    setCol(gpu, COLOR_BLUE_AREA, 0xFFFFFF); gpu.set(mx + 2, legY, "[]")
    setCol(gpu, COLOR_BG, COLOR_DIM);       gpu.set(mx + 4, legY, "Todo ")
    setCol(gpu, COLOR_BLUE_DONE, 0x7FB3FF); gpu.set(mx + 9, legY, "· ")
    setCol(gpu, COLOR_BG, COLOR_DIM);       gpu.set(mx + 11, legY, "Done ")
    setCol(gpu, COLOR_ROBOT_RED, 0xFFFFFF); gpu.set(mx + 16, legY, "@^")
    setCol(gpu, COLOR_BG, COLOR_DIM);       gpu.set(mx + 18, legY, "Bot ")
    setCol(gpu, COLOR_BG, COLOR_HOME_MARK); gpu.set(mx + 22, legY, "H")
    setCol(gpu, COLOR_BG, COLOR_DIM)
    local scaleTxt = string.format("Home | +X^ +Z> (%dx%d)", maxX - minX + 1, maxZ - minZ + 1)
    gpu.set(mx + 24, legY, scaleTxt:sub(1, math.max(0, mw - 26)))
  else
    ui.dimText(mx + 2, legY, "##=Area  .=Done  @=Robot  H=Home (+X^ +Z>)", mw - 4)
  end
end

-- Modal task sender so you can dispatch a brand-new Quarry or Room task remotely from Base PC!
local function promptRemoteTaskModal(ui, sound, unit, sendCmdFn)
  local draft = tasks.newTask({
    mode = "quarry",
    width = 16,
    length = 16,
    height = 6,
    startY = 0,
    vertical = "down",
    origin = "bot_left",
    aoeMode = "auto",
    trashJunk = true,
  })
  local sel = 1
  local btnSel = 1
  local AOE_MODES = { "auto", "3x3", "1x1" }
  local function cycle(list, cur, d)
    local idx = 1
    for i = 1, #list do if list[i] == cur then idx = i; break end end
    return list[(idx - 1 + d) % #list + 1]
  end

  while true do
    local w, h = ui.size()
    local bw = math.min(w - 6, 52)
    local bh = 16
    local bx = math.floor((w - bw) / 2) + 1
    local by = math.floor((h - bh) / 2) + 1

    local isRoom = (draft.mode == "room")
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
    table.insert(fields, { key = "aoe",    label = "Tool AoE",   val = "< " .. string.upper(draft.aoeMode) .. " >" })
    table.insert(fields, { key = "trash",  label = "Trash Junk", val = draft.trashJunk and "< ON >" or "< OFF >" })

    local actionRow = #fields + 1
    if sel > actionRow then sel = actionRow end

    ui.box(bx, by, bw, bh, "DISPATCH TASK -> " .. (unit.name or "ROBOT"))
    for i = 1, #fields do
      ui.menuRow(bx + 2, by + 1 + i, bw - 4, fields[i].label, fields[i].val, sel == i, 13)
    end

    local btnY = by + bh - 2
    local btns = { "START NOW", "+ADD QUEUE", "CANCEL" }
    local cx = bx + 3
    for i = 1, #btns do
      local lbl = "[ " .. btns[i] .. " ]"
      ui.text(cx, btnY, lbl, sel == actionRow and btnSel == i)
      cx = cx + #lbl + 2
    end

    local k = ui.waitKey(0.5)
    if k == "up" then sel = (sel - 2) % actionRow + 1
    elseif k == "down" then sel = sel % actionRow + 1
    elseif k == "left" or k == "right" then
      local d = (k == "left") and -1 or 1
      if sel == actionRow then
        btnSel = (btnSel - 1 + d) % #btns + 1
      else
        local fk = fields[sel].key
        if fk == "mode" then draft.mode = isRoom and "quarry" or "room"
        elseif fk == "width" then draft.width = math.max(1, math.min(64, draft.width + d))
        elseif fk == "length" then draft.length = math.max(1, math.min(64, draft.length + d))
        elseif fk == "height" then draft.height = math.max(1, math.min(64, draft.height + d))
        elseif fk == "vertical" then draft.vertical = (draft.vertical == "down") and "up" or "down"
        elseif fk == "startY" then draft.startY = math.max(-60, math.min(0, draft.startY + d))
        elseif fk == "origin" then draft.origin = cycle(tasks.ORIGINS, draft.origin, d)
        elseif fk == "aoe" then draft.aoeMode = cycle(AOE_MODES, draft.aoeMode, d)
        elseif fk == "trash" then draft.trashJunk = not draft.trashJunk end
      end
    elseif k == "[" or k == "]" then
      if sel < actionRow then
        local d = (k == "[") and -4 or 4
        local fk = fields[sel].key
        if fk == "width" then draft.width = math.max(1, math.min(64, draft.width + d))
        elseif fk == "length" then draft.length = math.max(1, math.min(64, draft.length + d))
        elseif fk == "height" then draft.height = math.max(1, math.min(64, draft.height + d)) end
      end
    elseif k == "enter" or k == "space" then
      if sel < actionRow then
        sel = actionRow; btnSel = 1
      else
        sound.confirm()
        if btnSel == 1 then
          sendCmdFn(unit, { cmd = "START_TASK", task = draft })
          return true
        elseif btnSel == 2 then
          sendCmdFn(unit, { cmd = "QUEUE_TASK", task = draft })
          return true
        else
          return false
        end
      end
    elseif k == "q" or k == "back" then
      return false
    end
  end
end

local function promptRenameModal(ui, sound, unit, sendCmdFn, saveFleetFn)
  local buf = tostring(unit.name or "DIGGER-01")
  local w, h = ui.size()
  local bw = math.min(w - 6, 44)
  local bh = 8
  local bx = math.floor((w - bw) / 2) + 1
  local by = math.floor((h - bh) / 2) + 1

  while true do
    ui.box(bx, by, bw, bh, "RENAME UNIT")
    ui.text(bx + 2, by + 2, "Enter new unit callsign (max 16 chars):", false, bw - 4)
    ui.text(bx + 2, by + 4, " > " .. padRight(buf .. "_", bw - 8), true, bw - 4)
    ui.dimText(bx + 2, by + 6, "[Enter] Save   [Backspace] Del   [Esc] Cancel", bw - 4)

    local k = ui.waitKey(0.5)
    if k == "enter" then
      if #buf > 0 then
        unit.name = buf
        if unit.telem then unit.telem.name = buf end
        saveFleetFn()
        sendCmdFn(unit, { cmd = "RENAME", name = buf })
        sound.confirm()
      end
      return
    elseif k == "back" then
      if #buf > 0 then
        buf = buf:sub(1, #buf - 1)
      else
        return
      end
    elseif k and #k == 1 then
      if #buf < 16 then
        buf = buf .. string.upper(k)
      end
    end
  end
end

-- Detailed Single-Robot Command & Live Block-Map HUD (`Enter` on a robot)
function M.showRobotDetail(ctx, unit)
  local ui, sound = ctx.ui, ctx.sound
  ctx.pingUnit(unit)

  while true do
    ctx.checkIncomingPairModal()
    local w, h = ui.size()
    local gpu = ui.getGpu()
    local isColor = ui.isColor()
    local t = unit.telem or {}
    local online = (computer.uptime() - (unit.lastSeen or -999)) <= ctx.cfg.offlineTimeoutSec
    local st = online and (t.st or "ONLINE") or "OFFLINE"

    ui.clear()
    ui.header("COMPLEX // ROBOT HUD :: " .. (unit.name or unit.addr:sub(1, 6)),
      string.format("%s | BAT:%3d%%", st, t.bat or 0))

    -- Split layout: Left 56% = Live Block-by-Block Blue Task Map, Right 44% = Telemetry + Controls + Logs
    local mapW = math.max(28, math.floor(w * 0.55))
    local rightX = mapW + 1
    local rightW = w - mapW
    local panelH = h - 3

    drawTaskAreaMap(ui, unit, 1, 2, mapW, panelH)

    ui.box(rightX, 2, rightW, panelH, "UNIT TELEMETRY & LOGS")
    local rx = rightX + 2
    local rw = rightW - 4

    local pSteps = math.max(1, t.pSteps or 1)
    local pDone = math.min(pSteps, t.pDone or 0)
    local passRatio = (t.active and (pDone / pSteps)) or 0

    local pIdx = t.pIdx or 1
    local pTot = math.max(pIdx, t.pTot or 1)
    local totalRatio = 0
    if t.active then
      totalRatio = math.min(1, ((pIdx - 1) + passRatio) / math.max(1, pTot))
    end

    local areaW = (t.maxX or 0) - (t.minX or 0) + 1
    local areaL = (t.maxZ or 0) - (t.minZ or 0) + 1
    local passBlocksEst = areaW * areaL * ((t.aoe == 3) and 3 or 1)
    local remPassBlocks = t.active and math.max(0, math.floor(passBlocksEst * (1 - passRatio) + 0.5)) or 0

    ui.text(rx, 3, string.format("Unit  : %-14s [%s]", unit.name or "DIGGER", online and "LINKED" or "OFFLINE"), false, rw)
    ui.text(rx, 4, string.format("Task  : %s (Q:%d/%d)", t.task or "IDLE", t.qIdx or 0, t.qLen or 0), false, rw)
    ui.text(rx, 5, string.format("State : %-10s Pos: X:%d Y:%d Z:%d", st, t.x or 0, t.y or 0, t.z or 0), false, rw)
    ui.text(rx, 6, string.format("Bat   : %3d%%       Tool: %s", t.bat or 0, t.tool or "---"), false, rw)
    ui.text(rx, 7, string.format("Inv   : %2d free    Dug : %-6d Trips:%d", t.free or 0, t.dug or 0, t.trips or 0), false, rw)

    local barW = math.max(8, rw - 15)
    ui.text(rx, 9, string.format("Pass %2d:", pIdx), false, 8)
    ui.progressBar(rx + 8, 9, barW, passRatio)

    ui.text(rx, 10, "Total  :", false, 8)
    ui.progressBar(rx + 8, 10, barW, totalRatio)

    ui.text(rx, 11, string.format("Left   : ~%d blk in pass | Est Pass %d/%d", remPassBlocks, pIdx, pTot), false, rw)

    ui.hline(rightX, 13, rightW, "REMOTE COMMANDS")
    ui.text(rx, 14, "[Spc] Hold/Resume   [P] Park Home   [H] Abort", false, rw)
    ui.text(rx, 15, "[N]   New Task      [D] Dump/Serv   [R] Rename", false, rw)

    ui.hline(rightX, 17, rightW, "LIVE ROBOT LOG")
    local logs = t.logs or {}
    local maxLogs = (2 + panelH - 2) - 18
    local startIdx = math.max(1, #logs - maxLogs + 1)
    local row = 18
    if #logs == 0 then
      ui.dimText(rx, row, "(No recent log entries.)", rw)
    else
      for i = startIdx, #logs do
        if row <= panelH then
          ui.dimText(rx, row, "> " .. tostring(logs[i]), rw)
          row = row + 1
        end
      end
    end

    if isColor and gpu then
      setCol(gpu, COLOR_BG, online and COLOR_OK or COLOR_WARN)
      gpu.set(rx + 24, 3, online and "LINKED" or "OFFLINE")
    end

    ui.footer(
      string.format("Channel: %s | Addr: %s", unit.viaTunnel and "LINKED-TUNNEL" or "WIRELESS-4810", (unit.addr or ""):sub(1, 13)),
      "[Spc]Hold/Res [P]Park [H]Abort [N]NewTask [D]Dump [R]Name [Q]Back"
    )

    local k = ui.waitKey(1.0)
    if k == "q" or k == "back" then
      return
    elseif k == "space" then
      sound.confirm()
      if st == "HOLD" or st == "PAUSED" then
        ctx.sendCmd(unit, { cmd = "RESUME" })
      elseif t.active then
        ctx.sendCmd(unit, { cmd = "HOLD" })
      elseif (t.qLen or 0) > 0 then
        ctx.sendCmd(unit, { cmd = "RUN_QUEUE" })
      end
    elseif k == "p" then
      sound.confirm()
      ctx.sendCmd(unit, { cmd = "PAUSE" })
    elseif k == "h" then
      local c = ui.modal("CONFIRM ABORT", {
        "Abort active task on " .. (unit.name or "robot") .. "?",
        "Robot will return to Home (0,0,0).",
      }, { "ABORT TASK", "CANCEL" })
      if c == 1 then
        sound.alert()
        ctx.sendCmd(unit, { cmd = "ABORT" })
      end
    elseif k == "d" then
      sound.confirm()
      ctx.sendCmd(unit, { cmd = t.active and "SERVICE" or "DUMP" })
    elseif k == "n" then
      sound.confirm()
      promptRemoteTaskModal(ui, sound, unit, ctx.sendCmd)
    elseif k == "r" then
      sound.confirm()
      promptRenameModal(ui, sound, unit, ctx.sendCmd, ctx.saveFleet)
    elseif k == "g" then
      ctx.pingUnit(unit)
    end
  end
end

-- Draw Fleet Overview Panel inside COMPLEX main dashboard
function M.drawFleetView(ctx, selIdx)
  local ui = ctx.ui
  local gpu = ui.getGpu()
  local isColor = ui.isColor()
  local w, h = ui.size()
  local list = ctx.getUnitList()
  local pendingCount = ctx.getPendingPairCount()

  local boxY = 3
  local boxH = h - 4
  ui.box(1, boxY, w, boxH, string.format("CONNECTED ROBOTS FLEET (%d PAIRED%s)",
    #list, pendingCount > 0 and string.format(" | %d PAIR REQUEST!", pendingCount) or ""))

  -- Table column header
  ui.dimText(3, boxY + 1,
    padRight("  CALLSIGN", 18) ..
    padRight("TYPE", 8) ..
    padRight("STATE", 12) ..
    padRight("BAT", 7) ..
    padRight("TOOL", 14) ..
    padRight("TASK / PASS", 22) ..
    "POSITION", w - 4)
  ui.hline(1, boxY + 2, w)

  if #list == 0 then
    ui.text(4, boxY + 5, "No robots paired yet.", false, w - 8)
    ui.dimText(4, boxY + 7, "How to connect a robot (Bluetooth-style):", w - 8)
    ui.dimText(4, boxY + 8, "  1. On Robot: open [LINK/TOOLS] -> [PAIR WITH BASE PC]", w - 8)
    ui.dimText(4, boxY + 9, "  2. On this PC: verify 4-digit PIN popup and press [ACCEPT]", w - 8)
  else
    local maxRows = boxH - 5
    local startIdx = math.max(1, math.min(selIdx - math.floor(maxRows / 2), #list - maxRows + 1))
    for i = 1, math.min(#list, maxRows) do
      local idx = startIdx + i - 1
      local u = list[idx]
      local t = u.telem or {}
      local online = (computer.uptime() - (u.lastSeen or -999)) <= ctx.cfg.offlineTimeoutSec
      local st = online and (t.st or "IDLE") or "OFFLINE"
      local pStr = t.active and string.format("%s (P%d)", t.task or "RUN", t.pIdx or 1) or (t.task or "IDLE")
      local posStr = string.format("X:%d Y:%d Z:%d", t.x or 0, t.y or 0, t.z or 0)

      local rowStr =
        (idx == selIdx and "> " or "  ") ..
        padRight(u.name or "ROBOT", 16) ..
        padRight(t.unit or "DIGGER", 8) ..
        padRight(st, 12) ..
        padRight(string.format("%3d%%", t.bat or 0), 7) ..
        padRight(t.tool or "---", 14) ..
        padRight(pStr, 22) ..
        posStr

      local ry = boxY + 2 + i
      ui.text(3, ry, padRight(rowStr, w - 4), idx == selIdx, w - 4)

      if isColor and gpu and idx ~= selIdx then
        setCol(gpu, COLOR_BG, online and ((st == "DIGGING" and COLOR_ACCENT) or COLOR_OK) or COLOR_DIM)
        gpu.set(3 + 26, ry, padRight(st, 11))
      end
    end
  end
end

return M
