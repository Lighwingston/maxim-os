-- MAXIM-ELECTRONICS // Navigation & Excavation Engine v9.0
-- Timing facts (OpenComputers 1.8.10 + server settings.conf) this engine is built around:
--   * robot.forward() into a block costs the same 0.4 s as a real move -> swing first, never bump.
--   * swing time depends only on the CENTRE block; the other 8 blocks of a 3x3 hit are free.
--   * detect/select/durability/analyze cost 1 tick each -> none of them runs per block.
--   * without a Hover Upgrade a robot cannot rise >8 blocks above ground unless it touches a wall.

local robot = require("robot")
local computer = require("computer")
local component = require("component")
local sides = require("sides")
local os = require("os")
local tasks = require("tasks")

local M = {}

local DX = { [0] = 1, [1] = 0, [2] = -1, [3] = 0 }
local DZ = { [0] = 0, [1] = 1, [2] = 0, [3] = -1 }
local SWING = { [sides.front] = robot.swing, [sides.up] = robot.swingUp, [sides.down] = robot.swingDown }

M.pos = { x = 0, y = 0, z = 0 }
M.dir = 0
M.blocksDug = 0
M.reserve = 0 -- energy that must be left on arrival at the dock (way to a remote charger)
M.onPose = nil -- function(x, y, z, dir): crash-safe position log

-- OpenComputers moves the robot first and pauses 0.4 s afterwards, so the INTENDED pose is logged before the
-- call and taken back only if the move fails: a power cut in that pause still finds the right position on disk.
local function logPose(x, y, z, dir) if M.onPose then M.onPose(x, y, z, dir) end end
local function posed() logPose(M.pos.x, M.pos.y, M.pos.z, M.dir) end

local trail = {} -- breadcrumbs: the last steps without loops, to back out of a tunnel under a bedrock overhang
local cfg, tools, geo, radar = nil, nil, nil, nil
local invSize = 16
local zone = nil      -- where digging is allowed: { b = bounds, yMin, yMax }
local hardHits = 0    -- unbreakable blocks met in this layer (no geolyzer only)
local gained, slow = 0, false -- no geolyzer: items the last swing brought in (9 = a full 3x3), and did it take long?
local blindKind = {}   -- blind: direction -> tool that worked there last
local unsure, sideWait = false, 0 -- blind: the slice we stand in may still hold blocks / steps until the sides are checked
M.onLearn = nil       -- function(info, kind): a mod block turned out to need another tool
local mayBridge = false -- filler blocks may only be placed on the way to/from the dock over a deep pit

local function getRadar()
  if not geo then return nil end
  if not radar then
    computer.freeMemory()
    local ok, mod = pcall(require, "radar")
    if not ok then M.radarError = tostring(mod); geo = nil; return nil end -- not enough memory: dig without eyes
    if mod then
      radar = mod
      radar.init(cfg, tools, M)
      if zone then radar.setPass(zone.b, zone.lo, zone.hi) end
    end
  end
  return radar
end

M.map = nil -- the layer map the digger works with right now (shown on COMPLEX)

function M.releaseRadar()
  radar, M.map = nil, nil
  package.loaded["radar"] = nil
  computer.freeMemory()
end

function M.init(config, toolsMod)
  cfg, tools = config, toolsMod
  invSize = robot.inventorySize() or 16
  geo = component.isAvailable("geolyzer") and component.geolyzer or nil
  radar = nil
end

function M.hasGeolyzer() return geo ~= nil end
function M.isCompassCalibrated() return radar ~= nil and radar.isCalibrated() end
function M.compassYaw() return radar and radar.yaw() or nil end
function M.setCompassYaw(yaw) local r = yaw and getRadar(); if r then r.setYaw(yaw) end end
function M.calibrateCompassByMove()
  local r = getRadar()
  if not r then return false end
  if not r.isCalibrated() and component.isAvailable("navigation") then -- a Navigation Upgrade knows it without a test move
    local ok, f = pcall(component.navigation.getFacing)
    local d = ok and ({ [5] = 0, [3] = 1, [4] = 2, [2] = 3 })[f]
    if d then r.setYaw((d - M.dir) % 4) end
  end
  return r.calibrateCompassByMove()
end
function M.eyes() return M.isCompassCalibrated() and radar or nil end -- scanner module, once it knows its direction
function M.leftCount() return radar and radar.leftCount() or 0 end
function M.cleanLeftovers(wideOk, onStatus, checkServiceFn, minHits)
  if not M.isCompassCalibrated() then return 0, "ok" end
  return radar.cleanLeftovers(wideOk, onStatus, checkServiceFn, minHits)
