-- MAXIM-ELECTRONICS // DIGGER Remote Link, Host Discovery & Mutual Dual-PIN Pairing v2.0
-- Lazy-loaded ONLY when paired or when opening SYSTEM -> CONNECT.

local computer = require("computer")
local robot = require("robot")
local net = require("net")
local tasks = require("tasks")

local M = {}

local SESSION_ID = 0
local pairCfg = {}
local remoteCmdQueue = {}
local lastTelemAt = 0
local heard, factor = nil, 2.5 -- last packet from COMPLEX: { dist, x, y, z, at }; strength needed per block of distance
local ui, sound, tools, nav = nil, nil, nil, nil
local onLog = nil
local getSnapshotFn = nil

local function getRobotName()
  if pairCfg.robotName and #pairCfg.robotName > 0 then return pairCfg.robotName end
  local ok, n = pcall(robot.name)
  if ok and type(n) == "string" and #n > 0 then return n end
  return "DIGGER-" .. string.sub(computer.address() or "0000", 1, 4):upper()
end

function M.isPaired()
  return pairCfg.baseAddr ~= nil and pairCfg.secret ~= nil
end

function M.linkTag()
  return M.isPaired() and "LNK " or ""
end

function M.statusLine()
  if M.isPaired() then
    return "LINKED -> " .. (pairCfg.baseName or "COMPLEX") .. " [" .. getRobotName() .. "]"
  end
  return "UNLINKED (" .. net.radioSummary() .. ")"
end

function M.baseName()
  return pairCfg.baseName or "HOST"
end

function M.popCmd()
  if #remoteCmdQueue == 0 then return nil end
  return table.remove(remoteCmdQueue, 1)
end

-- As much radio power as the way to COMPLEX needs. Solid blocks weaken the signal by their hardness over the whole
-- distance (stone: 1.5 per block). Nothing heard for a while (COMPLEX answers every 20 s): full power, and more
-- reserve from then on.
local function tuneRadio(now)
  if heard and now - heard.at > 50 then heard, factor = nil, math.min(8, factor * 1.5) end
  if not heard then net.setStrength(400) return end
  local moved = math.abs(nav.pos.x - heard.x) + math.abs(nav.pos.y - heard.y) + math.abs(nav.pos.z - heard.z)
  net.setStrength((heard.dist + moved) * factor + 20)
end

