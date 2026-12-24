-- MAXIM-ELECTRONICS // DIGGER Remote Link & Telemetry Bridge v1.0
-- Lazy-loaded ONLY when wireless modem or Linked Card (`tunnel`) is installed!
-- Keeps `digger.lua` ultra-compact for 384KB/512KB RAM robots.

local computer = require("computer")
local robot = require("robot")
local net = require("net")
local tasks = require("tasks")

local M = {}

local SESSION_ID = 0
local pairCfg = {}
local remoteCmdQueue = {}
local lastTelemAt = 0
local ui, sound, tools, nav = nil, nil, nil, nil
local onLog = nil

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
    return "PAIRED -> " .. (pairCfg.baseName or "COMPLEX") .. " [" .. getRobotName() .. "]"
  end
  return "UNPAIRED (" .. net.radioSummary() .. ")"
end

function M.baseName()
  return pairCfg.baseName or "BASE"
end

function M.popCmd()
  if #remoteCmdQueue == 0 then return nil end
  return table.remove(remoteCmdQueue, 1)
end

function M.sendTelemetry(job, curPlan, curPassInfo, logs, stateLabel, force)
  if not net.hasRadio() or not M.isPaired() then return end
  local now = computer.uptime()
  if (not force) and (now - lastTelemAt) < 1.2 then return end
  lastTelemAt = now

  local activeTask = job.active and job.queue[job.activeIdx] or nil
  local plan = curPlan or (activeTask and tasks.buildScanPlan(activeTask, tools.getMaxAoe())) or nil
  local b = plan and plan.bounds or nil
  local totalSteps = (plan and (plan.laneCount * plan.stepCount)) or 0
  local doneSteps = (plan and job.active and (job.laneIdx * plan.stepCount + job.stepIdx)) or 0

  local totalPasses = 0
  if activeTask then
    local stepY = (plan and plan.aoe == 3) and 3 or 1
    if activeTask.mode == "room" then
      totalPasses = math.max(1, math.ceil((activeTask.height or 1) / stepY))
    else
      totalPasses = math.max(job.passIdx, math.ceil(math.max(12, 60 + (activeTask.startY or 0)) / stepY))
    end
  end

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
    task = activeTask and tasks.formatSummary(activeTask) or "NONE",
    mode = activeTask and activeTask.mode or "idle",
    minX = b and b.minX or 0, maxX = b and b.maxX or 0,
    minZ = b and b.minZ or 0, maxZ = b and b.maxZ or 0,
    walkY = curPassInfo and curPassInfo.walkY or nav.pos.y,
    logs = logTail,
  }, pairCfg.secret, SESSION_ID, pairCfg.unitId)
end

local getSnapshotFn = nil

local function onModemMessage(ev, localAddr, senderAddr, port, dist, payload)
  local pkt = net.parseModemEvent(ev, localAddr, senderAddr, port, dist, payload)
  if not pkt or not M.isPaired() then return nil end
  if not pkt.verify(pairCfg.secret, pkt.type == "CMD") then return nil end

  -- Auto-heal route if Base PC modem/tunnel changed
  local changed = (pairCfg.viaTunnel ~= pkt.viaTunnel)
    or ((not pkt.viaTunnel) and pkt.senderAddr and pairCfg.baseModem ~= pkt.senderAddr)
  pairCfg.viaTunnel = pkt.viaTunnel
  if not pkt.viaTunnel and pkt.senderAddr then pairCfg.baseModem = pkt.senderAddr end
  if changed then net.saveStore(pairCfg) end

  if pkt.type == "PING" then
    if getSnapshotFn then getSnapshotFn(true) end
    return nil
  elseif pkt.type == "UNPAIR" then
    pairCfg = {}
    net.saveStore(pairCfg)
    if onLog then onLog("Unpaired by Base") end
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

function M.runPairing()
  if not net.hasRadio() then
    sound.alert()
    ui.modal("NO WIRELESS CARD", {
      "Install a Tier 1/2 Wireless Card",
      "or Linked Card to pair with Base.",
    }, { "OK" })
    return
  end

  local pin = tostring(math.random(1000, 9999))
  local nonce = net.randomHex(6)
  local rName = getRobotName()
  local deadline = computer.uptime() + 60
  local lastBeacon = 0
  local accepted = nil

  ui.setMessageHandler(function(ev, lAddr, sAddr, port, dist, payload)
    local pkt = net.parseModemEvent(ev, lAddr, sAddr, port, dist, payload)
    if not pkt or pkt.type ~= "PAIR_ACCEPT" then return nil end
    local b = pkt.body or {}
    if b.target ~= computer.address() or b.nonce ~= nonce then return nil end
    if b.auth ~= net.sign(pin .. ":" .. nonce, tostring(b.secret or "")) then return nil end
    accepted = {
      unitId = b.unitId or computer.address(),
      baseAddr = pkt.src,
      baseModem = pkt.senderAddr,
      baseName = b.baseName or "COMPLEX",
      secret = b.secret,
      robotName = b.assignedName or rName,
      viaTunnel = pkt.viaTunnel,
    }
    return "pair_ok"
  end)

  sound.homeTrip()
  while computer.uptime() < deadline and not accepted do
    local now = computer.uptime()
    if (now - lastBeacon) >= 2.0 then
      lastBeacon = now
      net.sendPacket(nil, false, "PAIR_REQ", {
        name = rName, unit = "DIGGER", pin = pin, nonce = nonce,
        aoe = tools.getMaxAoe(), geo = nav.hasGeolyzer(), bat = ui.batteryPct(),
      })
    end
    local rem = math.max(0, math.ceil(deadline - now))
    local w, h = ui.size()
    ui.header("COMPLEX LINK", net.radioSummary())
    ui.box(1, 2, w, h - 3, "PAIRING")
    ui.text(3, 4, "Unit      : " .. rName, false, w - 4)
    ui.text(3, 5, "Auth Code : [ " .. pin .. " ]", true, w - 4)
    ui.text(3, 7, "Awaiting COMPLEX approval (" .. rem .. "s)", false, w - 4)
    ui.footer("Confirm code on Base Terminal", "[Q/Esc] Cancel")
    local k = ui.waitKey(0.5)
    if k == "q" or k == "back" then break end
  end

  ui.setMessageHandler(onModemMessage)
  if accepted then
    pairCfg = accepted
    net.saveStore(pairCfg)
    net.sendPacket(pairCfg.baseModem or pairCfg.baseAddr, pairCfg.viaTunnel, "PAIR_DONE", { name = pairCfg.robotName }, pairCfg.secret, SESSION_ID, pairCfg.unitId)
    if onLog then onLog("Paired -> " .. pairCfg.baseName) end
    if getSnapshotFn then getSnapshotFn(true) end
    sound.complete()
    ui.modal("LINK ESTABLISHED", {
      "Host : " .. pairCfg.baseName,
      "Unit : " .. pairCfg.robotName,
      "Auto-closing...",
    }, { "OK" }, 2)
    if getSnapshotFn then getSnapshotFn(true) end
  end
end

return M
