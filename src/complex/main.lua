-- MAXIM-ELECTRONICS // COMPLEX Base Control System v1.4
-- Modules: 1: CONNECTIONS | 2: UPDATES | 3: SETTINGS
-- Manual host discovery + Mutual Dual-PIN pairing + Flicker-free dirty-flag renderer.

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
local filesystem = require("filesystem")
local serialization = require("serialization")
local os = require("os")

local ui = require("ui")
local sound = require("sound")
local net = require("net")
local cfg = require("complex_config")
local connMod = require("complex_robots")

local C_BG     = 0x000000
local C_BAR_BG = 0x16140D
local C_YELLOW = 0xF5B800
local C_OK     = 0x22C55E
local C_ERR    = 0xEF4444
local C_DIM    = 0x7A7A7A
local C_FG     = 0xE6E6E6

local CONFIG_PATH = "/maxim/complex_config.lua"
local SESSION_ID = math.floor((computer.uptime() * 1000) % 1000000)
local fleetStore = { units = {} }
local pendingPairs = {}   -- { addr, modemAddr, viaTunnel, name, unit, nonce, bat, rxAt, r2bProof }
local activeSession = nil -- currently open dual-PIN modal session
local updateCache = nil
local uiDirty = true

local function saveConfig()
  local ok, s = pcall(serialization.serialize, cfg)
  if not ok or not s then return false end
  local tmp = CONFIG_PATH .. ".tmp"
  local f = io.open(tmp, "w")
  if not f then return false end
  f:write("return " .. s .. "\n")
  f:close()
  if filesystem.size(tmp) ~= #s + 8 then return false end -- disk full: keep the old file
  if filesystem.exists(CONFIG_PATH) then filesystem.remove(CONFIG_PATH) end
  return filesystem.rename(tmp, CONFIG_PATH)
end

local function getLocalVersionLabel()
  local ok, v = pcall(dofile, "/maxim/version.lua")
  return (ok and type(v) == "table" and v.label) or "BUILD ?"
end

local function withUpdater(fn)
  computer.freeMemory()
  local ok, upd = pcall(require, "updater")
  if not ok or not upd then return nil, "updater missing" end
  local r1, r2 = fn(upd)
  package.loaded["updater"] = nil
  computer.freeMemory()
  return r1, r2
end

local function refreshUpdateStatus()
  withUpdater(function(upd)
    local loc = upd.localVersion()
    local med = upd.checkMedia()
    local onl, err = upd.checkOnline()
    updateCache = {
      checkedAt = computer.uptime(),
      localVer = loc,
      mediaInfo = med,
      onlineInfo = onl,
      err = err,
      hasInternet = upd.hasInternet(),
      floppyMount = upd.findWritableFloppy(),
    }
  end)
  uiDirty = true
end

local function saveFleet()
  local diskTbl = { units = {} }
  for id, u in pairs(fleetStore.units) do
    diskTbl.units[id] = {
      id = id, addr = u.addr or id, modemAddr = u.modemAddr,
      name = u.name, unit = u.unit or "DIGGER",
      secret = u.secret, viaTunnel = u.viaTunnel == true,
    }
  end
  net.saveStore(diskTbl)
end

local function loadFleet()
  local raw = net.loadStore({ units = {} })
  fleetStore = { units = {} }
  if type(raw.units) == "table" then
    for id, u in pairs(raw.units) do
      if type(u) == "table" and u.secret then
        fleetStore.units[id] = {
          id = id,
          addr = u.addr or id,
          modemAddr = u.modemAddr,
          name = u.name or ("UNIT-" .. tostring(id):sub(1, 4):upper()),
          unit = u.unit or "DIGGER",
          secret = u.secret,
          viaTunnel = u.viaTunnel == true,
          lastSeen = -999,
          telem = { name = u.name, unit = u.unit or "DIGGER", st = "OFFLINE" },
        }
      end
    end
  end
end

local function getUnitList()
  local list = {}
  for _, u in pairs(fleetStore.units) do table.insert(list, u) end
  table.sort(list, function(a, b) return tostring(a.name or "") < tostring(b.name or "") end)
  return list
end

local function isUnitOnline(u)
  return (computer.uptime() - (u.lastSeen or -999)) <= (cfg.offlineTimeoutSec or 18)
end

