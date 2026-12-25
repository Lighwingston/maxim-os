-- MAXIM-ELECTRONICS // Navigation v10.0: position, moves, the way home and back
-- What to dig is decided in miner.lua; here blocks are only broken when they stand in the way.
-- Facts (OpenComputers 1.8.10 + server settings): a move costs 15 energy and 0.4 s, a turn 2.5 and 0.4 s, looking with
-- detect() nothing and 1 tick. A move into a block takes 0.4 s too, so never bump. Without a Hover Upgrade a robot
-- cannot go up or sideways more than 8 blocks above ground unless it touches a block.

local robot = require("robot")
local computer = require("computer")
local component = require("component")
local sides = require("sides")
local os = require("os")
local tasks = require("tasks")

local M = {}

local DX = { [0] = 1, [1] = 0, [2] = -1, [3] = 0 }
local DZ = { [0] = 0, [1] = 1, [2] = 0, [3] = -1 }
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
local zone = nil      -- where digging is allowed: { b = bounds, yMin, yMax, up }
M.onDig = nil         -- function(x, y, z): a block in the way was broken
M.onPlace = nil         -- function(slot, ok): a filler block from this slot was used
local rock = {}         -- unbreakable blocks met in this layer: never hit them twice
M.strict = false        -- true: rather no way through than a 3x3 swing that reaches out of the task
local mayBridge = false -- filler blocks may only be placed on the way to/from the dock over a deep pit

local function getRadar()
  if not geo then return nil end
  if not radar then
    computer.freeMemory()
    local ok, mod = pcall(require, "radar")
    if not ok then M.radarError = tostring(mod); geo = nil; return nil end -- not enough memory: dig without eyes
    if mod then
      radar = mod
      radar.init(tools, M)
    end
  end
  return radar
end

M.map = nil -- the layer map the miner works with right now (shown on COMPLEX)

function M.releaseRadar()
  radar, M.map = nil, nil
  package.loaded["radar"] = nil
  computer.freeMemory()
end

function M.init(config, toolsMod)
  cfg, tools = config, toolsMod
  tools.heading = function() return M.dir end
  invSize = robot.inventorySize() or 16
  geo = component.isAvailable("geolyzer") and component.geolyzer or nil
  radar = nil
end

function M.hasGeolyzer() return geo ~= nil end
function M.isCompassCalibrated() return radar ~= nil and radar.isCalibrated() end
function M.compassYaw() return radar and radar.yaw() or nil end
-- The compass also tells the tools where east and west are: they must never swing there without Shift (tools.strike)
local function found(ok)
  local yaw = M.compassYaw()
  if yaw then tools.eastWest = yaw % 2 end
  return ok
end
function M.setCompassYaw(yaw) local r = yaw and getRadar(); if r then r.setYaw(yaw); found() end end
function M.calibrateCompassByMove()
  local r = getRadar()
  if not (r and r.isCalibrated()) and component.isAvailable("navigation") then -- a Navigation Upgrade knows it without a test move
    local ok, f = pcall(component.navigation.getFacing)
    local d = ok and ({ [5] = 0, [3] = 1, [4] = 2, [2] = 3 })[f]
    if d then
      tools.eastWest = (d - M.dir) % 2
      if r then r.setYaw((d - M.dir) % 4) end
    end
  end
  return r ~= nil and found(r.calibrateCompassByMove())
end
function M.calibrateCompass() local r = getRadar(); return r and found(r.calibrateCompass()) end -- (from the walls around)
function M.eyes() return M.isCompassCalibrated() and radar or nil end -- scanner module, once it knows its direction

-- Digging is allowed inside the task, down to the lowest row of the current layer (a quarry may go deeper on its way)
function M.setZone(bounds, layer, quarry, up)
  rock = {}
  zone = { b = bounds, up = up, yMin = (up or not quarry) and layer.taskYMin or -9999, yMax = up and layer.yMax or layer.taskYMax, lo = layer.yMin, low = layer.taskYMin }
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

-- "Here" becomes 0,0,0 looking to +X; the compass is turned along
function M.startHere()
  local yaw, d = M.compassYaw(), M.dir
  M.setPose(0, 0, 0, 0)
  if tools.eastWest then tools.eastWest = (tools.eastWest + d) % 2 end
  if yaw then M.setCompassYaw((yaw + d) % 4) end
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

local function canDig(x, y, z)
  if not zone then return false end
  if zone.up then return y >= zone.yMin and y <= zone.yMax and (tasks.inBoundsXZ(zone.b, x, z) or x == 0 and z == 0) end
  if y > zone.yMax then return y < 0 and math.abs(x) <= 1 and math.abs(z) <= 1 end -- the shaft from the dock down to the task
  return y >= zone.yMin and (tasks.inBoundsXZ(zone.b, x, z) or x == 0 and z == 0)
end

