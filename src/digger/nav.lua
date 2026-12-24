-- MAXIM-ELECTRONICS // Navigation & Excavation Engine v8.0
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
M.onPose = nil -- function(x, y, z, dir): crash-safe position log

-- OpenComputers moves the robot first and pauses 0.4 s afterwards, so the INTENDED pose is logged before the
-- call and taken back only if the move fails: a power cut in that pause still finds the right position on disk.
local function logPose(x, y, z, dir) if M.onPose then M.onPose(x, y, z, dir) end end
local function posed() logPose(M.pos.x, M.pos.y, M.pos.z, M.dir) end

local cfg, tools, geo, radar = nil, nil, nil, nil
local invSize = 16
local zone = nil      -- where digging is allowed: { b = bounds, yMin, yMax }
local slowSwings = 0  -- >0: last blocks broke suspiciously slowly, analyze before swinging
local blindStep = 0
local mayBridge = false -- filler blocks may only be placed on the way to/from the dock over a deep pit

local function getRadar()
  if not geo then return nil end
  if not radar then
    computer.freeMemory()
    local ok, mod = pcall(require, "radar")
    if ok and mod then
      radar = mod
      radar.init(cfg, tools, M)
    end
  end
  return radar
end

function M.releaseRadar()
  radar = nil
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
function M.calibrateCompassByMove() local r = getRadar(); return r ~= nil and r.calibrateCompassByMove() or false end
function M.surveyPass(plan, markAll) return M.isCompassCalibrated() and radar.surveyPass(plan, markAll) or nil end
function M.leftCount() return radar and radar.leftCount() or 0 end
function M.cleanLeftovers(wideOk, onStatus, checkServiceFn, minHits)
  if not M.isCompassCalibrated() then return 0, "ok" end
  return radar.cleanLeftovers(wideOk, onStatus, checkServiceFn, minHits)
end

-- Dig limits: the rows of the current layer plus everything already passed (never above/below the task).
function M.setPass(plan, passInfo, up, keepLeft)
  zone = { b = plan.bounds, deep = passInfo.deep, yMin = up and passInfo.taskYMin or passInfo.yMin, yMax = up and passInfo.yMax or passInfo.taskYMax }
  blindStep = 0
  if radar then radar.setPass(plan.bounds, passInfo.yMin, passInfo.yMax, keepLeft) end
end

-- Exact worst-case energy needed to safely walk home from current (x, y, z) with buffer
function M.returnEnergyNeeded()
  local dist = math.abs(M.pos.x) + math.abs(M.pos.y) + math.abs(M.pos.z)
  return (dist * 24) + 2500
end

function M.needsLowEnergyReturn()
  local maxE = computer.maxEnergy() or 1
  local curE = computer.energy() or 0
  local pct = (maxE > 0) and ((curE / maxE) * 100) or 100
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
end

function M.getPose() return { x = M.pos.x, y = M.pos.y, z = M.pos.z, dir = M.dir } end
function M.atHome() return M.pos.x == 0 and M.pos.y == 0 and M.pos.z == 0 end

function M.dirName(d)
  d = d or M.dir
  return d == 0 and "+X" or d == 1 and "+Z" or d == 2 and "-X" or "-Z"
end

-- One raw move without digging: sign = 1 forward, -1 back
function M.nudge(sign)
  local x, z = M.pos.x + DX[M.dir] * sign, M.pos.z + DZ[M.dir] * sign
  logPose(x, M.pos.y, z, M.dir)
  local ok = (sign > 0 and robot.forward or robot.back)()
  if ok then M.pos.x, M.pos.z = x, z else posed() end
  return ok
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

-- One swing. wide = full 3x3, otherwise Shift+Dig (sneaky) 1x1. hardness = known centre hardness (skips analyze).
-- exact = the caller counts the 3x3 neighbours itself. Returns "dug" | "air" | "entity" | "bedrock" (unbreakable/protected).
function M.strike(side, wide, hardness, exact)
  local swing = SWING[side]
  local aoe = wide and 3 or 1
  local minDur = cfg.minToolDurability
  if hardness and hardness >= 1.05 and slowSwings == 0 then
    tools.equipKind("stone", minDur, aoe)
  elseif geo then
    local info = M.analyze(side)
    local kind = tools.toolKindForBlock(info)
    if info and not kind then return "air" end
    if kind == "bedrock" then return "bedrock" end
    if info then
      tools.prepareForBlock(info, minDur, aoe)
      if radar and (info.hardness or 9) < 1.05 then radar.softKind = (kind == "soft") and "soft" or "stone" end
    end
    if slowSwings > 0 then slowSwings = slowSwings - 1 end
  end

  local before = (not geo and not tools.isUniversal()) and tools.snapshotCounts() or nil
  for attempt = 1, 2 do
    local sneak = not wide and tools.getCurrentAoe() > 1
    local t0 = computer.uptime()
    local ok, what = swing(nil, sneak)
    if ok then
      if what == "entity" then os.sleep(0.2); return "entity" end
      local dt = computer.uptime() - t0
      M.blocksDug = M.blocksDug + ((wide and not exact and tools.getCurrentAoe() == 3) and 9 or 1)
      if before and dt >= 0.6 then
        tools.adaptFromPickup(before, minDur, aoe) -- slow = wrong tool: look at what was picked up
      elseif geo and dt >= 1.2 and (hardness or 0) < 12 then
        slowSwings = 8
        if radar then radar.invalidate() end
      end
      return "dug"
    end
    if what == "air" then return "air" end
    -- Not breakable with this tool: try the other one once
    if attempt == 2 or not tools.swapAlternate(minDur, aoe) then return "bedrock" end
  end
  return "bedrock"