end

-- Dig limits: the rows of the current layer plus everything already passed (never above/below the task).
function M.setPass(plan, passInfo, up, keepLeft)
  zone = { b = plan.bounds, deep = passInfo.deep, up = up, yMin = up and passInfo.taskYMin or passInfo.yMin, yMax = up and passInfo.yMax or passInfo.taskYMax,
    lo = passInfo.yMin, hi = passInfo.yMax, lanes = plan.segments }
  unsure, sideWait, blindKind = true, 0, {}
  if not keepLeft then hardHits = 0 end
  if radar then radar.setPass(plan.bounds, passInfo.yMin, passInfo.yMax, keepLeft) end
end

-- Exact worst-case energy needed to safely walk home from (x, y, z) with buffer, by default from here
M.thrift = 1 -- 1 = full safety margin; smaller after trips on which nothing was dug (big area, small battery)
local function perBlock() return math.max(26, M.moveCost * (1.2 + 0.3 * M.thrift)) end
-- Second result = the part of it that is only a safety margin
function M.returnEnergyNeeded(x, y, z)
  x, y, z = x or M.pos.x, y or M.pos.y, z or M.pos.z
  local dist, per = math.abs(x) + math.abs(y) + math.abs(z), perBlock()
  local pillar = 0 -- a dock in the middle of the pit without a Hover Upgrade: the way up is built block by block
  if zone and not cfg.hasHoverUpgrade and not tasks.isOnBoundaryXZ(zone.b, 0, 0) then pillar = math.abs(y) * 300 * per / 26 end
  local slack = math.min(2500 * per / 26, math.max(2500, (computer.maxEnergy() or 0) * 0.2)) * M.thrift
  return dist * per + pillar + slack + M.reserve, slack
end

-- With a target: is there enough to go there first and home from there?
function M.needsLowEnergyReturn(tx, ty, tz)
  local maxE = computer.maxEnergy() or 1
  local curE = computer.energy() or 0
  local pct = (maxE > 0) and ((curE / maxE) * 100) or 100
  if tx and pct < 90 then
    local way = math.abs(tx - M.pos.x) + math.abs(ty - M.pos.y) + math.abs(tz - M.pos.z)
    if curE <= M.returnEnergyNeeded(tx, ty, tz) + way * perBlock() then return true end
  end
  return (pct <= (cfg.lowEnergyPct or 18)) or (curE <= M.returnEnergyNeeded())
end

function M.analyze(side)
  if not geo then return nil end
  local ok, info = pcall(geo.analyze, side)
  return (ok and type(info) == "table") and info or nil
end

function M.relSide(targetDir)
  local diff = (targetDir - M.dir) % 4
  if diff == 0 then return sides.front end
  if diff == 1 then return sides.right end
  if diff == 2 then return sides.back end
  return sides.left
end

function M.setPose(x, y, z, dir)
  M.pos.x, M.pos.y, M.pos.z = x or 0, y or 0, z or 0
  M.dir = (dir or 0) % 4
  trail = {}
end

function M.getPose() return { x = M.pos.x, y = M.pos.y, z = M.pos.z, dir = M.dir } end
function M.atHome() return M.pos.x == 0 and M.pos.y == 0 and M.pos.z == 0 end

function M.dirName(d)
  d = d or M.dir
  return d == 0 and "+X" or d == 1 and "+Z" or d == 2 and "-X" or "-Z"
end

local function crumb()
  local k = (M.pos.x + 512) + (M.pos.y + 512) * 1024 + (M.pos.z + 512) * 1048576
  local n = #trail
  for i = n, math.max(1, n - 30), -1 do
    if trail[i] == k then
      for j = n, i + 1, -1 do trail[j] = nil end
      return
    end
  end
  trail[n + 1] = k
  if n >= 48 then table.remove(trail, 1) end
end

-- One raw move without digging: sign = 1 forward, -1 back
function M.nudge(sign)
  local x, z = M.pos.x + DX[M.dir] * sign, M.pos.z + DZ[M.dir] * sign
  logPose(x, M.pos.y, z, M.dir)
  local ok = (sign > 0 and robot.forward or robot.back)()
  if ok then M.pos.x, M.pos.z = x, z; crumb() else posed() end
  return ok
end

