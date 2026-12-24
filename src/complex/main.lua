-- MAXIM-ELECTRONICS // COMPLEX Base Control System v1.3
-- Industrial Yellow/Black Tier 3 Terminal. Modules: CONNECTIONS | UPDATES.
-- Flicker-free dirty-flag renderer + self-healing wireless routing across robot pick-up/re-place!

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

local SESSION_ID = math.floor((computer.uptime() * 1000) % 1000000)
local fleetStore = { units = {} } -- unitId -> { id, addr, modemAddr, name, unit, secret, viaTunnel, lastSeen, telem }
local pendingPairs = {}
local updateCache = nil
local uiDirty = true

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
  -- If unit is online, unicast to its current modem UUID; if offline/moved, broadcast signed packet so it auto-heals!
  local dst = (not unit.viaTunnel and isUnitOnline(unit)) and unit.modemAddr or nil
  return net.sendPacket(dst, unit.viaTunnel, "CMD", cmdBody, unit.secret, SESSION_ID)
end

local function pingUnit(unit, forceBroadcast)
  if not unit or not unit.secret then return false end
  -- Broadcast signed PING when offline or when user presses [G] Ping so re-placed robots (new modem UUID) reconnect instantly!
  local dst = ((not forceBroadcast) and (not unit.viaTunnel) and isUnitOnline(unit)) and unit.modemAddr or nil
  return net.sendPacket(dst, unit.viaTunnel, "PING", {}, unit.secret, SESSION_ID)
end

local function pingAllUnits(forceBroadcast)
  for _, u in pairs(fleetStore.units) do pingUnit(u, forceBroadcast) end
end

local function onModemMessage(ev, localAddr, senderAddr, port, dist, payload)
  local pkt = net.parseModemEvent(ev, localAddr, senderAddr, port, dist, payload)
  if not pkt then return nil end

  if pkt.type == "PAIR_REQ" then
    local b = pkt.body or {}
    if not b.pin or not b.nonce then return nil end
    -- If we already accepted this exact pairing session (in-flight duplicate beacon), re-send PAIR_ACCEPT silently!
    for _, existing in pairs(fleetStore.units) do
      if (existing.addr == pkt.src or existing.id == pkt.src) and existing.lastNonce == tostring(b.nonce) then
        existing.modemAddr = pkt.senderAddr
        existing.viaTunnel = pkt.viaTunnel == true
        existing.lastSeen = computer.uptime()
        local auth = net.sign(tostring(b.pin) .. ":" .. tostring(b.nonce), existing.secret)
        net.sendPacket(pkt.senderAddr, pkt.viaTunnel, "PAIR_ACCEPT", {
          target = pkt.src, unitId = existing.id, nonce = b.nonce, secret = existing.secret, auth = auth,
          baseName = cfg.baseName or "COMPLEX", assignedName = existing.name,
        })
        return nil
      end
    end
    for i = 1, #pendingPairs do
      if pendingPairs[i].addr == pkt.src then
        pendingPairs[i].modemAddr = pkt.senderAddr
        pendingPairs[i].pin = tostring(b.pin)
        pendingPairs[i].nonce = tostring(b.nonce)
        pendingPairs[i].name = tostring(b.name or "UNIT")
        pendingPairs[i].viaTunnel = pkt.viaTunnel
        pendingPairs[i].rxAt = computer.uptime()
        return nil
      end
    end
    table.insert(pendingPairs, {
      addr = pkt.src,
      modemAddr = pkt.senderAddr,
      viaTunnel = pkt.viaTunnel,
      name = tostring(b.name or ("UNIT-" .. tostring(pkt.src):sub(1, 4):upper())),
      unit = tostring(b.unit or "DIGGER"),
      pin = tostring(b.pin),
      nonce = tostring(b.nonce),
      bat = b.bat or 0,
      rxAt = computer.uptime(),
    })
    sound.homeTrip()
    return "pair_req"
  end

  -- Lookup unit by persistent `uid`, then `src`, then HMAC verification fallback (auto-heals if robot was broken & re-placed!)
  local unit = (pkt.uid and fleetStore.units[pkt.uid]) or fleetStore.units[pkt.src]
  if unit and not pkt.verify(unit.secret, false) then
    unit = nil
  end
  if not unit then
    for _, cand in pairs(fleetStore.units) do
      if pkt.verify(cand.secret, false) then
        unit = cand
        break
      end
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