-- Break what is in the way. Returns "bedrock" | "hard" when that is not possible.
local function dig(side, x, y, z)
  local k = (x + 512) + (y + 512) * 1024 + (z + 512) * 1048576
  if rock[k] then return rock[k] end
  local b, h, r, got = zone.b, geo and 1 or nil, nil, nil -- (h = have it identified: the right tool from the first swing on)
  local alongX = side == sides.front and M.dir % 2 == 0
  local alongZ = side == sides.front and not alongX
  local rimX, rimZ = x <= b.minX or x >= b.maxX, z <= b.minZ or z >= b.maxZ
  local out = not alongX and rimX or not alongZ and rimZ or side == sides.front and (y <= zone.low or y >= zone.yMax)
  local long = not tools.eastWest and (alongX and rimX or alongZ and rimZ) and tools.thin(M.dir, nil, nil, true) ~= false -- (it might cut lengthwise)
  if out or long then
    r, got = tools.strike(side, h, false, true) -- at the rim of the task a 3x3 swing would reach out of it: just this block
    if r == "edge" and M.strict and (out or tools.thin(M.dir, got) ~= false) then return r end
  end
  if not r or r == "edge" then r, got = tools.strike(side, h, false) end -- (no tool for that: getting through comes first)
  if r == "dug" then
    M.blocksDug = M.blocksDug + math.max(1, got)
    if M.onDig then M.onDig(x, y, z) end
  end
  if r == "bedrock" or r == "hard" then rock[k] = r end
  return rock[k]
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
          if M.onPlace then M.onPlace(slot, placed) end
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

-- One move. Digs what is in the way where digging is allowed.
-- Errors: "bedrock" | "hard" (unbreakable for us) | "blocked" (not our block) | "hover_limit" | "energy"
-- open = this cell is known to be free. Otherwise look first (1 tick): bumping costs 10 ticks, and a power cut during a
-- bump leaves the saved position one block off.
function M.step(side, open)
  local dx, dy, dz = 0, 0, 0
  if side == sides.up then dy = 1 elseif side == sides.down then dy = -1 else dx, dz = DX[M.dir], DZ[M.dir] end
  local nx, ny, nz = M.pos.x + dx, M.pos.y + dy, M.pos.z + dz
  local inside = canDig(nx, ny, nz)
  if not open then
    local solid, what = MOVE[side][2]()
    if solid and what ~= "entity" then
      if not inside then return false, "blocked" end
      local err = dig(side, nx, ny, nz)
      if err then return false, err end
    end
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
    else
      local _, what = MOVE[side][2]()
      if reason == "entity" or what == "entity" then tools.strike(side); os.sleep(0.3) -- an animal: push it away
      elseif not inside then return false, "blocked"
      else
        local err = dig(side, nx, ny, nz)
        if err then return false, err end
      end
    end
  end
  return false, "blocked"
end
local step = M.step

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

-- Over a cave in direction dir, at most n cells: stops at the wall on the other side, back at height y
function M.cross(dir, y, n)
  M.face(dir)
  local cells = 0
  for _ = 1, 600 do
    if M.pos.y == y and (cells >= n or cells > 0 and MOVE[sides.front][2]()) then return true end
    if cells >= n then return (M.moveToY(y)) end
    local r = crossStep(y)
    if not r then return false end
    if r == true then cells = cells + 1 end
  end
  return false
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

-- Column used to climb in and out: the dock column if it runs along a wall, else the nearest wall.
local function shaftXZ(b)
  if cfg.hasHoverUpgrade or not b then return 0, 0 end
  return tasks.wallShaftXZ(b, 0, 0) -- fixed column, so a bridge to a centre dock is built only once
end

-- Middle of the shaft from the dock down to a task that starts lower: 3x3 blocks inside the area, next to the dock
function M.shaftMid(b)
  local function mid(lo, hi) return hi - lo < 2 and 0 or math.max(lo + 1, math.min(hi - 1, 0)) end
  return mid(b.minX, b.maxX), mid(b.minZ, b.maxZ)
end

local function crossAxis(plan) return (plan and plan.axis == "x") and "z" or "x" end

-- To (x, z), one axis after the other, then the other way round. Breaks something outside the task only if there is no other way.
-- sky = the robot is right below the height of the dock: it may also fly over what is in the way
local function reach(x, z, first, sky)
  local err, err2, ok = nil, nil, nil
  for try = 1, 2 do
    M.strict = try == 1
    ok, err = M.moveToXZ(x, z, first)
    if not ok then ok, err2 = M.moveToXZ(x, z, first == "x" and "z" or "x") end
    local y = M.pos.y
    if not ok and sky and try == 1 and M.moveToY(0) then
      ok = M.moveToXZ(x, z, first) or M.moveToXZ(x, z, first == "x" and "z" or "x")
      if not ok then M.moveToY(y) end
    end
    M.strict = false
    if ok or err ~= "edge" and err2 ~= "edge" then break end
  end
  return ok, err
end

