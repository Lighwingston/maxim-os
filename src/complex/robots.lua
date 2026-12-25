-- MAXIM-ELECTRONICS // COMPLEX — Connections & Unit Detail HUD v2.0
-- Industrial Yellow (#F5B800) & Critical Red (#EF4444) corporate design.
-- Square solid-block Zone Map (clean solid tiles, crisp black/red unit square, zero noisy symbols!).

local computer = require("computer")
local tasks = require("tasks")

local M = {}

local C_BG        = 0x000000
local C_BAR_BG    = 0x16140D
local C_FG        = 0xE6E6E6
local C_DIM       = 0x7A7A7A
local C_YELLOW    = 0xF5B800
local C_OK        = 0x22C55E
local C_ERR       = 0xEF4444
local C_ERR_BG    = 0x2A0909
local C_AREA_TODO = 0x1E56C8 -- Active unmined zone (clean solid blue squares)
local C_AREA_DONE = 0x0C234E -- Cleared zone (deep navy solid squares)
local C_AREA_DARK = 0x3C3C3C -- Not seen yet by the robot's scanner
local C_AREA_OUT  = 0x090909 -- Outside task bounds
local C_HOME_SQ   = 0xF5B800 -- Dock (0,0,0) solid industrial yellow square
local C_UNIT_SQ   = 0x000000 -- Robot position: clean solid black square (with red fallback if outside zone)
local C_UNIT_OUT  = 0xEF4444 -- Robot square when parked outside blue zone (red square)

local function padRight(s, w)
  s = tostring(s or "")
  if #s >= w then return s:sub(1, w) end
  return s .. string.rep(" ", w - #s)
end

local function setCol(gpu, bg, fg)
  if gpu.getBackground() ~= bg then gpu.setBackground(bg) end
  if gpu.getForeground() ~= fg then gpu.setForeground(fg) end
end

local function getAlertInfo(unit, online)
  local t = unit.telem or {}
  local st = online and (t.st or "IDLE") or "OFFLINE"
  if not online then return "OFFLINE", t.st == "SWITCHED OFF" and "BATTERY EMPTY: SWITCHED ITSELF OFF" or "UNIT SIGNAL LOST", true end
  if st == "NO CHEST" or st == "NO CHEST!" then return "ALERT", "DOCK CONTAINER MISSING", true end
  if st == "CHEST FULL" or st == "CHEST FULL!" then return "ALERT", "DOCK CONTAINER FULL", true end
  if st == "TOOL LOW" or st == "TOOL LOW!" then return "ALERT", "TOOL CRITICAL / MISSING", true end
  if (t.bat or 100) <= 18 then return "WARN", "LOW POWER (" .. (t.bat or 0) .. "%)", true end
  if (t.toolPct or 100) <= 10 and (t.toolPct or 100) > 0 then return "WARN", "LOW TOOL DURABILITY", true end
  return nil, nil, false
end

-- The robot reports its serpentine variant (pk); the very same plan is rebuilt here once per change.
local mapPlan, mapKey = nil, nil
local function isBlockClearedInPass(t, bx, bz)
  if not t.active or (t.pSteps or 0) <= 0 then return false end
  if (t.pDone or 0) >= t.pSteps then return true end
  local b = { minX = t.minX or 0, maxX = t.maxX or 0, minZ = t.minZ or 0, maxZ = t.maxZ or 0 }
  if b.maxX < b.minX or b.maxZ < b.minZ then return false end
  local key = table.concat({ b.minX, b.maxX, b.minZ, b.maxZ, t.aoe or 1, t.pk or 1 }, ":")
  if key ~= mapKey then
    mapPlan, mapKey = tasks.planFromBounds(b, t.aoe or 1, nil, nil, nil, t.pk or 1), key
  end
  return tasks.isCleared(mapPlan, t.lIdx or 0, t.sIdx or 0, bx, bz)
end

-- What the robot has seen of this layer: 0 = nothing yet, 1 = air or dug, 2 = blocks (nil = robot sends no picture)
local function seenState(t, xLo, xHi, zLo, zHi)
  if not t.active or type(t.sm) ~= "string" or not t.sq then return nil end
  local q, x0, z0 = t.sq, t.minX or 0, t.minZ or 0
  local nz = math.floor(((t.maxZ or 0) - z0) / q) + 1
  local best = 0
  for x = math.floor((math.max(xLo, x0) - x0) / q), math.floor((math.min(xHi, t.maxX or 0) - x0) / q) do
    for z = math.floor((math.max(zLo, z0) - z0) / q), math.floor((math.min(zHi, t.maxZ or 0) - z0) / q) do
      local p = x * nz + z
      local c = (string.byte(t.sm, math.floor(p / 3) + 1) or 97) - 97
      best = math.max(best, math.floor(c / 3 ^ (p % 3)) % 3)
    end
  end
  return best
end

-- Square solid-block Zone Map (2-char cells `"  "` so each block renders as a true 1:1 square!)
local function drawTaskAreaMap(ui, unit, mx, my, mw, mh, danger)
  local gpu = ui.getGpu()
  if not gpu or mw < 8 or mh < 6 then return end
  local isColor = ui.isColor()
  local t = unit.telem or {}

  local eye = t.active and t.eye or nil
  ui.box(mx, my, mw, mh, "ZONE MAP" .. (eye and (eye > 0 and (" | SEES " .. eye .. " BLOCKS") or " | BLIND: NO GEOLYZER") or ""), danger and C_ERR or nil)
  local innerX, innerY = mx + 2, my + 1
  local innerW, innerH = mw - 4, mh - 3

  local minX, maxX = t.minX or 0, t.maxX or 0
  local minZ, maxZ = t.minZ or 0, t.maxZ or 0
  local rx, rz = t.x or 0, t.z or 0
  local hasArea = t.active or (maxX > minX) or (maxZ > minZ)

  local viewMinX = math.min(minX, 0, rx)
  local viewMaxX = math.max(maxX, 0, rx)
  local viewMinZ = math.min(minZ, 0, rz)
  local viewMaxZ = math.max(maxZ, 0, rz)
  if not hasArea then
    viewMinX, viewMaxX, viewMinZ, viewMaxZ = -2, 13, -2, 13
  end

  -- Always enforce square aspect: 2 horizontal terminal chars = 1 vertical row = 1 square block!
  local cellW = 2
  local maxCols = math.max(1, math.floor(innerW / cellW))
  local maxRows = math.max(1, innerH)
  local spanX = viewMaxX - viewMinX + 1
  local spanZ = viewMaxZ - viewMinZ + 1
  -- Uniform scale step across both X and Z so square zones stay true squares (never stretched rectangles!)
  local step = math.max(1, math.ceil(spanX / maxRows), math.ceil(spanZ / maxCols))

  local gridRows = math.min(maxRows, math.ceil(spanX / step))
  local gridCols = math.min(maxCols, math.ceil(spanZ / step))
  local startX = innerX + math.floor((innerW - (gridCols * cellW)) / 2)
  local startY = innerY + math.floor((innerH - gridRows) / 2)

  for r = 0, gridRows - 1 do
    local bxHi = viewMaxX - (r * step)
    local bxLo = math.max(viewMinX, bxHi - step + 1)
    local sy = startY + r

    for c = 0, gridCols - 1 do
      local bzLo = viewMinZ + (c * step)
      local bzHi = math.min(viewMaxZ, bzLo + step - 1)
      local sx = startX + (c * cellW)

      local hasRobot = (rx >= bxLo and rx <= bxHi and rz >= bzLo and rz <= bzHi)
      local hasHome = (0 >= bxLo and 0 <= bxHi and 0 >= bzLo and 0 <= bzHi)
      local inTask = hasArea and (bxHi >= minX and bxLo <= maxX and bzHi >= minZ and bzLo <= maxZ)

      if hasRobot then
        -- Clean solid square block for the robot (no weird "@^" glyphs!)
        if isColor then
          setCol(gpu, inTask and C_UNIT_SQ or C_UNIT_OUT, C_UNIT_OUT)
          gpu.set(sx, sy, "  ")
        else
          setCol(gpu, 0xFFFFFF, 0x000000)
          gpu.set(sx, sy, "  ")
        end
      elseif hasHome then
        if isColor then
          setCol(gpu, C_HOME_SQ, 0x000000)
          gpu.set(sx, sy, "  ")
        else
          setCol(gpu, 0x000000, 0xFFFFFF)
          gpu.set(sx, sy, "[]")
        end
      elseif inTask then
        local seen = seenState(t, bxLo, bxHi, bzLo, bzHi) or (isBlockClearedInPass(t, bxLo, bzLo) and 1 or 2)
        -- Frame of the visible square: cells that hold its border, drawn as brackets on top of the cell
        local edge = eye and eye > 0 and bxHi >= rx - eye and bxLo <= rx + eye and bzHi >= rz - eye and bzLo <= rz + eye
          and (bxLo <= rx - eye or bxHi >= rx + eye or bzLo <= rz - eye or bzHi >= rz + eye)
        if isColor then
          setCol(gpu, seen == 0 and C_AREA_DARK or seen == 1 and C_AREA_DONE or C_AREA_TODO, C_FG)
          gpu.set(sx, sy, edge and "::" or "  ")
        else
          setCol(gpu, 0x000000, 0xFFFFFF)
          gpu.set(sx, sy, edge and "::" or seen == 0 and "??" or seen == 1 and ". " or "##")
        end
      else
        setCol(gpu, isColor and C_AREA_OUT or C_BG, C_BG)
        gpu.set(sx, sy, "  ")
      end
    end
  end

  -- Clean swatch legend at bottom of Zone Map
  local legY = my + mh - 2
  setCol(gpu, C_BG, C_DIM)
  gpu.set(mx + 2, legY, padRight("", mw - 4))
  if isColor then
    local x, right = mx + 2, mx + mw - 2
    local function item(bg, sym, label)
      if x + 2 + #label > right then return end
      setCol(gpu, bg, C_FG); gpu.set(x, legY, sym)
      setCol(gpu, C_BG, C_DIM); gpu.set(x + 2, legY, label)
      x = x + 2 + #label
    end
    item(C_AREA_TODO, "  ", " Dig ")
    item(C_AREA_DONE, "  ", " Clear ")
    if t.sm then item(C_AREA_DARK, "  ", " Unseen "); item(C_BG, "::", " Sight ") end
    item(C_UNIT_SQ, "[]", " Unit ")
    item(C_HOME_SQ, "  ", " Dock ")
    if step > 1 then item(C_BG, "1:", step .. " ") end
  else
    ui.dimText(mx + 2, legY, "## Dig  . Clear  ?? Unseen  :: Sight", mw - 4)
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
      { key = "width",  label = "Length (X)", val = string.format("< %3d >", draft.width) },
      { key = "length", label = "Width  (Z)", val = string.format("< %3d >", draft.length) },
    }
    if isRoom then
      table.insert(fields, { key = "height",   label = "Height (Y)", val = string.format("< %3d >", draft.height) })
      table.insert(fields, { key = "vertical", label = "Direction",  val = draft.vertical == "down" and "< DOWN >" or "< UP >" })
    end
    table.insert(fields, { key = "startY", label = "Start Y",    val = string.format("< %3d >", draft.startY) })
    table.insert(fields, { key = "origin", label = "Origin",     val = "< " .. tasks.originLabel(draft.origin) .. " >" })
    table.insert(fields, { key = "aoe",    label = "Tool AoE",   val = "< " .. string.upper(draft.aoeMode) .. " >" })
    table.insert(fields, { key = "trash",  label = "Keep Loot",  val = draft.trashJunk and "< ORES + LIST >" or "< EVERYTHING >" })

    local actionRow = #fields + 1
    if sel > actionRow then sel = actionRow end

    ui.box(bx, by, bw, bh, "ASSIGN TASK // " .. (unit.name or "UNIT") .. " | SHIFT = x10")
    for i = 1, #fields do
      ui.menuRow(bx + 2, by + 1 + i, bw - 4, fields[i].label, fields[i].val, sel == i, 12)
    end

    local btnY = by + bh - 2
    local btns = { "DISPATCH", "QUEUE", "CANCEL" }
    local cx = bx + 3
    for i = 1, #btns do
      local lbl = "[ " .. btns[i] .. " ]"
      if ui.isColor() and sel == actionRow and btnSel == i then
        ui.colorText(cx, btnY, lbl, 0x000000, C_YELLOW)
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
        if fk == "width" or fk == "length" or fk == "height" or fk == "startY" then d = d * ui.step() end
        if fk == "mode" then draft.mode = isRoom and "quarry" or "room"
        elseif fk == "width" then draft.width = math.max(1, math.min(128, draft.width + d))
        elseif fk == "length" then draft.length = math.max(1, math.min(128, draft.length + d))
        elseif fk == "height" then draft.height = math.max(1, math.min(128, draft.height + d))
        elseif fk == "vertical" then draft.vertical = (draft.vertical == "down") and "up" or "down"
        elseif fk == "startY" then draft.startY = math.max(-60, math.min(0, draft.startY + d))
        elseif fk == "origin" then draft.origin = cycle(tasks.ORIGINS, draft.origin, d)
        elseif fk == "aoe" then draft.aoeMode = cycle(AOE_MODES, draft.aoeMode, d)
        elseif fk == "trash" then draft.trashJunk = not draft.trashJunk end
      end
    elseif k == "[" or k == "]" then
      if sel < actionRow then
        local d = (k == "[") and -8 or 8
        local fk = fields[sel].key
        if fk == "width" then draft.width = math.max(1, math.min(128, draft.width + d))
        elseif fk == "length" then draft.length = math.max(1, math.min(128, draft.length + d))
        elseif fk == "height" then draft.height = math.max(1, math.min(128, draft.height + d)) end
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
    ui.colorText(bx + 2, by + 4, " " .. padRight(buf .. "_", bw - 6), 0x000000, C_YELLOW, bw - 4)
    ui.dimText(bx + 2, by + 6, "[Enter] Save  [Bksp] Del  [Esc] Cancel", bw - 4)
    local k = ui.waitKey(0.5, true)
    if k == "enter" then
      if #buf > 0 then
        unit.name = buf
        if unit.telem then unit.telem.name = buf end
        saveFleetFn()
        sendCmdFn(unit, { cmd = "RENAME", name = buf })
        sound.confirm()
      end
      return
    elseif k == "esc" then
      return
    elseif k == "back" then
      if #buf > 0 then buf = buf:sub(1, #buf - 1) end
    elseif k and #k == 1 and #buf < 16 then
      buf = buf .. string.upper(k)
    end
  end
end

function M.showUnitDetail(ctx, unit)
  local ui, sound = ctx.ui, ctx.sound
  ctx.pingUnit(unit, true)
  local needFullClear = true
  local dirty = true
  local lastOnline = nil
  local lastPing = computer.uptime()
  local hitBtns = {}

  while true do
    if ctx.checkIncomingPairModal() then needFullClear = true; dirty = true end
    local now = computer.uptime()
    if (now - lastPing) >= 4.0 then
      lastPing = now
      ctx.pingUnit(unit, false)
    end
    if ctx.consumeDirty and ctx.consumeDirty() then dirty = true end

    local online = (now - (unit.lastSeen or -999)) <= ctx.cfg.offlineTimeoutSec
    if online ~= lastOnline then lastOnline = online; dirty = true end

    local t = unit.telem or {}
    local st = online and (t.st or "IDLE") or "OFFLINE"

    if dirty or needFullClear then
      if needFullClear then ui.clear(); needFullClear = false end
      dirty = false
      hitBtns = {}

      local w, h = ui.size()
      local alertTag, alertMsg, hasAlert = getAlertInfo(unit, online)

      ui.header("CONNECTIONS // " .. (unit.name or unit.addr:sub(1, 6)),
        string.format("%s  |  PWR %3d%%", st, t.bat or 0))

      local mapW = math.max(30, math.floor(w * 0.56))
      local rightX = mapW + 1
      local rightW = w - mapW
      local panelH = h - 3

      drawTaskAreaMap(ui, unit, 1, 2, mapW, panelH, hasAlert and alertTag ~= "WARN")

      ui.box(rightX, 2, rightW, panelH, "TELEMETRY", (hasAlert and alertTag ~= "WARN") and C_ERR or nil)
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

      local rowY = 3
      if hasAlert then
        local isCrit = (alertTag ~= "WARN")
        ui.badge(rx, rowY, "!", isCrit and 0xFFFFFF or 0x000000, isCrit and C_ERR or C_YELLOW)
        ui.colorText(rx + 4, rowY, padRight(" " .. alertMsg, rw - 4), isCrit and 0xFCA5A5 or C_YELLOW, isCrit and C_ERR_BG or C_BAR_BG, rw - 4)
        rowY = rowY + 2
      end

      local stColor = (not online and C_ERR) or ((st == "DIGGING" or st == "MOVING" or st == "SCOUTING" or st == "FLUIDS") and C_YELLOW) or C_OK
      ui.text(rx, rowY, "Unit  : " .. padRight(unit.name or "UNIT", 16), false, rw)
      ui.colorText(rx + 25, rowY, "[" .. st .. "]", stColor, C_BG, math.max(0, rw - 25))
      ui.text(rx, rowY + 1, string.format("Task  : %s", t.task or "NONE"), false, rw)
      ui.text(rx, rowY + 2, string.format("Coords: X:%-4d Y:%-4d Z:%-4d", t.x or 0, t.y or 0, t.z or 0), false, rw)
      ui.text(rx, rowY + 3, string.format("Power : %3d%%      Tool : %s", t.bat or 0, t.tool or "---"), false, rw)
      ui.text(rx, rowY + 4, string.format("Cargo : %2d free   Dug  : %-6d Trips:%d", t.free or 0, t.dug or 0, t.trips or 0), false, rw)

      local barW = math.max(8, rw - 16)
      local pRow = rowY + 6
      ui.text(rx, pRow,     string.format("Pass %2d:", pIdx), false, 8)
      ui.progressBar(rx + 8, pRow, barW, passRatio)
      ui.text(rx, pRow + 1, "Total  :", false, 8)
      ui.progressBar(rx + 8, pRow + 1, barW, totalRatio)
      ui.dimText(rx, pRow + 2, string.format("Remaining: ~%d blk  |  Pass %d/%d", remBlocks, pIdx, pTot), rw)

      local ctlH = pRow + 4
      ui.hline(rightX, ctlH, rightW, "CONTROLS")
      local btns1 = {
        { key = "space", lbl = (st == "HOLD" or st == "PAUSED") and "[Spc] RESUME" or "[Spc] HOLD", fg = C_YELLOW },
        { key = "p",     lbl = "[P] DOCK",   fg = C_YELLOW },
        { key = "h",     lbl = "[H] ABORT",  fg = C_ERR },
      }
      local btns2 = {
        { key = "n", lbl = "[N] TASK",   fg = C_FG },
        { key = "d", lbl = "[D] DUMP",   fg = C_FG },
        { key = "r", lbl = "[R] RENAME", fg = C_FG },
      }
      local function drawBtnRow(yPos, list)
        local cx = rx
        for i = 1, #list do
          local b = list[i]
          ui.colorText(cx, yPos, b.lbl, b.fg, C_BAR_BG, rw - (cx - rx))
          table.insert(hitBtns, { y = yPos, x1 = cx, x2 = cx + #b.lbl - 1, key = b.key })
          cx = cx + #b.lbl + 2
        end
      end
      drawBtnRow(ctlH + 1, btns1)
      drawBtnRow(ctlH + 2, btns2)

      local logH = ctlH + 4
      ui.hline(rightX, logH, rightW, "LOG")
      local logs = t.logs or {}
      local maxLogs = (2 + panelH - 2) - (logH + 1)
      local startIdx = math.max(1, #logs - maxLogs + 1)
      local lRow = logH + 1
      if #logs == 0 then
        ui.dimText(rx, lRow, "No entries.", rw)
      else
        for i = startIdx, #logs do
          if lRow <= panelH then
            ui.dimText(rx, lRow, "> " .. tostring(logs[i]), rw)
            lRow = lRow + 1
          end
        end
      end

      ui.footer(
        string.format("LINK: %s  |  ID: %s", unit.viaTunnel and "TUNNEL" or "WIRELESS", (unit.addr or ""):sub(1, 13)),
        "[Spc]Hold/Res [P]Dock [H]Abort [N]Task [D]Dump [R]Rename [G]Ping [Q]Back"
      )
    end

    local k, tx, ty = ui.waitKey(1.0)
    if k ~= nil then dirty = true end
    if k == "touch" then
      for i = 1, #hitBtns do
        local hb = hitBtns[i]
        if ty == hb.y and tx >= hb.x1 and tx <= hb.x2 then k = hb.key; break end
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
      if ui.modal("ABORT OPERATION", { "Halt active task on " .. (unit.name or "unit") .. "?", "Unit will return to dock." }, { "ABORT", "CANCEL" }, nil, { danger = true }) == 1 then
        sound.alert(); ctx.sendCmd(unit, { cmd = "ABORT" })
      end
      needFullClear = true
    elseif k == "d" then
      sound.confirm(); ctx.sendCmd(unit, { cmd = t.active and "SERVICE" or "DUMP" })
    elseif k == "n" then
      sound.confirm(); promptRemoteTaskModal(ui, sound, unit, ctx.sendCmd); needFullClear = true
    elseif k == "r" then
      sound.confirm(); promptRenameModal(ui, sound, unit, ctx.sendCmd, ctx.saveFleet); needFullClear = true
    elseif k == "g" then
      sound.confirm(); ctx.pingUnit(unit, true)
    end
  end
end

-- Clean corporate Connections list: shows ONLY connected units, status/alert badge, and active task.
function M.drawConnectionsView(ctx, selIdx)
  local ui = ctx.ui
  local w, h = ui.size()
  local list = ctx.getUnitList()
  local boxY, boxH = 3, h - 4
  local rowMap = {}

  ui.box(1, boxY, w, boxH, string.format("CONNECTIONS (%d)", #list))

  local colUnitW = math.max(22, math.floor((w - 6) * 0.34))
  local colStatW = 16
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
    local alertTag, _, hasAlert = getAlertInfo(u, online)
    local taskStr = t.active and string.format("%s  [P%d]", t.task or "ACTIVE", t.pIdx or 1) or (t.task or "IDLE")
    local ry = boxY + 2 + i
    rowMap[ry] = idx

    local statText = hasAlert and ("[!]" .. " " .. st) or (" *  " .. st)
    local line = (idx == selIdx and "> " or "  ") ..
      padRight(u.name or "UNIT", colUnitW - 2) ..
      padRight(statText, colStatW) ..
      padRight(taskStr, colTaskW)

    if idx == selIdx then
      ui.colorText(3, ry, padRight(line, w - 4), 0x000000, (hasAlert and alertTag ~= "WARN") and C_ERR or C_YELLOW, w - 4)
    else
      ui.text(3, ry, padRight(line, w - 4), false, w - 4)
      if ui.isColor() then
        local stX = 3 + colUnitW
        if hasAlert then
          local isCrit = (alertTag ~= "WARN")
          ui.badge(stX, ry, "!", isCrit and 0xFFFFFF or 0x000000, isCrit and C_ERR or C_YELLOW)
          ui.colorText(stX + 4, ry, padRight(st, colStatW - 5), isCrit and C_ERR or C_YELLOW, C_BG)
        else
          local stCol = (st == "DIGGING" or st == "MOVING" or st == "SCOUTING" or st == "FLUIDS") and C_YELLOW or C_OK
          ui.colorText(stX + 1, ry, "*", stCol, C_BG)
          ui.colorText(stX + 4, ry, padRight(st, colStatW - 5), stCol, C_BG)
        end
      end
    end
  end

  return rowMap
end

return M