local function sendCmd(unit, cmdBody)
  if not unit or not unit.secret then return false end
  local dst = (not unit.viaTunnel and isUnitOnline(unit)) and unit.modemAddr or nil
  return net.sendPacket(dst, unit.viaTunnel, "CMD", cmdBody, unit.secret, SESSION_ID)
end

local function pingUnit(unit, forceBroadcast)
  if not unit or not unit.secret then return false end
  local dst = ((not forceBroadcast) and (not unit.viaTunnel) and isUnitOnline(unit)) and unit.modemAddr or nil
  return net.sendPacket(dst, unit.viaTunnel, "PING", {}, unit.secret, SESSION_ID)
end

local function pingAllUnits(forceBroadcast)
  for _, u in pairs(fleetStore.units) do pingUnit(u, forceBroadcast) end
end

local function onModemMessage(ev, localAddr, senderAddr, port, dist, payload)
  local pkt = net.parseModemEvent(ev, localAddr, senderAddr, port, dist, payload)
  if not pkt then return nil end

  -- 1. Respond to robot host discovery scans if discoverable is enabled
  if pkt.type == "DISCOVER" then
    if cfg.discoverable ~= false then
      net.sendPacket(pkt.senderAddr, pkt.viaTunnel, "HOST_INFO", {
        name = cfg.baseName or "MAXIM-COMPLEX",
        hostId = computer.address(),
      })
    end
    return nil
  end

  -- 2. Incoming manual pairing initiation from a robot that picked this PC
  if pkt.type == "PAIR_INIT" then
    local b = pkt.body or {}
    if not b.nonce then return nil end
    if activeSession and activeSession.nonce == tostring(b.nonce) then
      activeSession.modemAddr = pkt.senderAddr
      return nil
    end
    for i = 1, #pendingPairs do
      if pendingPairs[i].nonce == tostring(b.nonce) then
        pendingPairs[i].modemAddr = pkt.senderAddr
        pendingPairs[i].rxAt = computer.uptime()
        return nil
      end
    end
    table.insert(pendingPairs, {
      addr = pkt.src,
      modemAddr = pkt.senderAddr,
      viaTunnel = pkt.viaTunnel == true,
      name = tostring(b.name or ("UNIT-" .. tostring(pkt.src):sub(1, 4):upper())),
      unit = tostring(b.unit or "DIGGER"),
      nonce = tostring(b.nonce),
      bat = b.bat or 0,
      rxAt = computer.uptime(),
      r2bProof = nil,
    })
    sound.homeTrip()
    return "pair_req"
  end

  -- 3. Robot submitted its entered PC PIN -> carries zero-knowledge proof `R2B`
  if pkt.type == "PAIR_VERIFY" then
    local b = pkt.body or {}
    if not b.nonce or not b.proof then return nil end
    if activeSession and activeSession.nonce == tostring(b.nonce) then
      activeSession.modemAddr = pkt.senderAddr
      activeSession.r2bProof = tostring(b.proof)
      return "pair_verify"
    end
    -- Also cache on queued pending session in case robot submitted before PC opened modal
    for i = 1, #pendingPairs do
      if pendingPairs[i].nonce == tostring(b.nonce) then
        pendingPairs[i].modemAddr = pkt.senderAddr
        pendingPairs[i].r2bProof = tostring(b.proof)
        return "pair_verify"
      end
    end
    -- If already completed for this nonce, re-send PAIR_CONFIRM silently
    for _, u in pairs(fleetStore.units) do
      if u.lastNonce == tostring(b.nonce) and u.lastConfirmProof then
        u.modemAddr = pkt.senderAddr
        net.sendPacket(pkt.senderAddr, pkt.viaTunnel, "PAIR_CONFIRM", {
          target = pkt.src, unitId = u.id, nonce = b.nonce,
          proof = u.lastConfirmProof, baseName = cfg.baseName or "MAXIM-COMPLEX", assignedName = u.name,
        })
        return nil
      end
    end
    return nil
  end

  -- 4. Authenticated packets from paired units (supports self-healing after robot re-placement)
  local unit = (pkt.uid and fleetStore.units[pkt.uid]) or fleetStore.units[pkt.src]
  if unit and not pkt.verify(unit.secret, false) then unit = nil end
  if not unit then
    for _, cand in pairs(fleetStore.units) do
      if pkt.verify(cand.secret, false) then unit = cand; break end
    end
  end
  if not unit then return nil end

  local wasOnline = isUnitOnline(unit)
  local routeChanged = (unit.viaTunnel ~= pkt.viaTunnel)
    or ((not pkt.viaTunnel) and pkt.senderAddr and unit.modemAddr ~= pkt.senderAddr)
    or (pkt.src and unit.addr ~= pkt.src)

  unit.lastSeen = computer.uptime()
  unit.viaTunnel = pkt.viaTunnel
  if pkt.src then unit.addr = pkt.src end
  if not pkt.viaTunnel and pkt.senderAddr then unit.modemAddr = pkt.senderAddr end
  if routeChanged then saveFleet() end

  if pkt.type == "TELEM" then
    unit.telem = pkt.body or {}
    if type(unit.telem.name) == "string" and #unit.telem.name > 0 then
      unit.name = unit.telem.name
    end
    uiDirty = true
    if not pkt.viaTunnel and unit.lastSeen - (unit.hiAt or -999) >= 20 then -- lets the robot measure the distance and save radio power
      unit.hiAt = unit.lastSeen
      net.sendPacket(pkt.senderAddr, false, "HI", {}, unit.secret, SESSION_ID)
    end
    if not wasOnline then return "telem_wake" end
    return nil
  elseif pkt.type == "PAIR_DONE" then
    if unit.telem and (unit.telem.st == "LINKING" or unit.telem.st == "OFFLINE") then
      unit.telem.st = "IDLE"
    end
    uiDirty = true
    pingUnit(unit, false)
    return "pair_done"
  elseif pkt.type == "UNPAIR" then
    fleetStore.units[unit.id] = nil
    saveFleet()
    uiDirty = true
    return "unpaired"
  end
  return nil
