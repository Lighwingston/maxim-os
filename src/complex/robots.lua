-- MAXIM-ELECTRONICS // COMPLEX — Connections & Unit Control Module v1.1
-- Corporate Tier 3 UI: Connections list (unit + task) and Unit Detail HUD (blue block map + red dot, logs, controls).

local computer = require("computer")
local tasks = require("tasks")

local M = {}

local C_BG        = 0x000000
local C_PANEL_BG  = 0x060B14
local C_FG        = 0xE2E8F0
local C_DIM       = 0x64748B
local C_BORDER    = 0x3B4A62
local C_BRAND     = 0x38BDF8
local C_SEL_BG    = 0x1D4ED8
local C_SEL_FG    = 0xFFFFFF
local C_OK        = 0x22C55E
local C_AMBER     = 0xF59E0B
local C_ERR       = 0xEF4444
local C_AREA_TODO = 0x1E56C8
local C_AREA_DONE = 0x0B2252
local C_AREA_OUT  = 0x080D16
local C_ROBOT_DOT = 0xFF2222

local function padRight(s, w)
  s = tostring(s or "")
  if #s >= w then return s:sub(1, w) end
  return s .. string.rep(" ", w - #s)
end

local function setCol(gpu, bg, fg)
  if gpu.getBackground() ~= bg then gpu.setBackground(bg) end
  if gpu.getForeground() ~= fg then gpu.setForeground(fg) end
end

local function isBlockClearedInPass(t, bx, bz)
  if not t or not t.active then return false end
  local minX, maxX = t.minX or 0, t.maxX or 0
  local minZ, maxZ = t.minZ or 0, t.maxZ or 0
  local w, l = maxX - minX + 1, maxZ - minZ + 1
  if w <= 0 or l <= 0 then return false end
  local pSteps, pDone = t.pSteps or 0, t.pDone or 0
  if pSteps <= 0 then return false end
  if pDone >= pSteps then return true end

  local axis = (w >= l) and "x" or "z"
  local laneMin = (axis == "x") and minZ or minX
  local laneMax = (axis == "x") and maxZ or maxX
  local stepMin = (axis == "x") and minX or minZ
  local stepMax = (axis == "x") and maxX or maxZ
  local effAoe = (t.aoe == 3 and (laneMax - laneMin + 1) >= 3 and (stepMax - stepMin + 1) >= 3) and 3 or 1
  local lanes = tasks.planLanes(laneMin, laneMax, effAoe)
  local walkMin = (effAoe == 3) and (stepMin + 1) or stepMin
  local walkMax = (effAoe == 3) and (stepMax - 1) or stepMax
  local startRevLane = math.abs(lanes[#lanes]) < math.abs(lanes[1])
  local startRevStep = math.abs(walkMax) < math.abs(walkMin)

  local flipPass = (((t.pIdx or 1) % 2) == 0)
  local revLane = flipPass and (not startRevLane) or startRevLane
  local crossCoord = (axis == "x") and bz or bx
  local stepCoord = (axis == "x") and bx or bz
  local curLane, curStep, laneCount = t.lIdx or 0, t.sIdx or 0, #lanes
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

local function drawTaskAreaMap(ui, unit, mx, my, mw, mh)
  local gpu = ui.getGpu()
  if not gpu or mw < 8 or mh < 6 then return end
  local isColor = ui.isColor()
  local t = unit.telem or {}

  ui.box(mx, my, mw, mh, "ZONE MAP")
  local innerX, innerY = mx + 2, my + 1
  local innerW, innerH = mw - 4, mh - 3

  local minX, maxX = t.minX or 0, t.maxX or 0
  local minZ, maxZ = t.minZ or 0, t.maxZ or 0
  local rx, rz = t.x or 0, t.z or 0

  local viewMinX = math.min(minX, 0, rx)
  local viewMaxX = math.max(maxX, 0, rx)
  local viewMinZ = math.min(minZ, 0, rz)
  local viewMaxZ = math.max(maxZ, 0, rz)
  if not t.active and maxX == 0 and minX == 0 and maxZ == 0 and minZ == 0 then
    viewMinX, viewMaxX, viewMinZ, viewMaxZ = -2, 13, -2, 13
  end

  local spanX = viewMaxX - viewMinX + 1
  local spanZ = viewMaxZ - viewMinZ + 1
  local cellW = ((spanZ * 2) <= innerW) and 2 or 1
  local stepX = math.max(1, math.ceil(spanX / math.max(1, innerH)))
  local stepZ = math.max(1, math.ceil(spanZ / math.max(1, math.floor(innerW / cellW))))

  local gridCols = math.min(math.floor(innerW / cellW), math.ceil(spanZ / stepZ))
  local gridRows = math.min(innerH, math.ceil(spanX / stepX))
  local startX = innerX + math.floor((innerW - (gridCols * cellW)) / 2)
  local startY = innerY + math.floor((innerH - gridRows) / 2)

  for r = 0, gridRows - 1 do
    local bxHi = viewMaxX - (r * stepX)
    local bxLo = math.max(viewMinX, bxHi - stepX + 1)
    local sy = startY + r

    for c = 0, gridCols - 1 do
      local bzLo = viewMinZ + (c * stepZ)
      local bzHi = math.min(viewMaxZ, bzLo + stepZ - 1)
      local sx = startX + (c * cellW)

      local hasRobot = (rx >= bxLo and rx <= bxHi and rz >= bzLo and rz <= bzHi)
      local hasHome = (0 >= bxLo and 0 <= bxHi and 0 >= bzLo and 0 <= bzHi)
      local inTask = (t.active or (maxX > minX or maxZ > minZ))
        and (bxHi >= minX and bxLo <= maxX and bzHi >= minZ and bzLo <= maxZ)

      if hasRobot then
        local scrArrow = ((t.dir == 0) and "^") or ((t.dir == 1) and ">") or ((t.dir == 2) and "v") or "<"
        setCol(gpu, isColor and C_ROBOT_DOT or 0xFFFFFF, isColor and 0xFFFFFF or 0x000000)
        gpu.set(sx, sy, (cellW == 2) and ("@" .. scrArrow) or "@")
      elseif hasHome then
        setCol(gpu, isColor and (inTask and C_AREA_TODO or C_BG) or 0x000000, isColor and C_AMBER or 0xFFFFFF)
        gpu.set(sx, sy, (cellW == 2) and "H " or "H")
      elseif inTask then
        local cleared = isBlockClearedInPass(t, bxLo, bzLo)
        if isColor then
          if cleared then
            setCol(gpu, C_AREA_DONE, 0x3A6EA5)
            gpu.set(sx, sy, (cellW == 2) and ". " or ".")
          else
            setCol(gpu, C_AREA_TODO, 0x7FB3FF)
            gpu.set(sx, sy, (cellW == 2) and "[]" or "#")
          end
        else
          setCol(gpu, 0x000000, 0xFFFFFF)
          gpu.set(sx, sy, cleared and ((cellW == 2) and ". " or ".") or ((cellW == 2) and "##" or "#"))
        end
      else
        setCol(gpu, isColor and C_AREA_OUT or 0x000000, isColor and 0x1E293B or 0xFFFFFF)
        gpu.set(sx, sy, (cellW == 2) and "  " or " ")
      end
    end
  end

  local legY = my + mh - 2
  setCol(gpu, C_BG, C_DIM)
  gpu.set(mx + 2, legY, padRight("", mw - 4))
  if isColor then
    setCol(gpu, C_AREA_TODO, 0xFFFFFF); gpu.set(mx + 2, legY, "[]")
    setCol(gpu, C_BG, C_DIM);           gpu.set(mx + 4, legY, " Pending ")
    setCol(gpu, C_AREA_DONE, 0x7FB3FF); gpu.set(mx + 13, legY, ". ")
    setCol(gpu, C_BG, C_DIM);           gpu.set(mx + 15, legY, " Cleared ")
    setCol(gpu, C_ROBOT_DOT, 0xFFFFFF); gpu.set(mx + 24, legY, "@^")
    setCol(gpu, C_BG, C_DIM);           gpu.set(mx + 26, legY, " Unit ")
    setCol(gpu, C_BG, C_AMBER);         gpu.set(mx + 32, legY, "H")
    setCol(gpu, C_BG, C_DIM);           gpu.set(mx + 33, legY, " Dock")
  else
    ui.dimText(mx + 2, legY, "## Pending  . Cleared  @ Unit  H Dock", mw - 4)
  end
end

local function promptRemoteTaskModal(ui, sound, unit, sendCmdFn)
  local draft = tasks.newTask({
    mode = "quarry", width = 16, length = 16, height = 6,
    startY = 0, vertical = "down", origin = "bot_left", aoeMode = "auto", trashJunk = true,
  })
  local sel, btnSel = 1, 1
  local AOE_MODES = { "auto", "3x3", "1x1" }
  local function cycle(list, cur, d)
    local idx = 1
    for i = 1, #list do if list[i] == cur then idx = i; break end end
    return list[(idx - 1 + d) % #list + 1]
  end

  while true do
    local w, h = ui.size()
    local bw, bh = math.min(w - 6, 50), 16
    local bx, by = math.floor((w - bw) / 2) + 1, math.floor((h - bh) / 2) + 1

    local isRoom = (draft.mode == "room")
    local fields = {
      { key = "mode",   label = "Mode",       val = isRoom and "< ROOM >" or "< QUARRY >" },
      { key = "width",  label = "Length (X)", val = string.format("< %2d >", draft.width) },
      { key = "length", label = "Width  (Z)", val = string.format("< %2d >", draft.length) },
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

    ui.box(bx, by, bw, bh, "ASSIGN TASK // " .. (unit.name or "UNIT"))
    for i = 1, #fields do
      ui.menuRow(bx + 2, by + 1 + i, bw - 4, fields[i].label, fields[i].val, sel == i, 12)
    end

    local btnY = by + bh - 2
    local btns = { "DISPATCH", "QUEUE", "CANCEL" }
    local cx = bx + 3
    for i = 1, #btns do
      local lbl = "[ " .. btns[i] .. " ]"
      if ui.isColor() and sel == actionRow and btnSel == i then
        ui.colorText(cx, btnY, lbl, C_SEL_FG, C_SEL_BG)
      else
        ui.text(cx, btnY, lbl, sel == actionRow and btnSel == i)
      end
      cx = cx + #lbl + 2
    end

    local k = ui.waitKey(0.5)
    if k == "up" then sel = (sel - 2) % actionRow + 1
    elseif k == "down" then sel = sel % actionRow + 1
    elseif k == "left" or k == "right" then
      local d = (k == "left") and -1 or 1
      if sel == actionRow then btnSel = (btnSel - 1 + d) % #btns + 1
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
      if sel < actionRow then sel, btnSel = actionRow, 1
      else
        sound.confirm()
        if btnSel == 1 then sendCmdFn(unit, { cmd = "START_TASK", task = draft }); return true
        elseif btnSel == 2 then sendCmdFn(unit, { cmd = "QUEUE_TASK", task = draft }); return true
        else return false end
      end
    elseif k == "q" or k == "back" then return false end
  end
end

local function promptRenameModal(ui, sound, unit, sendCmdFn, saveFleetFn)
  local buf = tostring(unit.name or "DIGGER-01")
  local w, h = ui.size()
  local bw, bh = math.min(w - 6, 42), 8
  local bx, by = math.floor((w - bw) / 2) + 1, math.floor((h - bh) / 2) + 1

  while true do
    ui.box(bx, by, bw, bh, "RENAME UNIT")
    ui.text(bx + 2, by + 2, "Callsign (max 16):", false, bw - 4)
    ui.colorText(bx + 2, by + 4, " " .. padRight(buf .. "_", bw - 6), C_SEL_FG, C_SEL_BG, bw - 4)
    ui.dimText(bx + 2, by + 6, "[Enter] Save  [Bksp] Del  [Esc] Cancel", bw - 4)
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
      if #buf > 0 then buf = buf:sub(1, #buf - 1) else return end
    elseif k and #k == 1 and #buf < 16 then
      buf = buf .. string.upper(k)
    end
  end
end

function M.showUnitDetail(ctx, unit)
  local ui, sound = ctx.ui, ctx.sound
  ctx.pingUnit(unit)

  while true do
    ctx.checkIncomingPairModal()
    local w, h = ui.size()
    local t = unit.telem or {}
    local online = (computer.uptime() - (unit.lastSeen or -999)) <= ctx.cfg.offlineTimeoutSec
    local st = online and (t.st or "IDLE") or "OFFLINE"

    ui.clear()
    ui.header("CONNECTIONS // " .. (unit.name or unit.addr:sub(1, 6)),
      string.format("%s  |  BAT %3d%%", st, t.bat or 0))

    local mapW = math.max(30, math.floor(w * 0.56))
    local rightX = mapW + 1
    local rightW = w - mapW
    local panelH = h - 3

    drawTaskAreaMap(ui, unit, 1, 2, mapW, panelH)

    ui.box(rightX, 2, rightW, panelH, "TELEMETRY")
    local rx, rw = rightX + 2, rightW - 4

    local pSteps = math.max(1, t.pSteps or 1)
    local pDone = math.min(pSteps, t.pDone or 0)
    local passRatio = (t.active and (pDone / pSteps)) or 0
    local pIdx = t.pIdx or 1
    local pTot = math.max(pIdx, t.pTot or 1)
    local totalRatio = t.active and math.min(1, ((pIdx - 1) + passRatio) / math.max(1, pTot)) or 0

    local areaW = (t.maxX or 0) - (t.minX or 0) + 1
    local areaL = (t.maxZ or 0) - (t.minZ or 0) + 1
    local passBlocksEst = areaW * areaL * ((t.aoe == 3) and 3 or 1)
    local remBlocks = t.active and math.max(0, math.floor(passBlocksEst * (1 - passRatio) + 0.5)) or 0

    local stColor = (not online and C_ERR) or ((st == "DIGGING" or st == "MOVING") and C_AMBER) or C_OK
    ui.text(rx, 3, "Unit  : " .. padRight(unit.name or "UNIT", 16), false, rw)
    ui.colorText(rx + 25, 3, "[" .. st .. "]", stColor, C_BG, math.max(0, rw - 25))
    ui.text(rx, 4, string.format("Task  : %s", t.task or "NONE"), false, rw)
    ui.text(rx, 5, string.format("Coords: X:%-4d Y:%-4d Z:%-4d", t.x or 0, t.y or 0, t.z or 0), false, rw)
    ui.text(rx, 6, string.format("Power : %3d%%      Tool : %s", t.bat or 0, t.tool or "---"), false, rw)
    ui.text(rx, 7, string.format("Cargo : %2d free   Dug  : %-6d Trips:%d", t.free or 0, t.dug or 0, t.trips or 0), false, rw)

    local barW = math.max(8, rw - 16)
    ui.text(rx, 9,  string.format("Pass %2d:", pIdx), false, 8)
    ui.progressBar(rx + 8, 9, barW, passRatio)
    ui.text(rx, 10, "Total  :", false, 8)
    ui.progressBar(rx + 8, 10, barW, totalRatio)
    ui.dimText(rx, 11, string.format("Remaining: ~%d blk  |  Pass %d/%d", remBlocks, pIdx, pTot), rw)

    -- Clickable action buttons row
    ui.hline(rightX, 13, rightW, "CONTROLS")
    local btnRow1 = 14
    local btnRow2 = 15
    local btns1 = {
      { key = "space", lbl = (st == "HOLD" or st == "PAUSED") and "[Spc] RESUME" or "[Spc] HOLD" },
      { key = "p",     lbl = "[P] DOCK" },
      { key = "h",     lbl = "[H] ABORT" },
    }
    local btns2 = {
      { key = "n", lbl = "[N] TASK" },
      { key = "d", lbl = "[D] DUMP" },
      { key = "r", lbl = "[R] RENAME" },
    }
    local hitBtns = {}
    local function drawBtnRow(rowY, list)
      local cx = rx
      for i = 1, #list do
        local b = list[i]
        ui.colorText(cx, rowY, b.lbl, C_BRAND, C_PANEL_BG, rw - (cx - rx))
        table.insert(hitBtns, { y = rowY, x1 = cx, x2 = cx + #b.lbl - 1, key = b.key })
        cx = cx + #b.lbl + 2
      end
    end
    drawBtnRow(btnRow1, btns1)
    drawBtnRow(btnRow2, btns2)

    ui.hline(rightX, 17, rightW, "LOG")
    local logs = t.logs or {}
    local maxLogs = (2 + panelH - 2) - 18
    local startIdx = math.max(1, #logs - maxLogs + 1)
    local row = 18
    if #logs == 0 then
      ui.dimText(rx, row, "No entries.", rw)
    else
      for i = startIdx, #logs do
        if row <= panelH then
          ui.dimText(rx, row, "> " .. tostring(logs[i]), rw)
          row = row + 1
        end
      end
    end

    ui.footer(
      string.format("LINK: %s  |  ID: %s", unit.viaTunnel and "TUNNEL" or "WIRELESS", (unit.addr or ""):sub(1, 13)),
      "[Spc]Hold/Res [P]Dock [H]Abort [N]Task [D]Dump [R]Rename [Q]Back"
    )

    local k, tx, ty = ui.waitKey(1.0)
    if k == "touch" then
      for i = 1, #hitBtns do
        local hb = hitBtns[i]
        if ty == hb.y and tx >= hb.x1 and tx <= hb.x2 then
          k = hb.key; break
        end
      end
    end

    if k == "q" or k == "back" then return
    elseif k == "space" then
      sound.confirm()
      if st == "HOLD" or st == "PAUSED" then ctx.sendCmd(unit, { cmd = "RESUME" })
      elseif t.active then ctx.sendCmd(unit, { cmd = "HOLD" })
      elseif (t.qLen or 0) > 0 then ctx.sendCmd(unit, { cmd = "RUN_QUEUE" }) end
    elseif k == "p" then
      sound.confirm(); ctx.sendCmd(unit, { cmd = "PAUSE" })
    elseif k == "h" then
      if ui.modal("ABORT TASK", { "Abort active operation on " .. (unit.name or "unit") .. "?" }, { "ABORT", "CANCEL" }) == 1 then
        sound.alert(); ctx.sendCmd(unit, { cmd = "ABORT" })
      end
    elseif k == "d" then
      sound.confirm(); ctx.sendCmd(unit, { cmd = t.active and "SERVICE" or "DUMP" })
    elseif k == "n" then
      sound.confirm(); promptRemoteTaskModal(ui, sound, unit, ctx.sendCmd)
    elseif k == "r" then
      sound.confirm(); promptRenameModal(ui, sound, unit, ctx.sendCmd, ctx.saveFleet)
    elseif k == "g" then
      ctx.pingUnit(unit)
    end
  end
end

-- Clean corporate Connections list: shows ONLY connected units and their task!
-- Returns table of row hitboxes `{ rowY -> unitIdx }` for direct mouse/touch click.
function M.drawConnectionsView(ctx, selIdx)
  local ui = ctx.ui
  local w, h = ui.size()
  local list = ctx.getUnitList()
  local boxY, boxH = 3, h - 4
  local rowMap = {}

  ui.box(1, boxY, w, boxH, string.format("CONNECTIONS (%d)", #list))

  local colUnitW = math.max(22, math.floor((w - 6) * 0.34))
  local colStatW = 14
  local colTaskW = math.max(16, (w - 6) - colUnitW - colStatW)

  ui.dimText(3, boxY + 1,
    padRight("  UNIT", colUnitW) ..
    padRight("STATUS", colStatW) ..
    padRight("TASK", colTaskW), w - 4)
  ui.hline(1, boxY + 2, w)

  if #list == 0 then
    ui.dimText(4, boxY + 5, "No connected units.", w - 8)
    return rowMap
  end

  local maxRows = boxH - 5
  local startIdx = math.max(1, math.min(selIdx - math.floor(maxRows / 2), #list - maxRows + 1))

  for i = 1, math.min(#list, maxRows) do
    local idx = startIdx + i - 1
    local u = list[idx]
    local t = u.telem or {}
    local online = (computer.uptime() - (u.lastSeen or -999)) <= ctx.cfg.offlineTimeoutSec
    local st = online and (t.st or "IDLE") or "OFFLINE"
    local taskStr = t.active and string.format("%s  [P%d]", t.task or "ACTIVE", t.pIdx or 1) or (t.task or "IDLE")
    local ry = boxY + 2 + i
    rowMap[ry] = idx

    local line = (idx == selIdx and "> " or "  ") ..
      padRight(u.name or "UNIT", colUnitW - 2) ..
      padRight(st, colStatW) ..
      padRight(taskStr, colTaskW)

    if idx == selIdx then
      ui.colorText(3, ry, padRight(line, w - 4), C_SEL_FG, C_SEL_BG, w - 4)
    else
      ui.text(3, ry, padRight(line, w - 4), false, w - 4)
      if ui.isColor() then
        local stCol = (not online and C_ERR) or ((st == "DIGGING" or st == "MOVING") and C_AMBER) or C_OK
        ui.colorText(3 + colUnitW, ry, padRight(st, colStatW - 1), stCol, C_BG)
      end
    end
  end

  return rowMap
end

return M