local function checkIncomingPairModal()
  local now = computer.uptime()
  for i = #pendingPairs, 1, -1 do
    if (now - pendingPairs[i].rxAt) > 60 then table.remove(pendingPairs, i) end
  end
  if #pendingPairs == 0 then return false end

  local req = table.remove(pendingPairs, 1)
  local choice = ui.modal("CONNECTION REQUEST", {
    "Unit : " .. req.name .. " (" .. req.unit .. ")",
    "Code : [ " .. req.pin .. " ]",
    "Authorize connection?",
  }, { "ACCEPT", "DECLINE" })

  for i = #pendingPairs, 1, -1 do
    if pendingPairs[i].addr == req.addr then table.remove(pendingPairs, i) end
  end

  uiDirty = true
  if choice == 1 then
    local secret = net.randomHex(16)
    local auth = net.sign(req.pin .. ":" .. req.nonce, secret)
    local uid = req.addr
    fleetStore.units[uid] = {
      id = uid, addr = req.addr, modemAddr = req.modemAddr, name = req.name, unit = req.unit,
      secret = secret, viaTunnel = req.viaTunnel == true, lastNonce = req.nonce,
      lastSeen = computer.uptime(),
      telem = { name = req.name, unit = req.unit, st = "IDLE", bat = req.bat },
    }
    saveFleet()
    net.sendPacket(req.modemAddr, req.viaTunnel, "PAIR_ACCEPT", {
      target = req.addr, unitId = uid, nonce = req.nonce, secret = secret, auth = auth,
      baseName = cfg.baseName or "COMPLEX", assignedName = req.name,
    })
    sound.complete()
    return true
  end
  return false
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
      if onl.hasUpdate then
        onlineTxt = onl.remote.label .. " AVAILABLE"
        onlineCol = C_YELLOW
      else
        onlineTxt = onl.remote.label .. " (UP TO DATE)"
        onlineCol = C_OK
      end
    else
      onlineTxt = tostring(updateCache.err or "Unavailable")
      onlineCol = C_ERR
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
    { id = "check",   label = "CHECK FOR UPDATES (GITHUB + MEDIA)" },
    { id = "online",  label = "INSTALL LATEST ON THIS PC (ONLINE)" },
    { id = "media",   label = "INSTALL FROM INSERTED FLOPPY" },
    { id = "floppy",  label = "WRITE LATEST BUILD TO FLOPPY (FOR ROBOTS)" },
  }
  local hitRows = {}
  for i = 1, #actions do
    local ry = boxY + 10 + i
    hitRows[ry] = i
    ui.menuRow(4, ry, w - 8, actions[i].label, "", selAction == i, w - 12)
  end
  return actions, hitRows
end