end

-- Mutual Dual-PIN Verification Modal on COMPLEX PC
local function checkIncomingPairModal()
  local now = computer.uptime()
  for i = #pendingPairs, 1, -1 do
    if (now - pendingPairs[i].rxAt) > 90 then table.remove(pendingPairs, i) end
  end
  if #pendingPairs == 0 then return false end

  local req = table.remove(pendingPairs, 1)
  math.randomseed(math.floor((computer.uptime() * 100000) % 2147483647) + 911)
  local pcPin = string.format("%04d", math.random(1000, 9999))
  req.pcPin = pcPin
  activeSession = req

  local rPinBuf = ""
  local pcSubmitted = false
  local derivedSecret = nil
  local statusMsg = "Enter 4-digit code shown on " .. req.name
  local deadline = computer.uptime() + 90
  local outcome = nil -- "ok" | "fail" | "cancel"

  local w, h = ui.size()
  local bw, bh = math.min(w - 6, 52), 13
  local bx, by = math.floor((w - bw) / 2) + 1, math.floor((h - bh) / 2) + 1

  while computer.uptime() < deadline and not outcome do
    -- If BOTH sides have submitted their PINs, verify mutual proof!
    if pcSubmitted and derivedSecret and req.r2bProof then
      local expectedR2B = net.sign("R2B:" .. req.nonce, derivedSecret)
      if req.r2bProof == expectedR2B then
        local confirmProof = net.sign("B2R:" .. req.nonce, derivedSecret)
        local finalSecret = net.sign("KEY:" .. req.nonce, derivedSecret)
        local uid = req.addr
        fleetStore.units[uid] = {
          id = uid, addr = req.addr, modemAddr = req.modemAddr, name = req.name, unit = req.unit,
          secret = finalSecret, viaTunnel = req.viaTunnel == true,
          lastNonce = req.nonce, lastConfirmProof = confirmProof,
          lastSeen = computer.uptime(),
          telem = { name = req.name, unit = req.unit, st = "IDLE", bat = req.bat },
        }
        saveFleet()
        net.sendPacket(req.modemAddr, req.viaTunnel, "PAIR_CONFIRM", {
          target = req.addr, unitId = uid, nonce = req.nonce,
          proof = confirmProof, baseName = cfg.baseName or "MAXIM-COMPLEX", assignedName = req.name,
        })
        sound.complete()
        outcome = "ok"
        break
      else
        net.sendPacket(req.modemAddr, req.viaTunnel, "PAIR_FAIL", { nonce = req.nonce })
        sound.alert()
        outcome = "fail"
        break
      end
    end

    local rem = math.max(0, math.ceil(deadline - computer.uptime()))
    ui.box(bx, by, bw, bh, "CONNECTION REQUEST", C_YELLOW)
    ui.text(bx + 2, by + 2, "Unit       : " .. req.name .. " (" .. req.unit .. ")", false, bw - 4)
    ui.text(bx + 2, by + 4, "Host Code  : ", false, 14)
    ui.colorText(bx + 15, by + 4, " " .. pcPin .. " ", 0x000000, C_YELLOW)
    local disp = rPinBuf .. string.rep("_", 4 - #rPinBuf)
    ui.text(bx + 2, by + 6, "Robot Code : ", false, 14)
    if not pcSubmitted then
      ui.colorText(bx + 15, by + 6, " " .. disp .. " ", 0x000000, C_FG)
    else
      ui.colorText(bx + 15, by + 6, " " .. disp .. " ", C_OK, C_BAR_BG)
    end
    ui.dimText(bx + 2, by + 8, statusMsg .. " (" .. rem .. "s)", bw - 4)
    ui.dimText(bx + 2, by + 10, "[0-9] Enter Robot Code  [Ent] Confirm  [Esc] Decline", bw - 4)

    local k = ui.waitKey(0.4, true)
    if k == "esc" then
      net.sendPacket(req.modemAddr, req.viaTunnel, "PAIR_FAIL", { nonce = req.nonce })
      outcome = "cancel"
      break
    elseif not pcSubmitted then
      if k == "back" and #rPinBuf > 0 then
        rPinBuf = rPinBuf:sub(1, #rPinBuf - 1)
      elseif k and #k == 1 and k >= "0" and k <= "9" and #rPinBuf < 4 then
        rPinBuf = rPinBuf .. k
      elseif k == "enter" and #rPinBuf == 4 then
        pcSubmitted = true
        derivedSecret = net.sign(rPinBuf .. ":" .. pcPin, req.nonce)
        statusMsg = "Waiting for code entry on " .. req.name .. "..."
        sound.confirm()
      end
    end
  end

  activeSession = nil
  for i = #pendingPairs, 1, -1 do
    if pendingPairs[i].addr == req.addr then table.remove(pendingPairs, i) end
  end

  if outcome == "fail" then
    ui.modal("VERIFICATION FAILED", {
      "Dual-PIN mismatch for " .. req.name .. ".",
      "Connection rejected.",
    }, { "OK" }, 4, { danger = true })
  end

  uiDirty = true
  return true
end

local function promptEditText(title, label, initial, maxLen)
  local buf = tostring(initial or "")
  local w, h = ui.size()
  local bw, bh = math.min(w - 6, 46), 8
  local bx, by = math.floor((w - bw) / 2) + 1, math.floor((h - bh) / 2) + 1
  while true do
    ui.box(bx, by, bw, bh, title, C_YELLOW)
    ui.text(bx + 2, by + 2, label, false, bw - 4)
    local pad = buf .. "_"
    if #pad < bw - 6 then pad = pad .. string.rep(" ", (bw - 6) - #pad) end
    ui.colorText(bx + 2, by + 4, " " .. pad:sub(1, bw - 6), 0x000000, C_YELLOW, bw - 4)
    ui.dimText(bx + 2, by + 6, "[Enter] Save  [Bksp] Del  [Esc] Cancel", bw - 4)
    local k = ui.waitKey(0.5, true)
    if k == "enter" then return (#buf > 0) and buf or nil
    elseif k == "esc" then return nil
    elseif k == "back" then if #buf > 0 then buf = buf:sub(1, #buf - 1) end
    elseif k and #k == 1 and #buf < (maxLen or 20) then buf = buf .. k end
  end
end

local function drawUpdatesView(selAction)
  local w, h = ui.size()
  local boxY, boxH = 3, h - 4
  ui.box(1, boxY, w, boxH, "SYSTEM UPDATES")

  local locLabel = (updateCache and updateCache.localVer and updateCache.localVer.label) or getLocalVersionLabel()
  local hasNet = component.isAvailable("internet")
  local onl = updateCache and updateCache.onlineInfo or nil
  local med = updateCache and updateCache.mediaInfo or nil
  local floppy = updateCache and updateCache.floppyMount or nil

  ui.text(4, boxY + 2, "Installed Build : " .. locLabel, false, w - 8)
  ui.text(4, boxY + 3, "Internet Card   : " .. (hasNet and "ONLINE" or "NOT INSTALLED"), false, w - 8)
  if ui.isColor() then
    ui.colorText(22, boxY + 3, hasNet and "ONLINE" or "NOT INSTALLED", hasNet and C_OK or C_ERR, C_BG)
  end

  local onlineTxt, onlineCol = "Not checked yet (press CHECK NOW)", C_DIM
  if updateCache then
    if onl then
      if onl.hasUpdate then onlineTxt, onlineCol = onl.remote.label .. " AVAILABLE", C_YELLOW
      else onlineTxt, onlineCol = onl.remote.label .. " (UP TO DATE)", C_OK end
    else
      onlineTxt, onlineCol = tostring(updateCache.err or "Unavailable"), C_ERR
    end
  end
  ui.text(4, boxY + 4, "GitHub Release  : ", false, 20)
  ui.colorText(22, boxY + 4, onlineTxt, onlineCol, C_BG, w - 26)

  local mediaTxt = med and (med.remote.label .. " on " .. med.mount) or (floppy and ("Floppy ready (" .. floppy .. ")") or "No removable media")
  ui.text(4, boxY + 5, "Floppy Media    : " .. mediaTxt, false, w - 8)

  if onl and onl.hasUpdate then
    ui.badge(4, boxY + 7, "!", 0x000000, C_YELLOW)
    ui.colorText(8, boxY + 7, "New firmware available: " .. onl.remote.label, C_YELLOW, C_BG, w - 12)
  end

  ui.hline(1, boxY + 9, w, "ACTIONS")
  local actions = {
    { id = "check",  label = "CHECK FOR UPDATES (GITHUB + MEDIA)" },
    { id = "online", label = "INSTALL LATEST ON THIS PC (ONLINE)" },
    { id = "media",  label = "INSTALL FROM INSERTED FLOPPY" },
    { id = "floppy", label = "WRITE LATEST BUILD TO FLOPPY (FOR ROBOTS)" },
  }
  local hitRows = {}
  for i = 1, #actions do
    local ry = boxY + 10 + i
    hitRows[ry] = i
    ui.menuRow(4, ry, w - 8, actions[i].label, "", selAction == i, w - 12)
  end
  return actions, hitRows
end

local function drawSettingsView(selSet)
  local w, h = ui.size()
  local boxY, boxH = 3, h - 4
  ui.box(1, boxY, w, boxH, "HOST SETTINGS")

  local items = {
    { id = "baseName",     label = "Visible Host Name", val = tostring(cfg.baseName or "MAXIM-COMPLEX") },
    { id = "discoverable", label = "Discoverable",      val = (cfg.discoverable ~= false) and "ENABLED" or "HIDDEN" },
    { id = "sound",        label = "System Beeps",      val = (cfg.soundEnabled ~= false) and "ON" or "OFF" },
    { id = "timeout",      label = "Offline Timeout",   val = tostring(cfg.offlineTimeoutSec or 18) .. "s" },
    { id = "confirmExit",  label = "Confirm Shell Exit",val = (cfg.confirmShellExit ~= false) and "ON" or "OFF" },
  }
  local hitRows = {}
  for i = 1, #items do
    local ry = boxY + 1 + i
    hitRows[ry] = i
    ui.menuRow(4, ry, w - 8, items[i].label, items[i].val, selSet == i, 20)
  end
  ui.dimText(4, boxY + #items + 4, "Changes are saved automatically to /maxim/complex_config.lua", w - 8)
  return items, hitRows
end

local function runComplex()
  local ok, err = ui.init({ maxW = cfg.maxW or 120, maxH = cfg.maxH or 38 })
  if not ok then io.stderr:write("UI init failed: " .. tostring(err) .. "\n"); return end

  sound.enabled = (cfg.soundEnabled ~= false)
  ui.keySound = sound.key
  ui.setBuildLabel(getLocalVersionLabel())
  net.init()
  loadFleet()
  ui.setMessageHandler(onModemMessage)
  withUpdater(function(upd) upd.promptIfAvailable(ui, sound) end)
  pingAllUnits(true)

  local activeTab = 1 -- 1 = CONNECTIONS, 2 = UPDATES, 3 = SETTINGS
  local selUnit, selUpd, selSet = 1, 1, 1
  local lastPing = computer.uptime()
  local lastOnlineSig = ""
  local needFullClear = true
  local rowMap, updActions, updHitRows, setItems, setHitRows = {}, nil, {}, nil, {}

  local ctx = {
    ui = ui, sound = sound, cfg = cfg,
    getUnitList = getUnitList,
    checkIncomingPairModal = checkIncomingPairModal,
    sendCmd = sendCmd, pingUnit = pingUnit, saveFleet = saveFleet,
    consumeDirty = function() local d = uiDirty; uiDirty = false; return d end,
    markDirty = function() uiDirty = true end,
  }

  local TABS = { " 1: CONNECTIONS ", " 2: UPDATES ", " 3: SETTINGS " }

  while true do
    if checkIncomingPairModal() then needFullClear = true; uiDirty = true end

    local now = computer.uptime()
    if (now - lastPing) >= 4.0 then lastPing = now; pingAllUnits(false) end

    local list = getUnitList()
    if selUnit > #list then selUnit = math.max(1, #list) end

    local sigParts = {}
    for i = 1, #list do sigParts[i] = list[i].id .. ":" .. (isUnitOnline(list[i]) and "1" or "0") end
    local onlineSig = table.concat(sigParts, ",")
    if onlineSig ~= lastOnlineSig then lastOnlineSig = onlineSig; uiDirty = true end

    local tabRanges = {}
    if uiDirty or needFullClear then
      if needFullClear then ui.clear(); needFullClear = false end
      uiDirty = false

      ui.header(cfg.baseName or "COMPLEX", net.radioSummary())

      local w = select(1, ui.size())
      ui.colorText(1, 2, string.rep(" ", w), C_FG, C_BG)
      local tx = 2
      for i = 1, #TABS do
        local lbl = TABS[i]
        ui.colorText(tx, 2, lbl, activeTab == i and 0x000000 or C_FG, activeTab == i and C_YELLOW or C_BAR_BG)
        tabRanges[i] = { x1 = tx, x2 = tx + #lbl - 1 }
        tx = tx + #lbl + 2
      end

      if activeTab == 1 then
        rowMap = connMod.drawConnectionsView(ctx, selUnit)
        ui.footer(
          string.format("UNITS: %d  |  HOST: %s  |  %s", #list, cfg.baseName or "COMPLEX", (cfg.discoverable ~= false) and "VISIBLE" or "HIDDEN"),
          "[Ent/Click] Open  [G] Ping  [X] Disconnect  [1-3/Tab] Tabs  [Q] Shell"
        )
      elseif activeTab == 2 then
        updActions, updHitRows = drawUpdatesView(selUpd)
        ui.footer("Update COMPLEX directly from GitHub or write robot floppy", "[Up/Dn] Select  [Ent/Click] Run  [1-3/Tab] Tabs  [Q] Shell")
      else
        setItems, setHitRows = drawSettingsView(selSet)
        ui.footer("Configure visible host identity and pairing discovery", "[Up/Dn] Select  [Ent/Click] Edit  [1-3/Tab] Tabs  [Q] Shell")
      end
    else
      -- Keep tab click ranges computed even on clean frames
      local tx = 2
      for i = 1, #TABS do tabRanges[i] = { x1 = tx, x2 = tx + #TABS[i] - 1 }; tx = tx + #TABS[i] + 2 end
    end

    local k, tx, ty = ui.waitKey(1.0)
    if k ~= nil then uiDirty = true end

    if k == "media_added" then
      os.sleep(0.3)
      withUpdater(function(upd) upd.promptIfAvailable(ui, sound) end)
      if activeTab == 2 then refreshUpdateStatus() end
      needFullClear = true
    elseif k == "touch" and ty == 2 then
      for i = 1, #tabRanges do
        if tx >= tabRanges[i].x1 and tx <= tabRanges[i].x2 and activeTab ~= i then
          activeTab = i; sound.confirm()
          if activeTab == 2 and not updateCache then refreshUpdateStatus() end
          break
        end
      end
    elseif k == "1" or k == "2" or k == "3" then
      local n = tonumber(k)
      if activeTab ~= n then
        activeTab = n; sound.confirm()
        if activeTab == 2 and not updateCache then refreshUpdateStatus() end
      end
    elseif k == "tab" then
      activeTab = (activeTab % 3) + 1; sound.confirm()
      if activeTab == 2 and not updateCache then refreshUpdateStatus() end
    elseif k == "q" then
      if cfg.confirmShellExit == false or ui.modal("OPENOS SHELL", { "Exit COMPLEX to shell?" }, { "YES", "NO" }) == 1 then break end
      needFullClear = true
    elseif activeTab == 1 then
      if k == "touch" and rowMap[ty] then
        selUnit = rowMap[ty]; sound.confirm()
        connMod.showUnitDetail(ctx, list[selUnit]); needFullClear = true
      elseif k == "up" and #list > 0 then selUnit = (selUnit - 2) % #list + 1
      elseif k == "down" and #list > 0 then selUnit = selUnit % #list + 1
      elseif (k == "enter" or k == "space") and #list > 0 then
        sound.confirm(); connMod.showUnitDetail(ctx, list[selUnit]); needFullClear = true
      elseif k == "g" then sound.confirm(); pingAllUnits(true)
      elseif (k == "x" or k == "delete") and #list > 0 then
        local u = list[selUnit]
        if ui.modal("DISCONNECT", { "Remove " .. (u.name or "unit") .. "?" }, { "REMOVE", "CANCEL" }, nil, { danger = true }) == 1 then
          net.sendPacket(u.modemAddr or u.addr, u.viaTunnel, "UNPAIR", {}, u.secret, SESSION_ID)
          fleetStore.units[u.id] = nil; saveFleet()
        end
        needFullClear = true
      end
    elseif activeTab == 2 and updActions then
      if k == "touch" and updHitRows[ty] then selUpd = updHitRows[ty]; k = "enter" end
      if k == "up" then selUpd = (selUpd - 2) % #updActions + 1
      elseif k == "down" then selUpd = selUpd % #updActions + 1
      elseif k == "enter" or k == "space" then
        sound.confirm()
        local act = updActions[selUpd].id
        if act == "check" then refreshUpdateStatus()
        elseif act == "online" then
          withUpdater(function(upd)
            local info, uerr = upd.checkOnline()
            if not info then sound.alert(); ui.modal("UPDATE ERROR", { tostring(uerr or "Check Internet Card.") }, { "OK" }, nil, { danger = true })
            else upd.applyOnline(ui, sound, info, nil) end
          end)
          needFullClear = true
        elseif act == "media" then
          withUpdater(function(upd)
            local info = upd.checkMedia()
            if not info then ui.modal("NO MEDIA UPDATE", { "No newer build found on /mnt/*." }, { "OK" })
            else upd.applyFromMedia(ui, sound, info, false) end
          end)
          needFullClear = true
        elseif act == "floppy" then
          withUpdater(function(upd)
            local mount = upd.findWritableFloppy()
            if not mount then sound.alert(); ui.modal("NO FLOPPY", { "Insert a writable floppy disk", "into a connected Disk Drive." }, { "OK" }, nil, { danger = true })
            else
              local info = upd.checkOnline()
              upd.applyOnline(ui, sound, info, mount)
              refreshUpdateStatus()
            end
          end)
          needFullClear = true
        end
      end
    elseif activeTab == 3 and setItems then
      if k == "touch" and setHitRows[ty] then selSet = setHitRows[ty]; k = "enter" end
      if k == "up" then selSet = (selSet - 2) % #setItems + 1
      elseif k == "down" then selSet = selSet % #setItems + 1
      elseif k == "enter" or k == "space" or k == "left" or k == "right" then
        sound.confirm()
        local item = setItems[selSet]
        if item.id == "baseName" and (k == "enter" or k == "space") then
          local newName = promptEditText("HOST NAME", "Visible name for robot discovery (max 18):", cfg.baseName, 18)
          if newName then cfg.baseName = newName; saveConfig() end
          needFullClear = true
        elseif item.id == "discoverable" then
          cfg.discoverable = (cfg.discoverable == false); saveConfig()
        elseif item.id == "sound" then
          cfg.soundEnabled = (cfg.soundEnabled == false); sound.enabled = cfg.soundEnabled; saveConfig()
        elseif item.id == "timeout" then
          local d = (k == "left") and -5 or 5
          cfg.offlineTimeoutSec = math.max(8, math.min(60, (cfg.offlineTimeoutSec or 18) + d)); saveConfig()
        elseif item.id == "confirmExit" then
          cfg.confirmShellExit = (cfg.confirmShellExit == false); saveConfig()
        end
      end
    end
  end

  ui.setMessageHandler(nil)
  ui.cleanup()
  print("MAXIM-ELECTRONICS: Shell mode. Run 'complex' to restart.")
end

local ok, err = xpcall(runComplex, debug.traceback)
if not ok then
  ui.setMessageHandler(nil)
  ui.cleanup()
  io.stderr:write("SYSTEM FAULT:\n" .. tostring(err) .. "\n")
end
