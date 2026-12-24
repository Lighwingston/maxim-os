-- MAXIM-ELECTRONICS // COMPLEX Base Control System v1.1
-- Clean corporate Tier 3 terminal. Active module: CONNECTIONS.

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
local net = require("net")
local cfg = require("complex_config")
local connMod = require("complex_robots")

local SESSION_ID = math.floor((computer.uptime() * 1000) % 1000000)
local fleetStore = { units = {} }
local pendingPairs = {}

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
      "Installed : " .. upd.localVersion().label,
      "No newer media detected.",
    }, { "OK" })
  end
  package.loaded["updater"] = nil
  computer.freeMemory()
  return updated
end

local function saveFleet()
  local diskTbl = { units = {} }
  for addr, u in pairs(fleetStore.units) do
    diskTbl.units[addr] = {
      addr = addr, modemAddr = u.modemAddr, name = u.name, unit = u.unit or "DIGGER",
      secret = u.secret, viaTunnel = u.viaTunnel == true,
    }
  end
  net.saveStore(diskTbl)
end

local function loadFleet()
  local raw = net.loadStore({ units = {} })
  fleetStore = { units = {} }
  if type(raw.units) == "table" then
    for addr, u in pairs(raw.units) do
      if type(u) == "table" and u.secret then
        fleetStore.units[addr] = {
          addr = addr,
          modemAddr = u.modemAddr,
          name = u.name or ("UNIT-" .. tostring(addr):sub(1, 4):upper()),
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

local function sendCmd(unit, cmdBody)
  if not unit or not unit.secret then return false end
  return net.sendPacket(unit.modemAddr or unit.addr, unit.viaTunnel, "CMD", cmdBody, unit.secret, SESSION_ID)
end

local function pingUnit(unit)
  if not unit or not unit.secret then return false end
  return net.sendPacket(unit.modemAddr or unit.addr, unit.viaTunnel, "PING", {}, unit.secret, SESSION_ID)
end

local function pingAllUnits()
  for _, u in pairs(fleetStore.units) do pingUnit(u) end
end

local function onModemMessage(ev, localAddr, senderAddr, port, dist, payload)
  local pkt = net.parseModemEvent(ev, localAddr, senderAddr, port, dist, payload)
  if not pkt then return nil end

  if pkt.type == "PAIR_REQ" then
    local b = pkt.body or {}
    if not b.pin or not b.nonce then return nil end
    -- If we already accepted this exact pairing session (in-flight duplicate beacon), re-send PAIR_ACCEPT silently!
    local existing = fleetStore.units[pkt.src]
    if existing and existing.lastNonce == tostring(b.nonce) then
      existing.modemAddr = pkt.senderAddr
      existing.viaTunnel = pkt.viaTunnel == true
      local auth = net.sign(tostring(b.pin) .. ":" .. tostring(b.nonce), existing.secret)
      net.sendPacket(pkt.senderAddr, pkt.viaTunnel, "PAIR_ACCEPT", {
        target = pkt.src, nonce = b.nonce, secret = existing.secret, auth = auth,
        baseName = cfg.baseName or "COMPLEX", assignedName = existing.name,
      })
      return nil
    end
    for i = 1, #pendingPairs do
      if pendingPairs[i].addr == pkt.src then
        pendingPairs[i].modemAddr = pkt.senderAddr
        pendingPairs[i].pin = tostring(b.pin)
        pendingPairs[i].nonce = tostring(b.nonce)
        pendingPairs[i].name = tostring(b.name or "UNIT")
        pendingPairs[i].viaTunnel = pkt.viaTunnel
        pendingPairs[i].rxAt = computer.uptime()
        return "pair_req"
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

  local unit = fleetStore.units[pkt.src]
  if not unit and pkt.viaTunnel then
    for _, cand in pairs(fleetStore.units) do
      if pkt.verify(cand.secret, false) then unit = cand; break end
    end
  end
  if not unit or not pkt.verify(unit.secret, false) then return nil end

  unit.lastSeen = computer.uptime()
  unit.viaTunnel = pkt.viaTunnel
  if not pkt.viaTunnel and pkt.senderAddr then unit.modemAddr = pkt.senderAddr end

  if pkt.type == "TELEM" then
    unit.telem = pkt.body or {}
    if type(unit.telem.name) == "string" and #unit.telem.name > 0 then
      unit.name = unit.telem.name
    end
    return nil
  elseif pkt.type == "PAIR_DONE" then
    return "pair_done"
  elseif pkt.type == "UNPAIR" then
    fleetStore.units[unit.addr] = nil
    saveFleet()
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

  if choice == 1 then
    local secret = net.randomHex(16)
    local auth = net.sign(req.pin .. ":" .. req.nonce, secret)
    fleetStore.units[req.addr] = {
      addr = req.addr, modemAddr = req.modemAddr, name = req.name, unit = req.unit,
      secret = secret, viaTunnel = req.viaTunnel == true, lastNonce = req.nonce,
      lastSeen = computer.uptime(),
      telem = { name = req.name, unit = req.unit, st = "LINKING", bat = req.bat },
    }
    saveFleet()
    net.sendPacket(req.modemAddr, req.viaTunnel, "PAIR_ACCEPT", {
      target = req.addr, nonce = req.nonce, secret = secret, auth = auth,
      baseName = cfg.baseName or "COMPLEX", assignedName = req.name,
    })
    sound.complete()
    pingUnit(fleetStore.units[req.addr])
    return true
  end
  return false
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
  checkMediaUpdate(false)
  pingAllUnits()

  local selUnit = 1
  local lastPing = computer.uptime()

  local ctx = {
    ui = ui, sound = sound, cfg = cfg,
    getUnitList = getUnitList,
    checkIncomingPairModal = checkIncomingPairModal,
    sendCmd = sendCmd, pingUnit = pingUnit, saveFleet = saveFleet,
  }

  while true do
    checkIncomingPairModal()
    local now = computer.uptime()
    if (now - lastPing) >= 8.0 then lastPing = now; pingAllUnits() end

    local list = getUnitList()
    if selUnit > #list then selUnit = math.max(1, #list) end

    ui.clear()
    ui.header(cfg.baseName or "COMPLEX", net.radioSummary())

    -- Active module tab bar (only completed modules shown)
    ui.colorText(2, 2, " [ CONNECTIONS ] ", 0xFFFFFF, 0x1D4ED8)
    local rowMap = connMod.drawConnectionsView(ctx, selUnit)

    ui.footer(
      string.format("UNITS: %d  |  RADIO: %s", #list, net.radioSummary()),
      "[Ent/Click] Open  [G] Ping  [X] Disconnect  [U] Update  [Q] Shell"
    )

    local k, tx, ty = ui.waitKey(1.0)
    if k == "media_added" then
      os.sleep(0.3); checkMediaUpdate(false)
    elseif k == "touch" and rowMap[ty] then
      selUnit = rowMap[ty]
      sound.confirm()
      connMod.showUnitDetail(ctx, list[selUnit])
    elseif k == "up" and #list > 0 then
      selUnit = (selUnit - 2) % #list + 1
    elseif k == "down" and #list > 0 then
      selUnit = selUnit % #list + 1
    elseif (k == "enter" or k == "space") and #list > 0 then
      sound.confirm()
      connMod.showUnitDetail(ctx, list[selUnit])
    elseif k == "g" then
      sound.confirm(); pingAllUnits()
    elseif k == "u" then
      checkMediaUpdate(true)
    elseif (k == "x" or k == "delete") and #list > 0 then
      local u = list[selUnit]
      if ui.modal("DISCONNECT", { "Remove " .. (u.name or "unit") .. "?" }, { "REMOVE", "CANCEL" }) == 1 then
        net.sendPacket(u.modemAddr or u.addr, u.viaTunnel, "UNPAIR", {}, u.secret, SESSION_ID)
        fleetStore.units[u.addr] = nil
        saveFleet()
      end
    elseif k == "q" then
      if cfg.confirmShellExit == false or ui.modal("OPENOS SHELL", { "Exit COMPLEX to shell?" }, { "YES", "NO" }) == 1 then
        break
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