-- What a move really costs on this server is measured, not assumed: its settings may differ from the usual ones.
M.moveCost = 18
local function pay(e0)
  local d = e0 - computer.energy()
  if d > 0 and d < 1000 then M.moveCost = M.moveCost + (d - M.moveCost) * 0.1 end -- (not while it is being charged)
end

local function turn(fn, delta)
  local d = (M.dir + delta) % 4
  logPose(M.pos.x, M.pos.y, M.pos.z, d)
  if fn() then M.dir = d else posed() end
end

function M.turnLeft() turn(robot.turnLeft, 3) end
function M.turnRight() turn(robot.turnRight, 1) end

function M.face(targetDir)
  targetDir = targetDir % 4
  for _ = 1, 8 do
    local diff = (targetDir - M.dir) % 4
    if diff == 0 then return true end
    if diff == 3 then M.turnLeft() else M.turnRight() end
  end
  return false
end

-------------------------------------------------------------------------------
-- Swinging

-- One swing. wide = full 3x3, otherwise Shift+Dig (sneaky) 1x1. exact = the caller counts the 3x3 neighbours itself.
-- The centre block decides everything (tool, time, 3x3 or not), so it is identified before every swing.
-- Returns "dug" | "air" | "entity" | "bedrock" | "hard" (not breakable with our tools, but not bedrock), and for
-- "dug" also whether the tool suited the block (false = only the centre broke, nil = unknown).
-- hardness = what the scanner saw there: while blocks of one hardness keep suiting the equipped tool, only every
-- 12th of them is identified (1 tick and 10 energy each); a slow swing ends that trust at once.
local trust = {} -- hardness bucket -> { tool type, good swings in a row }
function M.strike(side, wide, exact, hardness)
  local swing = SWING[side]
  local aoe = wide and 3 or 1
  local minDur = cfg.minToolDurability
  local bucket = hardness and hardness > 0.35 and math.floor(hardness * 4 + 0.5) or nil
  local t = bucket and trust[bucket]
  local known = t and t[1] == tools.getCurrentType() and t[2] >= 4 and t[2] % 12 ~= 0
  local info = known and { name = "?", hardness = bucket / 4 } or M.analyze(side)
  if known then t[2] = t[2] + 1
  elseif info then
    local kind = tools.toolKindForBlock(info)
    if not kind then return "air" end
    if kind == "bedrock" then return "bedrock" end
    tools.prepareForBlock(info, minDur, aoe)
    if radar then radar.noteKind(info.hardness or 0, kind) end
  end

  local before = not geo and tools.snapshotCounts() or nil
  for attempt = 1, 2 do
    local sneak = not wide and tools.getCurrentAoe() > 1
    local t0 = computer.uptime()
    local ok, what = swing(nil, sneak)
    if ok then
      if what == "entity" then os.sleep(0.2); return "entity" end
      local dt, suited = computer.uptime() - t0, nil
      if info then
        suited = tools.judge(info, dt)
        if bucket and not (known and suited) then
          local good = suited and t and t[1] == tools.getCurrentType()
          trust[bucket] = suited and { tools.getCurrentType(), good and t[2] + 1 or 1 } or nil
        end
        if known then -- not identified, nothing to learn
        elseif suited == false then
          local kind = tools.learnMiss(info)
          if kind and M.onLearn then M.onLearn(info, kind) end
        elseif suited then
          if attempt == 2 then tools.learnHit(info) else tools.learnGood(info) end
        end
      elseif before then
        local slot
        gained, slot = tools.gained(before)
        slow = dt >= 0.6
        if wide and gained <= 2 then
          suited = false
          tools.adaptFromPickup(slot, slow, minDur, aoe)
        end
      end
      M.blocksDug = M.blocksDug + ((wide and not exact and suited ~= false and tools.getCurrentAoe() == 3) and 9 or 1)
      return "dug", suited
    end
    if what == "air" then return "air" end
    if known then trust[bucket] = nil; return M.strike(side, wide, exact) end
    -- Not breakable with this tool: try the other one once
    if attempt == 2 or not tools.swapAlternate(minDur, aoe) then break end
  end
  if geo then return "hard" end
  -- Without a geolyzer bedrock looks like any other unbreakable block: believe it after three of them in one layer
  hardHits = hardHits + 1
  return hardHits >= 3 and "bedrock" or "hard"
end

local function canDig(x, y, z)
  if x == 0 and z == 0 and zone then -- service shaft between the dock and the layer, never beyond the task
    if zone.up then return y > 0 and y <= zone.yMax end
    return y < 0 and (zone.deep or y >= zone.yMin)
  end
  return zone ~= nil and tasks.inBoundsXZ(zone.b, x, z) and (zone.deep or y >= zone.yMin) and y <= zone.yMax
