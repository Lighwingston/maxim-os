-- MAXIM-ELECTRONICS // COMPLEX Base Control System v1.0
-- Modular facility & robot fleet controller for Tier 2/3 Base Computers.
-- Module 1: [1:ROBOTS] (Bluetooth pairing, Fleet overview, Live Block-Map HUD & Remote Control).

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
local robotsMod = require("complex_robots")

local SESSION_ID = math.floor((computer.uptime() * 1000) % 1000000)
local fleetStore = { units = {} } -- addr -> { addr, name, secret, viaTunnel, lastSeen, telem }
local pendingPairs = {}           -- queue of { addr, viaTunnel, name, unit, pin, nonce, aoe, geo, bat, rxAt }

local MODULES = {
  { id = "robots",   title = "1:ROBOTS" },
  { id = "power",    title = "2:POWER [SOON]" },
  { id = "reactors", title = "3:REACTORS [SOON]" },
  { id = "security", title = "4:SECURITY [SOON]" },
}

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

local function saveFleet()
  local diskTbl = { units = {} }
  for addr, u in pairs(fleetStore.units) do
    diskTbl.units[addr] = {
      addr = addr,
      name = u.name,
      unit = u.unit or "DIGGER",
      secret = u.secret,
      viaTunnel = u.viaTunnel == true,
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
          name = u.name or ("DIGGER-" .. tostring(addr):sub(1, 4):upper()),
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
  for _, u in pairs(fleetStore.units) do
    table.insert(list, u)
  end
  table.sort(list, function(a, b)
    return tostring(a.name or "") < tostring(b.name or "")
  end)
  return list
end

local function sendCmd(unit, cmdBody)
  if not unit or not unit.secret then return false end
  return net.sendPacket(unit.addr, unit.viaTunnel, "CMD", cmdBody, unit.secret, SESSION_ID)
end

local function pingUnit(unit)
  if not unit or not unit.secret then return false end
  return net.sendPacket(unit.addr, unit.viaTunnel, "PING", {}, unit.secret, SESSION_ID)
end

local function pingAllUnits()
  for _, u in pairs(fleetStore.units) do
    pingUnit(u)
  end
end

local function onModemMessage(ev, localAddr, senderAddr, port, dist, payload)
  local pkt = net.parseModemEvent(ev, localAddr, senderAddr, port, dist, payload)
  if not pkt then return nil end

  if pkt.type == "PAIR_REQ" then
    local b = pkt.body or {}
    if not b.pin or not b.nonce then return nil end
    -- Deduplicate active beacon from same robot
    for i = 1, #pendingPairs do
      if pendingPairs[i].addr == pkt.src then
        pendingPairs[i].pin = tostring(b.pin)
        pendingPairs[i].nonce = tostring(b.nonce)
        pendingPairs[i].name = tostring(b.name or "DIGGER")
        pendingPairs[i].viaTunnel = pkt.viaTunnel
        pendingPairs[i].rxAt = computer.uptime()
        return "pair_req"
      end
    end
    table.insert(pendingPairs, {
      addr = pkt.src,
      viaTunnel = pkt.viaTunnel,
      name = tostring(b.name or ("DIGGER-" .. tostring(pkt.src):sub(1, 4):upper())),
      unit = tostring(b.unit or "DIGGER"),
      pin = tostring(b.pin),
      nonce = tostring(b.nonce),
      aoe = b.aoe or 1,
      geo = b.geo == true,
      bat = b.bat or 0,
      rxAt = computer.uptime(),
    })
    sound.homeTrip()
    return "pair_req"
  end

  local unit = fleetStore.units[pkt.src]
  if not unit and pkt.viaTunnel then
    -- Linked Card 1-to-1 fallback lookup by verifying MAC against paired tunnel units
    for _, cand in pairs(fleetStore.units) do
      if pkt.verify(cand.secret, false) then
        unit = cand
        break
      end
    end
  end
  if not unit then return nil end
  if not pkt.verify(unit.secret, false) then return nil end

  unit.lastSeen = computer.uptime()
  unit.viaTunnel = pkt.viaTunnel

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
  -- Prune expired pair beacons (> 60s old)
  local now = computer.uptime()
  for i = #pendingPairs, 1, -1 do
    if (now - pendingPairs[i].rxAt) > 60 then
      table.remove(pendingPairs, i)
    end
  end
  if #pendingPairs == 0 then return false end

  local req = table.remove(pendingPairs, 1)
  local choice = ui.modal("BLUETOOTH PAIR REQUEST", {
    "Unit : " .. req.name .. " (" .. req.unit .. ")",
    "Addr : " .. tostring(req.addr):sub(1, 18) .. "...",
    "Code : [ " .. req.pin .. " ]   Bat:" .. req.bat .. "%",
    "Accept connection to " .. (cfg.baseName or "COMPLEX") .. "?",
  }, { "ACCEPT", "IGNORE" })

  if choice == 1 then
    local secret = net.randomHex(16)
    local auth = net.sign(req.pin .. ":" .. req.nonce, secret)
    fleetStore.units[req.addr] = {
      addr = req.addr,
      name = req.name,
      unit = req.unit,
      secret = secret,
      viaTunnel = req.viaTunnel == true,
      lastSeen = computer.uptime(),
      telem = { name = req.name, unit = req.unit, st = "PAIRING...", bat = req.bat },
    }
    saveFleet()
    net.sendPacket(req.addr, req.viaTunnel, "PAIR_ACCEPT", {
      target = req.addr,
      nonce = req.nonce,
      secret = secret,
      auth = auth,
      baseName = cfg.baseName or "MAXIM-COMPLEX",
      assignedName = req.name,
    })
    sound.complete()
    pingUnit(fleetStore.units[req.addr])
    return true
  end
  return false
end

local function drawModuleTabBar(activeTab)
  local w = select(1, ui.size())
  ui.dimText(1, 2, string.rep(" ", w), w)
  local x = 2
  for i = 1, #MODULES do
    local lbl = " [" .. MODULES[i].title .. "] "
    ui.text(x, 2, lbl, i == activeTab)
    x = x + #lbl + 1
  end
end

local function drawPlaceholderModule(modInfo)
  local w, h = ui.size()
  ui.box(1, 3, w, h - 4, modInfo.title)
  ui.text(4, 6, "Module slot reserved in MAXIM-ELECTRONICS // COMPLEX architecture.", false, w - 8)
  ui.dimText(4, 8, "Ready for upcoming base adapters (Power Grid, Reactors, AE2, OpenSecurity).", w - 8)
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

  local activeTab = 1
  local selRobot = 1
  local lastPing = computer.uptime()

  local ctx = {
    ui = ui,
    sound = sound,
    cfg = cfg,
    getUnitList = getUnitList,
    getPendingPairCount = function() return #pendingPairs end,
    checkIncomingPairModal = checkIncomingPairModal,
    sendCmd = sendCmd,
    pingUnit = pingUnit,
    saveFleet = saveFleet,
  }

  while true do
    checkIncomingPairModal()

    local now = computer.uptime()
    if (now - lastPing) >= 8.0 then
      lastPing = now
      pingAllUnits()
    end

    local list = getUnitList()
    if selRobot > #list then selRobot = math.max(1, #list) end

    ui.clear()
    ui.header(cfg.baseName or "COMPLEX", net.radioSummary())
    drawModuleTabBar(activeTab)

    if activeTab == 1 then
      robotsMod.drawFleetView(ctx, selRobot)
      ui.footer(
        string.format("Units: %d | Radio: %s (Port %d)", #list, net.radioSummary(), net.PORT),
        "[Ent]Open HUD [G]Ping [U]Update [X]Unpair [1-4]Tab [Q]Shell"
      )
    else
      drawPlaceholderModule(MODULES[activeTab])
      ui.footer("Press [1] to return to ROBOTS fleet controller", "[1-4]Switch Tab [U]Update [Q]Shell")
    end

    local k = ui.waitKey(1.0)
    if k == "media_added" then
      os.sleep(0.3)
      checkMediaUpdate(false)
    elseif k == "1" or k == "2" or k == "3" or k == "4" then
      activeTab = tonumber(k)
      sound.confirm()
    elseif k == "tab" then
      activeTab = (activeTab % #MODULES) + 1
      sound.confirm()
    elseif k == "u" then
      checkMediaUpdate(true)
    elseif k == "q" then
      if cfg.confirmShellExit ~= false then
        local c = ui.modal("EXIT TO OPENOS", { "Leave COMPLEX and drop to OpenOS shell?" }, { "YES", "NO" })
        if c == 1 then break end
      else
        break
      end
    elseif activeTab == 1 then
      if k == "up" and #list > 0 then
        selRobot = (selRobot - 2) % #list + 1
      elseif k == "down" and #list > 0 then
        selRobot = selRobot % #list + 1
      elseif (k == "enter" or k == "space") and #list > 0 then
        sound.confirm()
        robotsMod.showRobotDetail(ctx, list[selRobot])
      elseif k == "g" then
        sound.confirm()
        pingAllUnits()
      elseif (k == "x" or k == "delete") and #list > 0 then
        local u = list[selRobot]
        local c = ui.modal("UNPAIR ROBOT", {
          "Remove " .. (u.name or "robot") .. " from COMPLEX?",
        }, { "UNPAIR", "CANCEL" })
        if c == 1 then
          net.sendPacket(u.addr, u.viaTunnel, "UNPAIR", {}, u.secret, SESSION_ID)
          fleetStore.units[u.addr] = nil
          saveFleet()
        end
      end
    end
  end

  ui.setMessageHandler(nil)
  ui.cleanup()
  print("MAXIM-ELECTRONICS: Exited to OpenOS shell. Run 'complex' to restart.")
end

local ok, err = xpcall(runComplex, debug.traceback)
if not ok then
  ui.setMessageHandler(nil)
  ui.cleanup()
  io.stderr:write("SYSTEM FAULT:\n" .. tostring(err) .. "\n")
end