-- Climb to height ty along the pit wall. Where a cave opened the wall there is nothing to hold on to:
-- drop back to the last grip, walk along the edge and try the next column.
-- Every try costs energy: stop looking while there is still enough for the safe way (dock column, pillar of filler).
local function climb(ty, b)
  local tried = nil
  for _ = 1, 40 do
    local need, slack = M.returnEnergyNeeded()
    if (computer.energy() or 0) < need - M.reserve - slack * 0.6 then return false end
    M.strict = true
    local ok, err = M.moveToY(ty)
    M.strict = false
    if ok then return true end
    if err == "edge" and tried ~= M.pos.y and b.maxX - b.minX > 1 and b.maxZ - b.minZ > 1 then -- something is left up there: a 3x3 swing from one block further in takes it
      local x, z = M.pos.x, M.pos.z
      tried = M.pos.y
      if M.moveToXZ(math.max(b.minX + 1, math.min(b.maxX - 1, x)), math.max(b.minZ + 1, math.min(b.maxZ - 1, z))) then tools.strike(sides.up, geo and 1 or nil) end
      if not M.moveToXZ(x, z) then return false end
      goto again
    end
    if err ~= "hover_limit" and err ~= "edge" or not step(sides.down) then return false end
    local x, z = M.pos.x, M.pos.z
    M.face(z == b.minZ and x < b.maxX and 0 or x == b.maxX and z < b.maxZ and 1 or z == b.maxZ and x > b.minX and 2 or 3)
    if not step(sides.front) then return false end
    ::again::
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
      reach(0, 0, first)
    else
      local top = math.min(-1, ctx.startY - 1)
      local y = ctx.passIdx > 1 and math.min(top, M.pos.y + 3) or M.pos.y -- finished layer above: free way
      for i = 1, 4 do -- (under a bump of bedrock: back to where it can rise)
        local ok, err = M.moveToY(y)
        if ok or err ~= "bedrock" and err ~= "hard" or not backtrack(i * i - i) then break end
      end
      local sx, sz = shaftXZ(b)
      reach(sx, sz, first)
      if not climb(top, b) then pillar(top) end -- then along the wall / under the ceiling to the dock column
      local mx, mz = M.shaftMid(b)
      if ctx.startY < 0 and mx == 0 and mz == 0 and not cfg.hasHoverUpgrade and M.moveToXZ(1, 0, first) then M.moveToY(0) end -- up at the shaft's wall
    end
  end
  if M.pos.x ~= 0 or M.pos.z ~= 0 then reach(0, 0, first, b and ctx.vertical ~= "up" and ctx.startY == 0 and M.pos.y == -1) end
  if M.pos.x == 0 and M.pos.z == 0 then
    if mayBridge then pillar(0) else M.moveToY(0) end
  end
  if not M.atHome() then return false end
  M.face(0)
  return true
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

-- From anywhere to the free level right above the current layer (or into it, if the robot is there already), over the
-- cell (x, z). The way down into the layer is dug by the miner.
function M.goToWork(x, z, plan, layer, ctx)
  local p, up = M.pos, ctx.vertical == "up"
  if M.atHome() and ctx.passIdx == 1 and not up then
    if ctx.startY < 0 then x, z = M.shaftMid(plan.bounds) end
    if M.moveToXZ(x, z) or M.moveToXZ(x, z, "z") then return true end -- open sky: walk over the first cell and dig down there
    M.moveToXZ(0, 0)
  end
  if M.atHome() or (p.x == 0 and p.z == 0 and (p.y > layer.taskYMax or p.y < layer.taskYMin)) then -- dock or its shaft
    local lvl = layer.walkY
    if up then
      if ctx.passIdx > 1 then lvl = (layer.walkY > 8) and layer.yMax or layer.walkY - 3 end
    elseif ctx.passIdx > 1 then lvl = math.min(ctx.startY - 1, lvl + 3) end
    M.strict = ctx.startY == 0 and not up
    local ok, err = M.moveToY(lvl)
    M.strict = false
    if err == "edge" then -- a block in the corner under the dock that only a 3x3 swing out of the task could take: fly over it
      if M.moveToY(0) and (M.moveToXZ(x, z) or M.moveToXZ(x, z, "z")) then return true end
      M.moveToXZ(0, 0)
      ok, err = M.moveToY(lvl)
    end
    if not ok then return false, err end
  end
  if p.x == x and p.z == z then return true end
  return reach(x, z, plan.axis)
end

function M.freeSlots()
  local free = 0
  for slot = 1, invSize do
    if robot.count(slot) == 0 then free = free + 1 end
  end
  return free
end

function M.usedSlots() return invSize - M.freeSlots() end

-- keep = { [slot] = true }: these stay on board (filler blocks)
function M.dumpToChest(keep)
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
    if not (keep and keep[slot]) and not (tools and tools.isProtectedSlot(slot)) and robot.count(slot) > 0 then
      robot.select(slot)
      if dropFn() then dumped = dumped + 1 end
    end
  end
  robot.select(prev)
  M.face(0)
  return dumped, "ok"
end

return M