end

-- 1x1 lanes: front + the blocks above/below, all with Shift so nothing outside the area is touched
local function workNarrow(dir, passInfo, last)
  local r = "clear"
  local fx, fz = M.pos.x + DX[dir], M.pos.z + DZ[dir]
  if not last and canDig(fx, M.pos.y, fz) then r = M.strike(sides.front, false) end
  if M.pos.y + 1 <= passInfo.yMax and passInfo.digUp then M.strike(sides.up, false) end
  if M.pos.y - 1 >= passInfo.yMin and passInfo.digDown then M.strike(sides.down, false) end
  return r
end

-------------------------------------------------------------------------------
-- Moving

local function placeFiller()
  if not component.isAvailable("inventory_controller") then return false end
  local ic = component.inventory_controller
  local prev = robot.select()
  for slot = 1, invSize do
    if not (tools and tools.isProtectedSlot(slot)) then
      local ok, stack = pcall(ic.getStackInInternalSlot, slot)
      if ok and stack and stack.size and stack.size > 0 then
        local n = string.lower(stack.name or "")
        if n == "minecraft:cobblestone" or n == "minecraft:dirt" or n == "minecraft:stone" then
          robot.select(slot)
          local placed = robot.placeDown()
          robot.select(prev)
          if placed then return true end
        end
      end
    end
  end
  robot.select(prev)
  return false
end

-- Over a deep pit without a Hover Upgrade: lay a filler block under the robot and walk on it.
-- The first block needs something to stick to, so step back to the wall and start the bridge there.
local function tryBridgeDown()
  if placeFiller() then return true end
  if not M.nudge(-1) then return false end
  placeFiller()
  return M.nudge(1) and placeFiller()
end

local MOVE = {
  [sides.front] = { robot.forward, robot.detect },
  [sides.up] = { robot.up, robot.detectUp },
  [sides.down] = { robot.down, robot.detectDown },
}

-- One move. If blocked, digs 1x1 (or 3x3 when wide) where digging is allowed.
-- Errors: "bedrock" | "hard" (unbreakable for us) | "blocked" (not our block) | "hover_limit"
-- open = the previous swing opened this cell. Otherwise look first (1 tick): bumping costs 10 ticks, and a power cut
-- during a bump leaves the saved position one block off.
local function step(side, wide, open)
  local dx, dy, dz = 0, 0, 0
  if side == sides.up then dy = 1 elseif side == sides.down then dy = -1 else dx, dz = DX[M.dir], DZ[M.dir] end
  local nx, ny, nz = M.pos.x + dx, M.pos.y + dy, M.pos.z + dz
  local inside = canDig(nx, ny, nz)
  if not open then
    local solid, what = MOVE[side][2]()
    if solid and inside then
      local r = M.strike(side, wide)
      if r == "bedrock" or r == "hard" then return false, r end
    elseif solid and what ~= "entity" then return false, "blocked" end
  end
  for _ = 1, 24 do
    logPose(nx, ny, nz, M.dir)
    local e0 = computer.energy()
    local ok, reason = MOVE[side][1]()
    if ok then
      pay(e0)
      M.pos.x, M.pos.y, M.pos.z = nx, ny, nz
      crumb()
      return true
    end
    posed()
    if reason == "impossible move" then
      if not mayBridge or cfg.hasHoverUpgrade or side ~= sides.front or not tryBridgeDown() then return false, "hover_limit" end
    elseif reason == "not enough energy" then
      return false, "energy"
    elseif reason == "entity" then
      SWING[side](); os.sleep(0.3)
    elseif inside then
      local r = M.strike(side, wide)
      if r == "bedrock" or r == "hard" then return false, r end
    else
      local _, what = MOVE[side][2]()
      if what ~= "entity" then return false, "blocked" end
      SWING[side](); os.sleep(0.3)
    end
  end
  return false, "blocked"
end

-- One raw move for the autopilot: never digs, never bridges. side = "front" | "up" | "down"
function M.fly(side)
  local s = side == "up" and sides.up or side == "down" and sides.down or sides.front
  local x, y, z = M.pos.x, M.pos.y, M.pos.z
  if s == sides.up then y = y + 1 elseif s == sides.down then y = y - 1 else x, z = x + DX[M.dir], z + DZ[M.dir] end
  logPose(x, y, z, M.dir)
  local e0 = computer.energy()
  local ok, reason = MOVE[s][1]()
  if ok then pay(e0); M.pos.x, M.pos.y, M.pos.z = x, y, z else posed() end
  return ok, reason