local function runComplex()
  local ok, err = ui.init({ maxW = cfg.maxW or 120, maxH = cfg.maxH or 38 })
  if not ok then
    io.stderr:write("UI init failed: " .. tostring(err) .. "\n")
    return
  end

  sound.enabled = (cfg.soundEnabled ~= false)
  ui.setBuildLabel(getLocalVersionLabel())
  net.init()
  loadFleet()
  ui.setMessageHandler(onModemMessage)
  withUpdater(function(upd) upd.promptIfAvailable(ui, sound) end)
  pingAllUnits(true)

  local activeTab = 1 -- 1 = CONNECTIONS, 2 = UPDATES
  local selUnit = 1
  local selUpd = 1
  local lastPing = computer.uptime()
  local lastOnlineSig = ""
  local needFullClear = true
  local rowMap, updActions, updHitRows = {}, nil, {}

  local ctx = {
    ui = ui, sound = sound, cfg = cfg,
    getUnitList = getUnitList,
    checkIncomingPairModal = checkIncomingPairModal,
    sendCmd = sendCmd, pingUnit = pingUnit, saveFleet = saveFleet,
    consumeDirty = function() local d = uiDirty; uiDirty = false; return d end,
    markDirty = function() uiDirty = true end,
  }

  while true do
    if checkIncomingPairModal() then
      needFullClear = true; uiDirty = true
    end

    local now = computer.uptime()
    if (now - lastPing) >= 4.0 then
      lastPing = now
      pingAllUnits(false)
    end

    local list = getUnitList()
    if selUnit > #list then selUnit = math.max(1, #list) end

    -- Detect online/offline transitions without forcing unnecessary redraws every second!
    local sigParts = {}
    for i = 1, #list do
      sigParts[i] = list[i].id .. ":" .. (isUnitOnline(list[i]) and "1" or "0")
    end
    local onlineSig = table.concat(sigParts, ",")
    if onlineSig ~= lastOnlineSig then
      lastOnlineSig = onlineSig
      uiDirty = true
    end

    if uiDirty or needFullClear then
      if needFullClear then
        ui.clear()
        needFullClear = false
      end
      uiDirty = false

      ui.header(cfg.baseName or "COMPLEX", net.radioSummary())

      -- Tab bar (cleared cleanly in-place, never full-screen clear!)
      local w = select(1, ui.size())
      ui.colorText(1, 2, string.rep(" ", w), C_FG, C_BG)
      local tab1 = " 1: CONNECTIONS "
      local tab2 = " 2: UPDATES "
      local t1x, t2x = 2, 2 + #tab1 + 2
      ui.colorText(t1x, 2, tab1, activeTab == 1 and 0x000000 or C_FG, activeTab == 1 and C_YELLOW or C_BAR_BG)
      ui.colorText(t2x, 2, tab2, activeTab == 2 and 0x000000 or C_FG, activeTab == 2 and C_YELLOW or C_BAR_BG)

      if activeTab == 1 then
        rowMap = connMod.drawConnectionsView(ctx, selUnit)
        ui.footer(
          string.format("UNITS: %d  |  RADIO: %s", #list, net.radioSummary()),
          "[Ent/Click] Open  [G] Ping  [X] Disconnect  [Tab] Updates  [Q] Shell"
        )
      else
        updActions, updHitRows = drawUpdatesView(selUpd)
        ui.footer(
          "Update COMPLEX directly from GitHub or write robot floppy",
          "[Up/Dn] Select  [Ent/Click] Run  [Tab] Connections  [Q] Shell"
        )
      end
    end

    local k, tx, ty = ui.waitKey(1.0)
    if k ~= nil then uiDirty = true end

    if k == "media_added" then
      os.sleep(0.3)
      withUpdater(function(upd) upd.promptIfAvailable(ui, sound) end)
      if activeTab == 2 then refreshUpdateStatus() end
      needFullClear = true
    elseif k == "touch" and ty == 2 then
      local tab1 = " 1: CONNECTIONS "
      local tab2 = " 2: UPDATES "
      local t1x, t2x = 2, 2 + #tab1 + 2
      if tx >= t1x and tx < t1x + #tab1 and activeTab ~= 1 then
        activeTab = 1; sound.confirm()
      elseif tx >= t2x and tx < t2x + #tab2 and activeTab ~= 2 then
        activeTab = 2; sound.confirm()
        if not updateCache then refreshUpdateStatus() end
      end
    elseif k == "1" and activeTab ~= 1 then
      activeTab = 1; sound.confirm()
    elseif k == "2" and activeTab ~= 2 then
      activeTab = 2; sound.confirm()
      if not updateCache then refreshUpdateStatus() end
    elseif k == "tab" then
      activeTab = (activeTab == 1) and 2 or 1; sound.confirm()
      if activeTab == 2 and not updateCache then refreshUpdateStatus() end
    elseif k == "q" then
      if cfg.confirmShellExit == false or ui.modal("OPENOS SHELL", { "Exit COMPLEX to shell?" }, { "YES", "NO" }) == 1 then
        break
      end
      needFullClear = true
    elseif activeTab == 1 then
      if k == "touch" and rowMap[ty] then
        selUnit = rowMap[ty]; sound.confirm()
        connMod.showUnitDetail(ctx, list[selUnit])
        needFullClear = true
      elseif k == "up" and #list > 0 then
        selUnit = (selUnit - 2) % #list + 1
      elseif k == "down" and #list > 0 then
        selUnit = selUnit % #list + 1
      elseif (k == "enter" or k == "space") and #list > 0 then
        sound.confirm()
        connMod.showUnitDetail(ctx, list[selUnit])
        needFullClear = true
      elseif k == "g" then
        sound.confirm()
        pingAllUnits(true) -- Force broadcast ping so re-placed robots reconnect immediately!
      elseif (k == "x" or k == "delete") and #list > 0 then
        local u = list[selUnit]
        if ui.modal("DISCONNECT", { "Remove " .. (u.name or "unit") .. "?" }, { "REMOVE", "CANCEL" }, nil, { danger = true }) == 1 then
          net.sendPacket(u.modemAddr or u.addr, u.viaTunnel, "UNPAIR", {}, u.secret, SESSION_ID)
          fleetStore.units[u.id] = nil; saveFleet()
        end
        needFullClear = true
      end
    elseif updActions then
      if k == "touch" and updHitRows[ty] then
        selUpd = updHitRows[ty]; k = "enter"
      end
      if k == "up" then selUpd = (selUpd - 2) % #updActions + 1
      elseif k == "down" then selUpd = selUpd % #updActions + 1
      elseif k == "enter" or k == "space" then
        sound.confirm()
        local act = updActions[selUpd].id
        if act == "check" then
          refreshUpdateStatus()
        elseif act == "online" then
          withUpdater(function(upd)
            local info, uerr = upd.checkOnline()
            if not info then
              sound.alert()
              ui.modal("UPDATE ERROR", { tostring(uerr or "Check Internet Card.") }, { "OK" }, nil, { danger = true })
            else
              upd.applyOnline(ui, sound, info, nil)
            end
          end)
          needFullClear = true
        elseif act == "media" then
          withUpdater(function(upd)
            local info = upd.checkMedia()
            if not info then
              ui.modal("NO MEDIA UPDATE", { "No newer build found on /mnt/*." }, { "OK" })
            else
              upd.applyFromMedia(ui, sound, info, false)
            end
          end)
          needFullClear = true
        elseif act == "floppy" then
          withUpdater(function(upd)
            local mount = upd.findWritableFloppy()
            if not mount then
              sound.alert()
              ui.modal("NO FLOPPY", { "Insert a writable floppy disk", "into a connected Disk Drive." }, { "OK" }, nil, { danger = true })
            else
              local info = upd.checkOnline()
              upd.applyOnline(ui, sound, info, mount)
              refreshUpdateStatus()
            end
          end)
          needFullClear = true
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