function M.sendTelemetry(job, curPlan, curPassInfo, logs, stateLabel, force)
  if not net.hasRadio() or not M.isPaired() then return end
  local now = computer.uptime()
  local interval = job.active and stateLabel ~= "DIGGING" and stateLabel ~= "HOLD" and stateLabel ~= "PAUSED" and 3 or 5
  if (not force) and (now - lastTelemAt) < interval then return end
  lastTelemAt = now
  tuneRadio(now)

  local activeTask = job.active and job.queue[job.activeIdx] or nil
  local plan = curPlan or (activeTask and tasks.buildScanPlan(activeTask, tools.getMaxAoe())) or nil
  local b = plan and plan.bounds or nil
  local totalSteps, doneSteps = plan and plan.totalSteps or 0, 0
  if plan and job.active then
    doneSteps = job.stepIdx
    for i = 1, math.min(job.laneIdx, plan.segCount) do doneSteps = doneSteps + plan.segments[i].steps end
  end

  local totalPasses = 0
  if activeTask then
    local stepY = (plan and plan.aoe == 3) and 3 or 1
    if activeTask.mode == "room" then
      totalPasses = math.max(1, math.ceil((activeTask.height or 1) / stepY))
    else
      totalPasses = math.max(job.passIdx, math.ceil(math.max(12, 60 + (activeTask.startY or 0)) / stepY))
    end
  end

  local eyes, seenQ, seen = nav.eyes(), nil, nil
  if eyes and nav.map and job.active then seenQ, seen = eyes.picture(nav.map) end
  local logTail = {}
  for i = math.max(1, #logs - 4), #logs do
    table.insert(logTail, logs[i])
  end

  net.sendPacket(pairCfg.baseModem or pairCfg.baseAddr, pairCfg.viaTunnel, "TELEM", {
    name = getRobotName(),
    unit = "DIGGER",
    st = stateLabel or "IDLE",
    active = job.active == true,
    atHome = job.atHome == true,
    bat = ui.batteryPct(),
    tool = tools.statusText(),
    toolPct = tools.toolPct(),
    free = nav.freeSlots(),
    slots = nav.usedSlots() + nav.freeSlots(),
    dug = nav.blocksDug,
    trips = job.trips,
    x = nav.pos.x, y = nav.pos.y, z = nav.pos.z, dir = nav.dir,
    qIdx = job.activeIdx, qLen = #job.queue,
    pIdx = job.passIdx, pTot = totalPasses,
    lIdx = job.laneIdx, sIdx = job.stepIdx,
    lCnt = plan and plan.laneCount or 0,
    sCnt = plan and plan.stepCount or 0,
    pSteps = totalSteps, pDone = doneSteps,
    axis = plan and plan.axis or "x",
    aoe = plan and plan.aoe or tools.getMaxAoe(),
    eye = eyes and 32 or 0, sq = seenQ, sm = seen, -- how far it sees, and what it has seen of this layer
    pk = plan and plan.key or 1, -- serpentine variant, lets COMPLEX redraw the same lanes
    task = activeTask and tasks.formatSummary(activeTask) or "NONE",
    mode = activeTask and activeTask.mode or "idle",
    minX = b and b.minX or 0, maxX = b and b.maxX or 0,
    minZ = b and b.minZ or 0, maxZ = b and b.maxZ or 0,
    walkY = curPassInfo and curPassInfo.walkY or nav.pos.y,
    logs = logTail,
  }, pairCfg.secret, SESSION_ID, pairCfg.unitId)
end

local function onModemMessage(ev, localAddr, senderAddr, port, dist, payload)
  local pkt = net.parseModemEvent(ev, localAddr, senderAddr, port, dist, payload)
  if not pkt or not M.isPaired() then return nil end
  if not pkt.verify(pairCfg.secret, pkt.type == "CMD") then return nil end

  local changed = (pairCfg.viaTunnel ~= pkt.viaTunnel)
    or ((not pkt.viaTunnel) and pkt.senderAddr and pairCfg.baseModem ~= pkt.senderAddr)
  pairCfg.viaTunnel = pkt.viaTunnel
  if not pkt.viaTunnel and pkt.senderAddr then pairCfg.baseModem = pkt.senderAddr end
  if pkt.type == "HI" and pkt.dist and pkt.dist > 0 then -- the answer to our telemetry: it really arrived with this much power
    heard = { dist = pkt.dist, x = nav.pos.x, y = nav.pos.y, z = nav.pos.z, at = computer.uptime() }
  end
  if changed then net.saveStore(pairCfg) end

  if pkt.type == "PING" then
    if getSnapshotFn then getSnapshotFn(false) end -- COMPLEX pings every 4 s: answer no more often than usual
    return nil
  elseif pkt.type == "UNPAIR" then
    pairCfg = {}
    net.saveStore(pairCfg)
    if onLog then onLog("Unpaired by Host") end
    return "remote_event"
  elseif pkt.type == "CMD" then
    local cmd = pkt.body and pkt.body.cmd
    if cmd == "RENAME" and type(pkt.body.name) == "string" and #pkt.body.name > 0 then
      pairCfg.robotName = pkt.body.name:sub(1, 18)
      net.saveStore(pairCfg)
      if onLog then onLog("Renamed: " .. pairCfg.robotName) end
      if getSnapshotFn then getSnapshotFn(true) end
      return nil
    end
    table.insert(remoteCmdQueue, pkt.body or {})
    net.sendPacket(pairCfg.baseModem or pairCfg.baseAddr, pairCfg.viaTunnel, "ACK", { cmd = cmd, ok = true }, pairCfg.secret, SESSION_ID, pairCfg.unitId)
    return "remote_cmd"
  end
  return nil
end

function M.init(uiMod, soundMod, toolsMod, navMod, logFn, snapFn)
  ui, sound, tools, nav, onLog, getSnapshotFn = uiMod, soundMod, toolsMod, navMod, logFn, snapFn
  SESSION_ID = math.floor((computer.uptime() * 1000) % 1000000)
  net.init()
  pairCfg = net.loadStore({})
  ui.setMessageHandler(onModemMessage)
end

function M.unpair()
  if M.isPaired() then
    net.sendPacket(pairCfg.baseModem or pairCfg.baseAddr, pairCfg.viaTunnel, "UNPAIR", {}, pairCfg.secret, SESSION_ID, pairCfg.unitId)
  end
  pairCfg = {}
  net.saveStore(pairCfg)
end

-- Step 1: Scan and select an available COMPLEX host from a list
local function selectHostScreen()
  local hosts = {} -- list of { addr, modemAddr, viaTunnel, name, dist }
  local seen = {}
  local sel = 1
  local lastScan = 0

  local function doScan()
    hosts, seen, sel = {}, {}, 1
    lastScan = computer.uptime()
    net.sendPacket(nil, false, "DISCOVER", { unit = "DIGGER" })
  end

  ui.setMessageHandler(function(ev, lAddr, sAddr, port, dist, payload)
    local pkt = net.parseModemEvent(ev, lAddr, sAddr, port, dist, payload)
    if not pkt or pkt.type ~= "HOST_INFO" then return nil end
    local b = pkt.body or {}
    local hid = pkt.src
    if not seen[hid] then
      seen[hid] = #hosts + 1
      table.insert(hosts, {
        addr = hid,
        modemAddr = pkt.senderAddr,
        viaTunnel = pkt.viaTunnel == true,
        name = tostring(b.name or ("HOST-" .. tostring(hid):sub(1, 4):upper())),
        dist = math.floor((pkt.dist or 0) + 0.5),
      })
      return "host_found"
    else
      local idx = seen[hid]
      hosts[idx].name = tostring(b.name or hosts[idx].name)
      hosts[idx].modemAddr = pkt.senderAddr
      hosts[idx].dist = math.floor((pkt.dist or 0) + 0.5)
    end
    return nil
  end)

  doScan()
  while true do
    local w, h = ui.size()
    ui.header("AVAILABLE HOSTS", net.radioSummary())
    ui.box(1, 2, w, h - 3, "SELECT COMPLEX HOST")

    if #hosts == 0 then
      local elapsed = computer.uptime() - lastScan
      ui.text(3, 5, elapsed < 2.0 and "Scanning nearby hosts..." or "No hosts found.", false, w - 6)
      ui.dimText(3, 7, "Press [R] to rescan.", w - 6)
    else
      local maxShow = h - 7
      for i = 1, math.min(#hosts, maxShow) do
        local hst = hosts[i]
        local tag = hst.viaTunnel and "TUNNEL" or (hst.dist .. "m")
        local label = string.format("%-18s [%s]", hst.name:sub(1, 18), tag)
        ui.menuRow(3, 2 + i, w - 4, label, "", sel == i, w - 8)
      end
    end

    ui.footer("Select target machine to begin PIN pairing", "[Ent]Select [R]Scan [Q]Back")
    local k = ui.waitKey(1.0)
    if k == "up" and #hosts > 0 then
      sel = (sel - 2) % #hosts + 1
    elseif k == "down" and #hosts > 0 then
      sel = sel % #hosts + 1
    elseif k == "r" then
      sound.confirm(); doScan()
    elseif (k == "enter" or k == "space") and #hosts > 0 then
      sound.confirm()
      return hosts[sel]
    elseif k == "q" or k == "back" or k == "esc" then
      return nil
    end
  end
end

-- Step 2: Mutual Dual-PIN Verification with the selected host
local function pairWithHost(host)
  local seed = math.floor((computer.uptime() * 100000) % 2147483647)
  math.randomseed(seed + 1337)
  local robotPin = string.format("%04d", math.random(1000, 9999))
  local nonce = net.randomHex(6)
  local rName = getRobotName()
  local pcPinBuf = ""
  local submitted = false
  local derivedSecret = nil
  local statusMsg = "Enter 4-digit code shown on " .. host.name
  local result = nil -- "ok" | "fail" | "cancel"
  local acceptedData = nil
  local lastInitSend = 0
  local lastVerifySend = 0
  local deadline = computer.uptime() + 90

  ui.setMessageHandler(function(ev, lAddr, sAddr, port, dist, payload)
    local pkt = net.parseModemEvent(ev, lAddr, sAddr, port, dist, payload)
    if not pkt then return nil end
    local b = pkt.body or {}
    if b.nonce ~= nonce then return nil end

    if pkt.type == "PAIR_CONFIRM" and submitted and derivedSecret then
      if b.target ~= computer.address() then return nil end
      local expectedB2R = net.sign("B2R:" .. nonce, derivedSecret)
      if b.proof == expectedB2R then
        acceptedData = {
          unitId = b.unitId or computer.address(),
          baseAddr = pkt.src,
          baseModem = pkt.senderAddr,
          baseName = b.baseName or host.name,
          secret = net.sign("KEY:" .. nonce, derivedSecret),
          robotName = b.assignedName or rName,
          viaTunnel = pkt.viaTunnel == true,
        }
        result = "ok"
        return "pair_done"
      end
    elseif pkt.type == "PAIR_FAIL" then
      result = "fail"
      return "pair_fail"
    end
    return nil
  end)

  sound.homeTrip()
  while computer.uptime() < deadline and not result do
    local now = computer.uptime()
    if (not submitted) and (now - lastInitSend) >= 3.0 then
      lastInitSend = now
      net.sendPacket(host.modemAddr, host.viaTunnel, "PAIR_INIT", {
        name = rName, unit = "DIGGER", nonce = nonce, bat = ui.batteryPct(),
      })
    elseif submitted and derivedSecret and (now - lastVerifySend) >= 1.5 then
      lastVerifySend = now
      local proof = net.sign("R2B:" .. nonce, derivedSecret)
      net.sendPacket(host.modemAddr, host.viaTunnel, "PAIR_VERIFY", {
        nonce = nonce, proof = proof, name = rName, unit = "DIGGER",
      })
    end

    local rem = math.max(0, math.ceil(deadline - now))
    local w, h = ui.size()
    ui.header("PAIRING", host.name:sub(1, 14))
    ui.box(1, 2, w, h - 3, "DUAL-PIN VERIFICATION")
    ui.text(3, 3, "Host       : " .. host.name, false, w - 4)
    ui.text(3, 5, "Robot Code : [ " .. robotPin .. " ]", true, w - 4)
    local dispPin = pcPinBuf .. string.rep("_", 4 - #pcPinBuf)
    ui.text(3, 7, "Host Code  : [ " .. dispPin .. " ]", not submitted, w - 4)
    ui.dimText(3, 9, statusMsg .. " (" .. rem .. "s)", w - 4)
    ui.footer("Type 4-digit Host Code + Enter", "[0-9]Code [Bksp]Del [Esc]Cancel")

    local k = ui.waitKey(0.5, true)
    if k == "esc" then
      result = "cancel"
      break
    elseif not submitted then
      if k == "back" and #pcPinBuf > 0 then
        pcPinBuf = pcPinBuf:sub(1, #pcPinBuf - 1)
      elseif k and #k == 1 and k >= "0" and k <= "9" and #pcPinBuf < 4 then
        pcPinBuf = pcPinBuf .. k
      elseif k == "enter" and #pcPinBuf == 4 then
        submitted = true
        derivedSecret = net.sign(robotPin .. ":" .. pcPinBuf, nonce)
        statusMsg = "Verifying with " .. host.name .. "..."
        lastVerifySend = 0
        sound.confirm()
      end
    end
  end

  return result, acceptedData
end

function M.runPairing()
  if not net.hasRadio() then
    sound.alert()
    ui.modal("NO RADIO", { "Install a Wireless or Linked Card." }, { "OK" }, nil, { danger = true })
    return
  end

  local host = selectHostScreen()
  if not host then
    ui.setMessageHandler(onModemMessage)
    return
  end

  local res, accepted = pairWithHost(host)
  ui.setMessageHandler(onModemMessage)

  if res == "ok" and accepted then
    pairCfg = accepted
    net.saveStore(pairCfg)
    net.sendPacket(pairCfg.baseModem or pairCfg.baseAddr, pairCfg.viaTunnel, "PAIR_DONE", { name = pairCfg.robotName }, pairCfg.secret, SESSION_ID, pairCfg.unitId)
    if onLog then onLog("Linked -> " .. pairCfg.baseName) end
    if getSnapshotFn then getSnapshotFn(true) end
    sound.complete()
    ui.modal("LINK ESTABLISHED", {
      "Host : " .. pairCfg.baseName,
      "Unit : " .. pairCfg.robotName,
    }, { "OK" }, 2)
    if getSnapshotFn then getSnapshotFn(true) end
  elseif res == "fail" then
    sound.alert()
    ui.modal("PAIRING FAILED", {
      "PIN verification mismatch.",
      "Check both 4-digit codes and retry.",
    }, { "OK" }, nil, { danger = true })
  end
end

return M