end

local function canDig(x, y, z)
  if x == 0 and z == 0 and zone and y ~= 0 then return true end -- service shaft under/over the dock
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

-- Dig everything reachable from the current lane cell. Returns "bedrock" when the way ahead is unbreakable.
function M.work(dir, wide, passInfo, last)
  M.face(dir)
  if not wide then return workNarrow(dir, passInfo, last) end
  if M.isCompassCalibrated() then
    local r = radar.work(dir, last)
    if r then return r end
  end
  local pre = geo and radar and not radar.isCalibrated() and radar.geoScan(-1, -1, 0, 3, 3, 1) or nil
  -- No scanner: swing blindly (a swing into air costs 1 tick, same as detect) and sweep up/down every 3rd step
  local r = M.strike(sides.front, true)
  if pre and r == "dug" then radar.calibrateFromFrontDig(pre) end -- the block that vanished shows where front is
  if last or r == "air" or blindStep % 3 == 0 then
    M.strike(sides.up, true)
    M.strike(sides.down, true)
  end
  blindStep = blindStep + 1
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
-- Errors: "bedrock" | "blocked" (not our block) | "hover_limit"
local dense = nil -- side in which we are tunnelling: look (1 tick) before moving (10 ticks when blocked)
local function step(side, wide)
  local dx, dy, dz = 0, 0, 0
  if side == sides.up then dy = 1 elseif side == sides.down then dy = -1 else dx, dz = DX[M.dir], DZ[M.dir] end
  local nx, ny, nz = M.pos.x + dx, M.pos.y + dy, M.pos.z + dz
  local inside = canDig(nx, ny, nz)
  if side ~= sides.front and M.atHome() then dense = side end -- first block under/over the dock
  if inside and dense == side then
    if MOVE[side][2]() then
      if M.strike(side, wide) == "bedrock" then return false, "bedrock" end
    else dense = nil end
  end
  for _ = 1, 24 do
    logPose(nx, ny, nz, M.dir)
    local ok, reason = MOVE[side][1]()
    if ok then
      M.pos.x, M.pos.y, M.pos.z = nx, ny, nz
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
      dense = side
      if M.strike(side, wide) == "bedrock" then return false, "bedrock" end
    else
      local _, what = MOVE[side][2]()
      if what ~= "entity" then return false, "blocked" end
      SWING[side](); os.sleep(0.3)
    end
  end
  return false, "blocked"
end

function M.up() return step(sides.up) end
function M.down() return step(sides.down) end

-- Lane step: the cell ahead was opened by the previous swing, so move first, then open the next slice.
function M.advance(dir, wide, passInfo, last)
  M.face(dir)
  local ok, err = step(sides.front, wide)
  if not ok then return false, err end
  return true, M.work(dir, wide, passInfo, last)
end

function M.moveToY(ty)
  while M.pos.y ~= ty do
    local ok, err = step(M.pos.y < ty and sides.up or sides.down)
    if not ok then return false, err end
  end
  return true
end

-- Straight travel to (tx, tz); firstAxis = "x" | "z". Climbs over bedrock bumps, never tunnels under them.
-- Over a deep cave (flight limit) a quarry robot sinks until it can move again, so check pos.y afterwards.
function M.moveToXZ(tx, tz, firstAxis)
  local function along(axis, target)
    while M.pos[axis] ~= target do
      local up = target > M.pos[axis]
      M.face(axis == "x" and (up and 0 or 2) or (up and 1 or 3))
      local ok, err = step(sides.front)
      if not ok then
        local side = (err == "bedrock" and zone and M.pos.y < zone.yMax and sides.up)
          or (err == "hover_limit" and zone and zone.deep and sides.down)
        if not side or not step(side) then return false, err end
      end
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
  if M.pos.y < y and not M.moveToY(y) then return false end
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
  dense = s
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
local function climb(ty, b)
  for _ = 1, 40 do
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
      if ctx.passIdx > 1 then M.moveToY(math.min(top, M.pos.y + 3)) end -- finished layer above: free way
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

function M.returnHome(plan, ctx)
  mayBridge = ctx.vertical ~= "up"
  local ok = walkHome(plan, ctx)
  for _ = 1, 4 do
    if ok or not leavePocket() then break end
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
    elseif ctx.passIdx > 1 then
      lvl = math.min(ctx.startY - 1, passInfo.walkY + 3)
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

function M.dropJunk()
  if not component.isAvailable("inventory_controller") then return 0 end
  local ic = component.inventory_controller
  local dropped, prev = 0, robot.select()
  for slot = 1, invSize do
    if not (tools and tools.isProtectedSlot(slot)) and robot.count(slot) > 0 then
      local ok, stack = pcall(ic.getStackInInternalSlot, slot)
      if ok and stack and stack.name and cfg.trashItems[stack.name] then
        robot.select(slot)
        if robot.dropDown() then dropped = dropped + 1 end
      end
    end
  end
  robot.select(prev)
  return dropped
end

function M.dumpToChest()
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
    if not (tools and tools.isProtectedSlot(slot)) and robot.count(slot) > 0 then
      robot.select(slot)
      if dropFn() then dumped = dumped + 1 end
    end
  end
  robot.select(prev)
  M.face(0)
  return dumped, "ok"
end

return M