end

function M.up() return step(sides.up) end
function M.down() return step(sides.down) end

-- Clear single cells around the robot that no 3x3 swing can take (leaves, wood, mixed corners): one column after the
-- other, moving up and down inside the lane. need(a, c) -> true if the cell a rows up, c columns to the right of `dir`
-- has to go; hit(a, c, result) reports the swing. Ends where it started.
function M.sweepRing(dir, need, hit)
  local y0 = M.pos.y
  local function levels(c) -- rows to visit, nearest end first
    local out, here = {}, M.pos.y - y0
    for a = -1, 1 do if need(a, c) then out[#out + 1] = a end end
    if #out > 1 and math.abs(out[#out] - here) < math.abs(out[1] - here) then
      local r = {}
      for i = #out, 1, -1 do r[#r + 1] = out[i] end
      out = r
    end
    return out
  end
  local first = (M.dir == (dir + 1) % 4) and 1 or -1
  for i = 0, 1 do
    local c = i == 0 and first or -first
    for _, a in ipairs(levels(c)) do
      if M.moveToY(y0 + a) then
        M.face(dir + c)
        hit(a, c, (M.strike(sides.front, false, true)))
      end
    end
  end
  return M.moveToY(y0)
end

-- No scanner. A 3x3 swing that brought in all blocks of its slice left nothing; after anything less the slice is
-- "unsure" and is checked from inside: up, down and (every 3rd step) both sides, one by one where 3x3 does not work.
-- The right tool is remembered per direction: often one row of the lane is dirt and the rest is stone.
local function tryBlind(side, key)
  local want = blindKind[key]
  if want and want ~= tools.getCurrentType() then tools.equipKind(want, cfg.minToolDurability, 3) end
  local had = tools.getCurrentType()
  local r = M.strike(side, true)
  if r ~= "dug" then return r, false end
  blindKind[key] = tools.getCurrentType()
  -- no drops at all (leaves) or slow (wrong tool) and no better tool at hand: things break one by one here
  return r, had == blindKind[key] and (gained == 0 or gained <= 2 and slow)
end

-- Blocks a full slice of this lane has: 9, or 6 / 3 where the lane overlaps one that is already dug
local function sliceBlocks(dir)
  local across, n, mine = (dir % 2 == 0) and "z" or "x", 9, nil
  for i = 1, zone.lanes and #zone.lanes or 0 do
    local sg = zone.lanes[i]
    if (sg.dir % 2 == 0) ~= (dir % 2 == 0) then return 9 end
    local c = across == "z" and sg.z1 or sg.x1
    if c == M.pos[across] then mine = i; break end
  end
  if mine and mine > 1 then
    local a, b = zone.lanes[mine], zone.lanes[mine - 1]
    n = 3 * math.min(3, math.abs(across == "z" and a.z1 - b.z1 or a.x1 - b.x1))
  end
  return n
end

local function workBlind(dir, last)
  local here = unsure
  local r = tryBlind(sides.front, 0)
  unsure = r ~= "dug" or gained < sliceBlocks(dir)
  if not (here or last and unsure) then sideWait = 0; return r end
  local _, s1 = tryBlind(sides.up, 2)
  local _, s2 = tryBlind(sides.down, 3)
  local single = s1 or s2
  if last or single or sideWait <= 0 then
    for c = -1, 1, 2 do
      local d = (dir + c) % 4
      if canDig(M.pos.x + DX[d], M.pos.y, M.pos.z + DZ[d]) then
        M.face(d)
        local _, s = tryBlind(sides.front, c)
        single = single or s
      end
    end
    sideWait = 3
  end
  sideWait = sideWait - 1
  if single then
    M.sweepRing(dir, function(a, c)
      return a ~= 0 and canDig(M.pos.x + DX[(dir + c) % 4], M.pos.y, M.pos.z + DZ[(dir + c) % 4])
    end, function() end)
  end
  M.face(dir)
  return r
end

-- Dig everything reachable from the current lane cell. Returns "bedrock" when the way ahead is unbreakable.
function M.work(dir, wide, passInfo, last)
  M.face(dir)
  if not wide then return workNarrow(dir, passInfo, last) end
  if M.isCompassCalibrated() then
    local r = radar.work(dir, last)
    if r then return r end
  end
  local pre = geo and radar and not radar.isCalibrated() and radar.geoScan(-1, -1, 0, 3, 3, 1) or nil
  if not pre then return workBlind(dir, last) end
  local r = M.strike(sides.front, true)
  if r == "dug" then radar.calibrateFromFrontDig(pre) end -- the block that vanished shows where front is
  M.strike(sides.up, true)
  M.strike(sides.down, true)
  return r
end

-- Lane step: the cell ahead was opened by the previous swing, so move first, then open the next slice.
-- look = nothing was dug in this direction yet: check first instead of bumping into the wall
function M.advance(dir, wide, passInfo, last, look)
  -- Side blocks taken from one row lower may have been the last grip over a cave: never dig on at the wrong height
  if M.pos.y ~= passInfo.walkY and not M.moveToY(passInfo.walkY) then return false, "hover_limit" end
  M.face(dir)
  local ok, err = step(sides.front, wide, not look)
  if not ok then return false, err end
  return true, M.work(dir, wide, passInfo, last)
end

-- An unbreakable block stands in the lane: climb over it and come back down to the lane's own row.
function M.hop(dir)
  local y = M.pos.y
  M.face(dir)
  if step(sides.up) then
    if step(sides.front) and step(sides.front) and M.moveToY(y) then return true end
  end
  return false
end

function M.moveToY(ty)
  while M.pos.y ~= ty do
    local ok, err = step(M.pos.y < ty and sides.up or sides.down)
    if not ok then return false, err end
  end
  return true
end

-- Over a deep cave there is nothing to hold on to (flight limit 8). Going down always works, and next to a wall the
-- robot can climb: so sink until it can fly again, cross, and climb the wall on the other side back to height y.
-- One step of that towards the facing direction: true = moved one cell ahead, "up"/"down" = changed height, or false, err.
local function crossStep(y)
  if M.pos.y < y and MOVE[sides.front][2]() then
    local ok, err = step(sides.up)
    return ok and "up", err
  end
  local bridge = mayBridge
  mayBridge = false -- filler blocks are the last resort: they stay behind
  local ok, err = step(sides.front)
  mayBridge = bridge
  if ok then return true end
  if err == "hover_limit" and M.pos.y > y - 64 then -- (64: never follow a hole into the void)
    -- Every failed try is a moment in which a power cut would shift the saved position, so sink in one go.
    local depth, n = geo and radar and radar.depthBelow() or nil, 0
    for _ = 1, depth and math.max(1, depth - 8) or 3 do
      if not step(sides.down) then break end
      n = n + 1
    end
    if n > 0 then return "down" end
    if bridge then return step(sides.front) end
  end
  return false, err
end

-- Lane version: go on in direction dir until there is something to dig again at height y (max n cells).
-- Returns the cells passed and whether the robot is back at height y.
function M.cross(dir, n, y)
  local done = 0
  M.face(dir)
  while done < n do
    if M.pos.y == y and done > 0 then -- blocks anywhere in this part of the lane, not only straight ahead: go on digging
      local near = M.isCompassCalibrated() and radar.anyNear(dir)
      if near or near == nil and (robot.detect() or robot.detectDown()) then return done, true end
      if near == false and robot.detect() then return done, true end
    end
    local r = crossStep(y)
    if not r then return done, false end
    if r == true then done = done + 1 end
  end
  return done, (M.moveToY(y))
end

-- Straight travel to (tx, tz); firstAxis = "x" | "z". Climbs over bedrock bumps, never tunnels under them.
-- Over a deep cave it sinks and climbs again behind it, so check pos.y afterwards.
function M.moveToXZ(tx, tz, firstAxis)
  local wantY = M.pos.y
  if zone and not zone.up then wantY = math.max(wantY, zone.lo + 1) end
  local function along(axis, target)
    while M.pos[axis] ~= target do
      local up = target > M.pos[axis]
      M.face(axis == "x" and (up and 0 or 2) or (up and 1 or 3))
      local ok, err = crossStep(wantY)
      if not ok and not ((err == "bedrock" or err == "hard") and zone and M.pos.y < zone.yMax and step(sides.up)) then return false, err end
    end
    return true
  end
  local a, b = "x", "z"
  if firstAxis == "z" then a, b = "z", "x" end
  local t = { x = tx, z = tz }
  local ok, err = along(a, t[a])
  if not ok then return false, err end
  return along(b, t[b])
end

function M.goTo(x, y, z)
  if M.pos.y < y and not M.moveToY(y) and (not zone or zone.up) then return false end -- else: go low, climb over there
  if not M.moveToXZ(x, z) and not M.moveToXZ(x, z, "z") then
    -- High up in an "up" room: hold on to the uncut ceiling instead
    if not zone or M.pos.y >= zone.yMax or not M.moveToY(zone.yMax) or not M.moveToXZ(x, z) then return false end
  end
  return M.moveToY(y)
end

-- Vertical entry into a layer: 3x3 plunge that leaves a clean 3x3x3 room to start the first lane from.
function M.plunge(ty, wide, passInfo)
  local s = ty < M.pos.y and sides.down or sides.up
  local dy = s == sides.down and -1 or 1
  while M.pos.y ~= ty do
    local ok, err = step(s, wide)
    if not ok then return false, err end
    local ny = M.pos.y + dy
    if ny >= passInfo.yMin and ny <= passInfo.yMax then
      if M.strike(s, wide) == "bedrock" and M.pos.y ~= ty then return false, "bedrock" end
    end
  end
  return true
end

-- Column used to climb in and out: the dock column if it runs along a wall, else the nearest wall.
local function shaftXZ(b)
  if cfg.hasHoverUpgrade or not b then return 0, 0 end
  return tasks.wallShaftXZ(b, 0, 0) -- fixed column, so a bridge to a centre dock is built only once
end

local function crossAxis(plan) return (plan and plan.axis == "x") and "z" or "x" end

-- Climb to height ty along the pit wall. Where a cave opened the wall there is nothing to hold on to:
-- drop back to the last grip, walk along the edge and try the next column.
-- Every try costs energy: stop looking while there is still enough for the safe way (dock column, pillar of filler).
local function climb(ty, b)
  for _ = 1, 40 do
    local need, slack = M.returnEnergyNeeded()
    if (computer.energy() or 0) < need - M.reserve - slack * 0.6 then return false end
    local ok, err = M.moveToY(ty)
    if ok then return true end
    if err ~= "hover_limit" or not step(sides.down) then return false end
    local x, z = M.pos.x, M.pos.z
    M.face(z == b.minZ and x < b.maxX and 0 or x == b.maxX and z < b.maxZ and 1 or z == b.maxZ and x > b.minX and 2 or 3)
    if not step(sides.front) then return false end
  end
  return false
end

-- Last resort where nothing can be touched: sink to a spot where a filler block sticks, then rise on a pillar of filler.
local function pillar(ty)
  local up = M.moveToY(ty)
  for _ = 1, 64 do
    if up or placeFiller() then break end
    if not step(sides.down) then return false end
  end
  while M.pos.y < ty do
    if not step(sides.up) then return false end
    if M.pos.y < ty and not placeFiller() then return false end
  end
  return true
end

-- Go to the dock. Returns true ONLY when really at (0, 0, 0).
local function walkHome(plan, ctx)
  local b = plan and plan.bounds or nil
  local first = crossAxis(plan) -- finished lanes lie sideways of the current one, so go across first
  if M.pos.y ~= 0 and b then
    if ctx.vertical == "up" then
      -- crawl under the uncut ceiling when high up (wall/ceiling contact), else use the finished layer below
      local lvl = (ctx.passIdx > 1 and M.pos.y <= 8) and M.pos.y - 3 or M.pos.y
      if M.pos.y > 8 and zone then lvl = zone.yMax end
      M.moveToY(math.max(0, lvl))
      if not M.moveToXZ(0, 0, first) then M.moveToXZ(0, 0, first == "x" and "z" or "x") end
    else
      local top = math.min(-1, ctx.startY - 1)
      if ctx.baseY then M.moveToY(math.min(top, ctx.baseY + (ctx.passIdx > 1 and 3 or 0))) -- below the layer: back up first
      elseif ctx.passIdx > 1 then M.moveToY(math.min(top, M.pos.y + 3)) end -- finished layer above: free way
      local sx, sz = shaftXZ(b)
      if not M.moveToXZ(sx, sz, first) then M.moveToXZ(sx, sz, first == "x" and "z" or "x") end
      if not climb(top, b) then pillar(top) end -- then along the wall / under the ceiling to the dock column
    end
  end
  if M.pos.x ~= 0 or M.pos.z ~= 0 then
    if not M.moveToXZ(0, 0, first) then M.moveToXZ(0, 0, first == "x" and "z" or "x") end
  end
  if M.pos.x == 0 and M.pos.z == 0 then
    if mayBridge then pillar(0) else M.moveToY(0) end
  end
  if not M.atHome() then return false end
  M.face(0)
  return true
end

-- In a one-block pocket under bedrock: back out through the open side and rise there.
local function leavePocket()
  for d = 0, 3 do
    M.face(d)
    if step(sides.front) then
      if step(sides.up) then return true end
      M.face(d + 2)
      if not step(sides.front) then return false end
    end
  end
  return false
end

-- Walk back the way we came, at least `least` steps, until the robot can rise.
local function backtrack(least)
  while #trail > 1 do
    local k = trail[#trail - 1]
    local dx, dy, dz = k % 1024 - 512 - M.pos.x, math.floor(k / 1024) % 1024 - 512 - M.pos.y, math.floor(k / 1048576) - 512 - M.pos.z
    if math.abs(dx) + math.abs(dy) + math.abs(dz) ~= 1 then return false end
    if dy == 0 then M.face(dx == 1 and 0 or dz == 1 and 1 or dx == -1 and 2 or 3) end
    if not step(dy == 1 and sides.up or dy == -1 and sides.down or sides.front) then return false end
    least = least - 1
    if least <= 0 and dy ~= -1 and step(sides.up) then return true end
  end
  return false
end

function M.returnHome(plan, ctx)
  mayBridge = ctx.vertical ~= "up"
  local ok = walkHome(plan, ctx)
  for i = 1, 6 do -- a rise may end in another pocket: go back further every time
    if ok or not (backtrack(i * i - i) or leavePocket()) then break end
    ok = walkHome(plan, ctx)
  end
  mayBridge = false
  return ok
end

-- Travel from anywhere to a lane cell of the current layer. fresh = layer not started yet (plunge in wide).
function M.goToWork(target, plan, passInfo, ctx, fresh, wide)
  local p, up = M.pos, ctx.vertical == "up"
  local alongAxis = plan.axis
  if M.atHome() or (p.x == 0 and p.z == 0 and (p.y > passInfo.taskYMax or p.y < passInfo.taskYMin)) then -- dock or its shaft
    if fresh and M.atHome() and ctx.passIdx == 1 and ctx.startY == 0 and wide then
      -- Open sky: walk over the first cell and plunge 3x3 right away
      if M.moveToXZ(target.x, target.z) then return M.plunge(target.y, true, passInfo) end
      M.moveToXZ(0, 0)
    end
    local lvl = passInfo.walkY
    if up then
      if ctx.passIdx > 1 then lvl = (passInfo.walkY > 8) and passInfo.yMax or passInfo.walkY - 3 end
    else
      lvl = ctx.baseY or lvl
      if ctx.passIdx > 1 then lvl = math.min(ctx.startY - 1, lvl + 3) end
    end
    local ok, err = M.moveToY(lvl)
    if not ok then return false, err end
  end
  if p.x ~= target.x or p.z ~= target.z then
    local ok, err = M.moveToXZ(target.x, target.z, alongAxis)
    if not ok then
      ok, err = M.moveToXZ(target.x, target.z, crossAxis(plan))
      if not ok then return false, err end
    end
  end
  if fresh then return M.plunge(target.y, wide, passInfo) end
  return M.moveToY(target.y)
end

function M.freeSlots()
  local free = 0
  for slot = 1, invSize do
    if robot.count(slot) == 0 then free = free + 1 end
  end
  return free
end

function M.usedSlots() return invSize - M.freeSlots() end

-- keepSlot = slot that stays on board (filler blocks for bridging)
function M.dumpToChest(keepSlot)
  local side = cfg.chestSide or "back"
  local dropFn = (side == "up" and robot.dropUp) or (side == "down" and robot.dropDown) or robot.drop
  local checkSide = (side == "up" and sides.up) or (side == "down" and sides.down) or sides.front
  if side == "back" then M.face(2)
  elseif side == "left" then M.face(3)
  elseif side == "right" then M.face(1)
  elseif side == "front" then M.face(0) end

  if component.isAvailable("inventory_controller") then
    local ic = component.inventory_controller
    local okInv, sz = pcall(ic.getInventorySize, checkSide)
    if not okInv or not sz or sz <= 0 then
      M.face(0)
      return 0, "no_chest"
    end
  end

  local dumped, prev = 0, robot.select()
  for slot = 1, invSize do
    if slot ~= keepSlot and not (tools and tools.isProtectedSlot(slot)) and robot.count(slot) > 0 then
      robot.select(slot)
      if dropFn() then dumped = dumped + 1 end
    end
  end
  robot.select(prev)
  M.face(0)
  return dumped, "ok"
end

return M
