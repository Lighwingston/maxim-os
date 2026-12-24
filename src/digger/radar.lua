-- MAXIM-ELECTRONICS // Geolyzer Eyes & Leftover Sniper v6.0
-- One geo.scan costs 1 tick for up to 64 blocks. The 3x3x3 cube around the robot is scanned at every step, so
-- whatever a swing did not take (other tool, mod block) is seen, never assumed. The whole layer is scanned again
-- when its lanes are done (12 ticks for 16x16), and what still stands is taken cheapest-first.
-- Scan noise is +-0.06 per block of distance: exact enough next to the robot, only "solid or not" further away.

local robot = require("robot")
local component = require("component")
local sides = require("sides")
local os = require("os")
local tasks = require("tasks")

local M = {}

local DX = { [0] = 1, [1] = 0, [2] = -1, [3] = 0 }
local DZ = { [0] = 0, [1] = 1, [2] = 0, [3] = -1 }
local SOFT_MAX, HARD_MIN, BEDROCK_MAX = 1.05, 12, -0.5

local cfg, tools, nav, geo = nil, nil, nil, nil
local worldYaw = nil
local pass = nil              -- { b = bounds, yMin, yMax } of the current layer
local win = nil               -- 7 slices of 3x3 along the lane: { dir, x, y, z (of slice 0), i (robot's slice), v = {} }
local rock = {}               -- bedrock and other unbreakable cells of this layer: key -> true
local left, leftCount = {}, 0 -- blocks swings could not take: key -> true

-- The scanner sees hardness only. What blocks of a hardness need is known from the ones analyzed before swinging.
local kinds = {} -- { hardness, kind }, newest first
function M.noteKind(h, kind)
  for i = 1, #kinds do
    if kinds[i][1] == h then
      if kinds[i][2] == kind then return end
      table.remove(kinds, i); break
    end
  end
  table.insert(kinds, 1, { h, kind })
  kinds[13] = nil
end
local function kindOf(v)
  local best, bk = 0.17, nil
  for i = 1, #kinds do
    local d = math.abs(kinds[i][1] - v)
    if d < best then best, bk = d, kinds[i][2] end
  end
  return bk or (v < SOFT_MAX and "soft" or "stone")
end

function M.init(config, toolsMod, navMod)
  cfg, tools, nav = config, toolsMod, navMod
  worldYaw, win = nil, nil
  geo = component.isAvailable("geolyzer") and component.geolyzer or nil
end

function M.isCalibrated() return worldYaw ~= nil end

local function localToWorldXZ(lx, lz)
  if worldYaw == 0 then return lx, lz end
  if worldYaw == 1 then return -lz, lx end
  if worldYaw == 2 then return -lx, -lz end
  return lz, -lx
end

local function worldToLocalXZ(wx, wz)
  if worldYaw == 0 then return wx, wz end
  if worldYaw == 1 then return wz, -wx end
  if worldYaw == 2 then return -wx, -wz end
  return -wz, wx
end

function M.geoScan(wx, wz, wy, w, d, h)
  if not geo then return nil end
  local ok, data = pcall(geo.scan, wx, wz, wy, w, d, h, true)
  if not ok or type(data) ~= "table" then return nil end
  for i = 1, #data do if data[i] >= 90 then data[i] = 0 end end -- water/lava are passable
  return data
end

function M.calibrateCompass()
  if not geo then return false end
  if worldYaw ~= nil then return true end
  local data = M.geoScan(-1, -1, 0, 3, 3, 1)
  if not data then return false end
  local wS = { [0] = (data[6] or 0) ~= 0, [1] = (data[8] or 0) ~= 0, [2] = (data[4] or 0) ~= 0, [3] = (data[2] or 0) ~= 0 }
  local lS = {}
  for d = 0, 3 do
    local kind = tools and tools.toolKindForBlock(nav.analyze(nav.relSide(d))) or nil
    lS[d] = (kind ~= nil)
  end
  local matchYaw, count = nil, 0
  for yaw = 0, 3 do
    local ok = true
    for d = 0, 3 do
      if lS[d] ~= wS[(d + yaw) % 4] then ok = false; break end
    end
    if ok then matchYaw = yaw; count = count + 1 end
  end
  if count == 1 then worldYaw = matchYaw; return true end
  return false
end

function M.calibrateCompassByMove()
  if not geo then return false end
  if worldYaw ~= nil then return true end
  if M.calibrateCompass() then return true end

  local startDir = nav.dir
  local pre = M.geoScan(-2, -2, -2, 4, 4, 4)
  if not pre then return false end

  local moved = false
  for attempt = 0, 3 do
    if attempt > 0 then nav.turnRight() end
    if not robot.detect() and nav.nudge(1) then moved = true; break end
  end
  if not moved then nav.face(startDir); return false end

  local post = M.geoScan(-2, -2, -2, 4, 4, 4)
  local moveDir = nav.dir
  if not nav.nudge(-1) then
    nav.turnRight(); nav.turnRight(); nav.nudge(1); nav.turnRight(); nav.turnRight()
  end
  nav.face(startDir)
  if not post then return false end

  local WDX = { [0] = 1, [1] = 0, [2] = -1, [3] = 0 }
  local WDZ = { [0] = 0, [1] = 1, [2] = 0, [3] = -1 }
  local bestW, bestDiffs, count = nil, 0, 0
  for wd = 0, 3 do
    local ok, diffs = true, 0
    for wy = -2, 1 do
      for wz = -2, 1 do
        for wx = -2, 1 do
          local px, pz = wx + WDX[wd], wz + WDZ[wd]
          if px >= -2 and px <= 1 and pz >= -2 and pz <= 1 then
            local a = (post[(wx + 2) + ((wz + 2) + (wy + 2) * 4) * 4 + 1] or 0) ~= 0
            local b = (pre[(px + 2) + ((pz + 2) + (wy + 2) * 4) * 4 + 1] or 0) ~= 0
            if a ~= b then ok = false; break end
            if a then diffs = diffs + 1 end
          end
        end
        if not ok then break end
      end
      if not ok then break end
    end
    if ok and diffs > 0 then bestW = wd; bestDiffs = diffs; count = count + 1 end
  end
  if count == 1 and bestW ~= nil and bestDiffs > 0 then
    worldYaw = (bestW - moveDir) % 4
    return true
  end
  return false
end

function M.calibrateFromFrontDig(preScan)
  if worldYaw ~= nil or not geo or not preScan then return end
  local post = M.geoScan(-1, -1, 0, 3, 3, 1)
  if not post then return end
  local idxs = { [0] = 6, [1] = 8, [2] = 4, [3] = 2 }
  local foundW, count = nil, 0
  for wd = 0, 3 do
    local i = idxs[wd]
    if (preScan[i] or 0) ~= 0 and (post[i] or 0) == 0 then
      foundW = wd; count = count + 1
    end
  end
  if count == 1 then worldYaw = (foundW - nav.dir) % 4 end
end

-- Distance to the first block straight below (1 = right under the robot), or nil when nothing is within 32 blocks
function M.depthBelow()
  local ok, data = pcall(geo.scan, 0, 0, -32, 1, 1, 32)
  if not ok or type(data) ~= "table" then return nil end
  for i = 32, 1, -1 do if (data[i] or 0) ~= 0 then return 33 - i end end
  return 32
end

local function keyOf(x, y, z) return (x + 256) + (z + 256) * 512 + (y + 512) * 262144 end
local function mark(k) if not left[k] and leftCount < 600 then left[k] = true; leftCount = leftCount + 1 end end
local function unmark(k) if left[k] then left[k] = nil; leftCount = leftCount - 1 end end

function M.setPass(bounds, yMin, yMax, keepLeft)
  pass = { b = bounds, yMin = yMin, yMax = yMax }
  win = nil
  if not keepLeft then left, leftCount, rock = {}, 0, {} end
end
function M.yaw() return worldYaw end
function M.setYaw(yaw) worldYaw = yaw end
function M.leftCount() return leftCount end

local function inPass(x, y, z)
  return y >= pass.yMin and y <= pass.yMax and tasks.inBoundsXZ(pass.b, x, z)
end

-- Scan a box given in LOCAL offsets from the robot (max 64 blocks); fn(x, y, z, hardness) in job coordinates.
local function scanBox(x0, x1, y0, y1, z0, z1, fn)
  local wx1, wz1 = localToWorldXZ(x0, z0)
  local wx2, wz2 = localToWorldXZ(x1, z1)
  local mx, mz = math.min(wx1, wx2), math.min(wz1, wz2)
  local w, d, h = math.abs(wx1 - wx2) + 1, math.abs(wz1 - wz2) + 1, y1 - y0 + 1
  local data = M.geoScan(mx, mz, y0, w, d, h)
  if not data then return false end
  local px, py, pz, i = nav.pos.x, nav.pos.y, nav.pos.z, 0
  for iy = 0, h - 1 do
    for iz = 0, d - 1 do
      for ix = 0, w - 1 do
        i = i + 1
        local lx, lz = worldToLocalXZ(mx + ix, mz + iz)
        local self = lx == 0 and lz == 0 and y0 + iy == 0
        fn(px + lx, py + y0 + iy, pz + lz, self and 0 or (data[i] or 0))
      end
    end
  end
  return true
end

-- Window cell index: slice k (0..6 along dir), row a (-1..1), column c (-1..1, right-hand side positive)
local function cell(k, a, c) return k * 9 + (a + 1) * 3 + c + 2 end

-- A scan costs 10 energy whatever its size (a move costs 15), so one scan covers 7 slices: 3 behind the robot, its own
-- and 3 ahead. It lasts for 3 steps, and the next one looks again at everything dug meanwhile. After a swing that did
-- not go as expected (win.sure = false) the very next step scans again.
local SLICES, MID = 7, 3
local function loadWindow(dir, fresh)
  local dx, dz = DX[dir], DZ[dir]
  local walked = 0
  if win and win.dir == dir and win.y == nav.pos.y then
    local i = (nav.pos.x - win.x) * dx + (nav.pos.z - win.z) * dz
    if (nav.pos.x - win.x) * dz == 0 and (nav.pos.z - win.z) * dx == 0 and (i == win.i or i == win.i + 1) then
      walked = win.walked + i - win.i
      if not fresh and win.sure and i < (win.mixed and MID + 1 or SLICES - 1) then
        win.i, win.walked = i, walked
        return true
      end
    end
  end
  local rx, rz = DX[(dir + 1) % 4], DZ[(dir + 1) % 4]
  local back, front = MID, SLICES - 1 - MID
  local ax, az, bx, bz = -back * dx - rx, -back * dz - rz, front * dx + rx, front * dz + rz
  local w = { dir = dir, i = MID, walked = walked, x = nav.pos.x - back * dx, y = nav.pos.y, z = nav.pos.z - back * dz, v = win and win.v or {}, sure = true }
  local v, seen = w.v, nil
  local ok = scanBox(math.min(ax, bx), math.max(ax, bx), -1, 1, math.min(az, bz), math.max(az, bz), function(x, y, z, h)
    local ox, oz = x - w.x, z - w.z
    local k = ox * dx + oz * dz
    if not inPass(x, y, z) then h = 0
    elseif h == 0 then unmark(keyOf(x, y, z))
    elseif h <= BEDROCK_MAX then rock[keyOf(x, y, z)] = true
    elseif k < MID - 1 and k >= MID - walked then mark(keyOf(x, y, z)) end -- still standing behind the robot
    if h > 0 and k >= MID and not w.mixed then -- far away the tool a block needs is only a guess: look more often in mixed ground
      local kind = kindOf(h)
      if seen and kind ~= seen then w.mixed = true end
      seen = kind
    end
    v[cell(k, y - w.y, ox * rx + oz * rz)] = h
  end)
  win = ok and w or nil
  return ok
end

local function solid(v) return v ~= nil and v ~= 0 and v > BEDROCK_MAX end
local function matches(v) return tools.breaks(kindOf(v)) end
local function wideKind(v) -- can one of our tools take blocks like this 3x3?
  local k = kindOf(v)
  return (k == "soft" or k == "stone") and k or nil
end

-- Swing at the plane spanned by cells idx[1..9] (idx[5] = centre) and update the window like the mod does.
local function hitPlane(side, idx)
  local v = win.v
  local centre = v[idx[5]]
  local r, suited = nav.strike(side, true, true, centre)
  if not suited then win.sure = false end
  if r == "dug" or r == "air" then
    v[idx[5]] = 0
    -- 3x3 only triggers when the centre suits the tool, and skips neighbours >10x harder than the centre
    if r == "dug" and suited ~= false and tools.getCurrentAoe() == 3 and (suited or matches(centre)) then
      local n = 0
      for i = 1, 9 do
        local c = v[idx[i]]
        if solid(c) and matches(c) and (c < HARD_MIN or centre >= HARD_MIN) then v[idx[i]] = 0; n = n + 1 end
      end
      nav.blocksDug = nav.blocksDug + n
    end
  end
  return r
end

-- Is there anything to dig in the slice the robot stands in, or in the next one? nil = no scan
function M.anyNear(dir)
  if not loadWindow(dir, true) then return nil end
  for i = win.i * 9 + 1, win.i * 9 + 18 do if solid(win.v[i]) then return true end end
  return false
end

local function anySolid(v, a, b, c) return solid(v[a]) or solid(v[b]) or solid(v[c]) end

local function forget(k) -- slice k is behind us: remember what is still standing there
  local rx, rz = DX[(win.dir + 1) % 4], DZ[(win.dir + 1) % 4]
  for a = -1, 1 do
    for c = -1, 1 do
      if solid(win.v[cell(k, a, c)]) then
        mark(keyOf(win.x + DX[win.dir] * k + rx * c, win.y + a, win.z + DZ[win.dir] * k + rz * c))
      end
    end
  end
end

-- Work at the current cell of a 3-wide lane: look, open the next slice, then take what earlier swings left with
-- as few extra swings as possible (an up/down/side 3x3 covers three slices, so it waits until the last useful moment).
function M.work(dir, last)
  if not loadWindow(dir) then return nil end
  local i = win.i
  local v, ahead = win.v, "clear"
  local fc = v[cell(i + 1, 0, 0)]
  if fc and fc <= BEDROCK_MAX then ahead = "bedrock"
  elseif solid(fc) then
    local n, idx = 0, {}
    for a = -1, 1 do for c = -1, 1 do n = n + 1; idx[n] = cell(i + 1, a, c) end end
    local r = hitPlane(sides.front, idx)
    if r == "bedrock" or r == "hard" then ahead = r end
    if last or r ~= "dug" or not win.sure then -- not a plain full 3x3: look at the result now
      if not loadWindow(dir, true) then return ahead end
      v, i = win.v, win.i
    end
  end
  for a = 1, -1, -2 do
    if solid(v[cell(i, a, 0)]) and (last or not solid(v[cell(i + 1, a, 0)])
      or anySolid(v, cell(i - 1, a, -1), cell(i - 1, a, 0), cell(i - 1, a, 1))) then
      local n, idx = 0, {}
      for k = i - 1, i + 1 do for c = -1, 1 do n = n + 1; idx[n] = cell(k, a, c) end end
      hitPlane(a == 1 and sides.up or sides.down, idx)
    end
  end
  for c = -1, 1, 2 do
    if solid(v[cell(i, 0, c)]) and (last or not solid(v[cell(i + 1, 0, c)])
      or anySolid(v, cell(i - 1, -1, c), cell(i - 1, 0, c), cell(i - 1, 1, c))) then
      local n, idx = 0, {}
      for k = i - 1, i + 1 do for a = -1, 1 do n = n + 1; idx[n] = cell(k, a, c) end end
      nav.face(dir + c)
      hitPlane(sides.front, idx)
    end
  end
  -- What no 3x3 swing here or one step further can take goes now, block by block: nothing is left behind.
  local need, any = {}, false
  for a = -1, 1 do
    for c = -1, 1, 2 do
      local s = v[cell(i, a, c)]
      if solid(s) then
        local k = wideKind(s)
        local up, side = v[cell(i + 1, a, 0)], v[cell(i + 1, 0, c)]
        local later = not last and k and ((a ~= 0 and solid(up) and wideKind(up) == k) or (solid(side) and wideKind(side) == k))
        if not later then need[a * 3 + c] = true; any = true end
      end
    end
  end
  if any then
    nav.sweepRing(dir, function(a, c) return need[a * 3 + c] end, function(a, c, r)
      if r == "dug" or r == "air" then v[cell(i, a, c)] = 0; v[cell(i, a, 0)] = 0 end
    end)
  end
  forget(i - 1)
  if last then forget(i); forget(i + 1) end
  return ahead
end

-------------------------------------------------------------------------------
-- Layer map: which slices of which lane hold blocks. Scanned in pieces of L cells as far as the scanner reaches (32),
-- so the robot flies only to blocks or to places it has not seen yet, never through empty lanes.
-- lanes[i][k] = bits of the cells with blocks, false = not seen yet.
local GAP = 2       -- air cells inside a run that are simply walked through
local LOOK = 100    -- known blocks are dug before unseen places are visited, unless those are this much (ticks) closer
local LANE = 3      -- slight preference for the first lanes, so no single lane is left behind

function M.newMap(plan, yMin, yMax)
  local b, ax = plan.bounds, plan.axis == "x"
  local lo, hi = ax and b.minX or b.minZ, ax and b.maxX or b.maxZ
  local L = math.min(16, math.floor(64 / ((plan.aoe == 3 and 3 or 1) * (yMax - yMin + 1))))
  local map = { ax = ax, lo = lo, hi = hi, L = L, n = math.ceil((hi - lo + 1) / L), yMin = yMin, yMax = yMax, lanes = {}, had = {}, redone = {}, rows = {}, count = 0, seen = 0 }
  for i = 1, plan.segCount do
    local sg = plan.segments[i]
    local ln = { v = ax and sg.z1 or sg.x1, wide = sg.wide }
    for k = 1, map.n do ln[k] = false end
    map.lanes[i] = ln
  end
  map.unseen = map.n * plan.segCount
  return map
end

-- Offsets of piece k of lane ln from the robot: along the lane u0..u1, across v0..v1
local function piece(map, ln, k)
  local pu, pv = map.ax and nav.pos.x or nav.pos.z, map.ax and nav.pos.z or nav.pos.x
  local u0, half = map.lo + (k - 1) * map.L, ln.wide and 1 or 0
  return u0 - pu, math.min(u0 + map.L - 1, map.hi) - pu, ln.v - half - pv, ln.v + half - pv
end
local function farther(a, c) return math.abs(a) > math.abs(c) and a or c end

-- Parts of the world the server has not loaded look like air. Loaded ones always show some ground in a 64 high column,
-- so the far corner of each view quarter is checked once per position; without ground there only 15 blocks are believed.
local view = {}
local function quarter(map, fu, fv)
  if view.x ~= nav.pos.x or view.z ~= nav.pos.z then view = { x = nav.pos.x, z = nav.pos.z } end
  local fx, fz = map.ax and fu or fv, map.ax and fv or fu
  return (fx < 0 and 1 or 2) + (fz < 0 and 0 or 2)
end
local function reach(map, fu, fv)
  if math.max(math.abs(fu), math.abs(fv)) <= 15 then return 32 end
  local q = quarter(map, fu, fv)
  if not view[q] then
    local b = pass.b
    local x = q % 2 == 1 and math.max(-32, b.minX - nav.pos.x) or math.min(32, b.maxX - nav.pos.x)
    local z = q < 3 and math.max(-32, b.minZ - nav.pos.z) or math.min(32, b.maxZ - nav.pos.z)
    local wx, wz = localToWorldXZ(x, z)
    local data = M.geoScan(wx, wz, -32, 1, 1, 64)
    view[q] = 15
    for i = 1, data and #data or 0 do if data[i] ~= 0 then view[q] = 32; break end end
  end
  return view[q]
end

-- fn(cell number 0..L-1, x, y, z, hardness) for every block that still stands in the piece; false = out of reach
local function scanPiece(map, ln, k, fn)
  local u0, u1, v0, v1 = piece(map, ln, k)
  local y0, y1 = map.yMin - nav.pos.y, map.yMax - nav.pos.y
  local far = math.max(-u0, u1, -v0, v1)
  if math.max(far, -y0, y1) > 32 or far > reach(map, farther(u0, u1), farther(v0, v1)) then return false end
  local first = map.lo + (k - 1) * map.L
  local near = far <= 8
  local ax = map.ax
  return scanBox(ax and u0 or v0, ax and u1 or v1, y0, y1, ax and v0 or u0, ax and v1 or u1, function(x, y, z, h)
    if h == 0 then unmark(keyOf(x, y, z)); return end
    if near and h <= BEDROCK_MAX then rock[keyOf(x, y, z)] = true end
    if not rock[keyOf(x, y, z)] then fn((ax and x or z) - first, x, y, z, near) end
  end)
end

local function inBox(box, u, v) return not box or (u >= box.u0 and u <= box.u1 and v >= box.v0 and v <= box.v1) end

local function see(map, i, k)
  local ln, bits, sum = map.lanes[i], {}, 0
  if ln[k] or not scanPiece(map, ln, k, function(c, x, y, z)
    bits[c] = true; map.count = map.count + 1
    local r = map.yMax - y + 1
    map.rows[r] = (map.rows[r] or 0) + 1
    local high = map.high and map.high[r]
    if high and #high < 300 then high[#high + 1] = keyOf(x, y, z) end
  end) then return end
  for c = 0, map.L - 1 do if bits[c] then sum = sum + 2 ^ c end end
  ln[k] = sum
  if sum > 0 then map.had[(i - 1) * map.n + k] = true end
  map.unseen, map.seen = map.unseen - 1, map.seen + math.min(map.L, map.hi - map.lo + 1 - (k - 1) * map.L) * (ln.wide and 3 or 1) * (map.yMax - map.yMin + 1)
end

-- Look at everything in reach that was not seen yet. box = only this part of the layer.
-- map.ahead = maps of the next layers, filled on the same flight.
function M.look(map, box)
  if map.unseen == 0 then return end
  local n = 0
  for i = 1, #map.lanes do
    local ln = map.lanes[i]
    for k = 1, map.n do
      if ln[k] == false and inBox(box, map.lo + (k - 1) * map.L + math.floor(map.L / 2), ln.v) then
        n = n + 1
        if n % 8 == 0 and nav.needsLowEnergyReturn() then return end -- a look around a big area takes thousands: charge first
        see(map, i, k)
        for a = 1, ln[k] and map.ahead and #map.ahead or 0 do see(map.ahead[a], i, k) end
      end
    end
  end
end

-- fn(lane, first cell, last cell) for every run of blocks
local function eachRun(map, box, fn)
  for i = 1, #map.lanes do
    local ln, a, e = map.lanes[i], nil, nil
    for k = 1, map.n do
      local m, u = ln[k] or 0, map.lo + (k - 1) * map.L
      while m > 0 do
        if m % 2 >= 1 and inBox(box, u, ln.v) then
          if a and u - e > GAP + 1 then fn(i, a, e); a = nil end
          a, e = a or u, u
        end
        m, u = math.floor(m / 2), u + 1
      end
    end
    if a then fn(i, a, e) end
  end
end

function M.firstOpen(map) -- the first lane that still holds blocks or was not seen completely
  for i = 1, #map.lanes do
    for k = 1, map.n do if map.lanes[i][k] ~= 0 then return i end end
  end
  return #map.lanes
end

-- The cell under the robot is done: keeps the picture on COMPLEX live while a long run is dug
function M.passed(map, run, u)
  if u < run.a or u > run.e then return end
  local ln, k, bit = map.lanes[run.i], math.floor((u - map.lo) / map.L) + 1, 2 ^ ((u - map.lo) % map.L)
  local m = ln[k] or 0
  if math.floor(m / bit) % 2 == 1 then ln[k] = m - bit end
end

-- What the robot knows about the layer, for the map on COMPLEX: cells of q x q blocks, row by row from (minX, minZ),
-- 0 = not seen, 1 = air or dug, 2 = blocks; three cells per letter ("a" = 0 .. "{" = 26).
function M.picture(map)
  local b = pass.b
  local q = math.ceil(math.max(b.maxX - b.minX + 1, b.maxZ - b.minZ + 1) / 32)
  local nz = math.floor((b.maxZ - b.minZ) / q) + 1
  local n, c = nz * (math.floor((b.maxX - b.minX) / q) + 1), {}
  for i = 1, #map.lanes do
    local ln = map.lanes[i]
    local half = ln.wide and 1 or 0
    for k = 1, map.n do
      local m = ln[k]
      if m then
        for u = map.lo + (k - 1) * map.L, math.min(map.lo + k * map.L - 1, map.hi) do
          local st = m % 2 >= 1 and 2 or 1
          for v = ln.v - half, ln.v + half do
            local x, z = map.ax and u or v, map.ax and v or u
            local p = math.floor((x - b.minX) / q) * nz + math.floor((z - b.minZ) / q) + 1
            if (c[p] or 0) < st then c[p] = st end
          end
          m = math.floor(m / 2)
        end
      end
    end
  end
  local out = {}
  for p = 1, n, 3 do out[#out + 1] = string.char(97 + (c[p] or 0) + (c[p + 1] or 0) * 3 + (c[p + 2] or 0) * 9) end
  return q, table.concat(out)
end

-- Share of the seen slices in the box that hold blocks: 0 = air, 1 = solid ground
function M.fill(map, box)
  local n, all = 0, 0
  for i = 1, #map.lanes do
    local ln = map.lanes[i]
    for k = 1, map.n do
      local m, u = ln[k], map.lo + (k - 1) * map.L
      for c = u, m and math.min(u + map.L - 1, map.hi) or u - 1 do
        if inBox(box, c, ln.v) then all = all + 1; if m % 2 >= 1 then n = n + 1 end end
        m = math.floor(m / 2)
      end
    end
  end
  return all > 0 and n / all or 0
end

-- Cheapest next thing to do from here: a run of blocks { x, z, dir, n (moves), wide, i, a, e, cost } or a place to look
-- from { x, z, look = true, cost }; nil = nothing left in this layer. lookOnly = only places to look from.
function M.nextRun(map, box, lookOnly)
  local ax, best, r = map.ax, math.huge, nil
  local pu, pv = ax and nav.pos.x or nav.pos.z, ax and nav.pos.z or nav.pos.x
  eachRun(map, lookOnly and { u0 = 1, u1 = 0, v0 = 1, v1 = 0 } or box, function(i, a, e)
    local ln = map.lanes[i]
    local lo, hi = map.lo + (ln.wide and 1 or 0), map.hi - (ln.wide and 1 or 0)
    for back = 0, 1 do
      local from, to = back == 0 and a - 1 or e + 1, back == 0 and e or a
      from, to = math.max(lo, math.min(hi, from)), math.max(lo, math.min(hi, to))
      local dir = (ax and 0 or 1) + back * 2
      local t = (dir - nav.dir) % 4
      local cost = (math.abs(from - pu) + math.abs(ln.v - pv) + (t == 3 and 1 or t)) * 10 + i * LANE
      if cost < best then
        best = cost
        r = { x = ax and from or ln.v, z = ax and ln.v or from, dir = dir, n = math.abs(to - from), wide = ln.wide, i = i, a = a, e = e, cost = cost }
      end
    end
  end)
  if map.unseen > 0 then
    for i = 1, #map.lanes do
      local ln = map.lanes[i]
      for k = 1, map.n do
        if ln[k] == false and inBox(box, map.lo + (k - 1) * map.L + math.floor(map.L / 2), ln.v) then
          local u0, u1, v0, v1 = piece(map, ln, k)
          local fu, fv = farther(u0, u1), farther(v0, v1)
          local R = view[quarter(map, fu, fv)] or 32
          local du, dv = math.max(0, math.abs(fu) - R), math.max(0, math.abs(fv) - R)
          local cost = (du + dv) * 10 + LOOK
          if cost < best then
            best = cost
            local tu, tv = pu + (fu < 0 and -du or du), pv + (fv < 0 and -dv or dv)
            r = { x = ax and tu or tv, z = ax and tv or tu, look = true, cost = cost, i = i, k = k }
          end
        end
      end
    end
  end
  return r
end

-- before a run: drop what was dug meanwhile (true = the run changed, choose again)
-- done = true: the run is finished, remember what it could not take
-- clean = true: every slice of it was walked through and looked at on the way, no need to scan it again
-- redo = blocks further than 8 away that still stand stay on the map once (from there bedrock looks like stone)
-- stopAt = the run was interrupted there: the blocks behind that place stay on the map and are dug next
function M.checkRun(map, run, done, clean, stopAt, redo)
  if stopAt then
    local s = run.dir < 2 and 1 or -1
    local a = stopAt + s * 3
    if s > 0 and a <= run.e then run = { i = run.i, a = run.a, e = a - 1 }
    elseif s < 0 and a >= run.a then run = { i = run.i, a = a + 1, e = run.e } end
    if run.a > run.e then return false end
  end
  local ln, changed = map.lanes[run.i], false
  for k = math.floor((run.a - map.lo) / map.L) + 1, math.floor((run.e - map.lo) / map.L) + 1 do
    local bits, first, far = {}, map.lo + (k - 1) * map.L, false
    local id = (run.i - 1) * map.n + k
    local ok = not clean and scanPiece(map, ln, k, function(c, x, y, z, near) -- further away bedrock cannot be told from stone
      bits[c] = true
      far = not near
      if done and near and first + c >= run.a and first + c <= run.e then mark(keyOf(x, y, z)) end
    end)
    local m, sum = ln[k] or 0, 0
    for c = 0, map.L - 1 do
      if m % 2 >= 1 then
        local mine = first + c >= run.a and first + c <= run.e
        local keep = redo and ok and far and bits[c] and not map.redone[id]
        if (done and mine and not keep) or (ok and not bits[c]) then changed = changed or mine else sum = sum + 2 ^ c end
      end
      m = math.floor(m / 2)
    end
    ln[k] = sum
    if done and far then map.redone[id] = true end
  end
  return changed
end

-- A run failed (cave, no way there): forget it for now; again() brings all of them back once, when the rest is done.
function M.fail(map, run)
  if map.retried then return end
  map.failed = map.failed or {}
  map.failed[#map.failed + 1] = run
end
function M.again(map)
  if map.retried or not map.failed then return false end
  map.retried = true
  for _, r in ipairs(map.failed) do
    for u = r.a, r.e do
      local k = math.floor((u - map.lo) / map.L) + 1
      local bit = 2 ^ ((u - map.lo) % map.L)
      local m = map.lanes[r.i][k] or 0
      if math.floor(m / bit) % 2 == 0 then map.lanes[r.i][k] = m + bit end
    end
  end
  map.failed = nil
  return true
end

-- Is there something in the way on the straight line along the robot's own lane to cell u?
function M.laneBlocked(map, u)
  local pu, pv = map.ax and nav.pos.x or nav.pos.z, map.ax and nav.pos.z or nav.pos.x
  if pu <= map.lo or pu >= map.hi then return false end -- a 3x3 swing sideways from here would leave the area
  local a, e, hit = math.min(u, pu), math.max(u, pu), false
  eachRun(map, { u0 = a, u1 = e, v0 = pv - 1, v1 = pv + 1 }, function() hit = true end)
  return hit
end

function M.giveUp(map, run) -- a place that cannot be reached to look from
  map.lanes[run.i][run.k] = 0
  map.unseen = map.unseen - 1
end

function M.isGround(map) return map.count >= map.seen / 9 * 0.5 end -- not just scattered piles
-- How many rows at the top of this layer are (nearly) empty: 0..most. Needs map.high = { {}, {} } before the first look.
function M.emptyRows(map, most)
  local n = 0
  if not M.isGround(map) then return 0 end
  while n < most and map.count > 0 and #map.high[n + 1] < 300 and (map.rows[n + 1] or 0) <= map.seen / 3 * 0.04 do n = n + 1 end
  return n
end
-- Remember the few blocks in the first n rows for the cleanup
function M.markHigh(map, n)
  for r = 1, n do for _, k in ipairs(map.high[r]) do mark(k) end end
  map.high = nil
end

-- Last look at a finished layer: remember every block that still stands within reach. false = blocks out of
-- reach; false, true = stopped because the battery is low: charge and look again.
function M.checkLayer(map)
  local all = true
  for i = 1, #map.lanes do
    if nav.needsLowEnergyReturn() then return false, true end
    for k = 1, map.n do
      local m = map.had[(i - 1) * map.n + k] and map.lanes[i][k] -- pieces that were air from the start stay air
      if m and not scanPiece(map, map.lanes[i], k, function(_, x, y, z) mark(keyOf(x, y, z)) end) and m > 0 then all = false end
    end
  end
  return all
end

local ADJ = {
  { 0, -1, 0, sides.up }, { 0, 1, 0, sides.down },
  { -1, 0, 0, sides.front, 0 }, { 1, 0, 0, sides.front, 2 }, { 0, 0, -1, sides.front, 1 }, { 0, 0, 1, sides.front, 3 },
}

-- Cells of the 3x3 plane around (x, y, z) hit along ADJ entry `a`; fn(x, y, z)
local function eachPlane(a, x, y, z, fn)
  for i = -1, 1 do
    for j = -1, 1 do
      if a[2] ~= 0 then fn(x + i, y, z + j) elseif a[1] ~= 0 then fn(x, y + i, z + j) else fn(x + i, y + j, z) end
    end
  end
end

-- minHits > 1 = only swings that take that many blocks at once (bumpy bedrock floor: single blocks are not worth it).
-- Take every remembered leftover, always choosing the swing with the lowest (travel + turn + swing) ticks per block.
-- SWING_COST is the price of coming back for the rest: it makes the robot walk to the CENTRE of a 3x3 wall instead
-- of taking 2/3 of it from the nearest corner.
local SWING_COST = 40
function M.cleanLeftovers(wideOk, onStatus, checkServiceFn, minHits)
  if leftCount == 0 then return 0, "ok" end
  local start, tries = leftCount, {}
  if onStatus then onStatus("Leftovers: " .. start) end
  while leftCount > 0 do
    local st = checkServiceFn and checkServiceFn() or "ok"
    if st ~= "ok" then return start - leftCount, st end

    local best, bs, bk, bx, by, bz, bWide = math.huge, nil, nil, nil, nil, nil, false
    for k in pairs(left) do
      local x, z = k % 512 - 256, math.floor(k / 512) % 512 - 256
      local y = math.floor(k / 262144) - 512
      for i = 1, 6 do
        local a = ADJ[i]
        local ax, ay, az = x + a[1], y + a[2], z + a[3]
        if inPass(ax, ay, az) and not left[keyOf(ax, ay, az)] then
          local cost = (math.abs(ax - nav.pos.x) + math.abs(ay - nav.pos.y) + math.abs(az - nav.pos.z)) * 10 + 9
          if a[5] then local t = (a[5] - nav.dir) % 4; cost = cost + (t == 3 and 1 or t) * 10 end
          if (cost + SWING_COST) / 9 < best then
            local hits, safe = 0, wideOk
            eachPlane(a, x, y, z, function(cx, cy, cz)
              if left[keyOf(cx, cy, cz)] then hits = hits + 1 end
              if not inPass(cx, cy, cz) then safe = false end
            end)
            if not safe then hits = 1 end
            cost = cost + SWING_COST
            if hits >= (minHits or 1) and cost / hits < best then best, bs, bk, bx, by, bz, bWide = cost / hits, a, k, x, y, z, safe end
          end
        end
      end
    end
    if not bs then break end -- the rest is buried behind bedrock

    local before, done = leftCount, false
    if nav.goTo(bx + bs[1], by + bs[2], bz + bs[3]) then
      if bs[5] then nav.face(bs[5]) end
      local r = nav.strike(bs[4], bWide, true)
      done = r ~= "entity"
      if r == "bedrock" or r == "hard" then rock[bk] = true end -- do not come back for it
      if r == "dug" and bWide and tools.getCurrentAoe() == 3 then
        local x0, x1, y0, y1, z0, z1 = 99, -99, 99, -99, 99, -99
        eachPlane(bs, bx - nav.pos.x, by - nav.pos.y, bz - nav.pos.z, function(x, y, z)
          x0, x1, y0, y1, z0, z1 = math.min(x0, x), math.max(x1, x), math.min(y0, y), math.max(y1, y), math.min(z0, z), math.max(z1, z)
        end)
        scanBox(x0, x1, y0, y1, z0, z1, function(x, y, z, v) if v == 0 then unmark(keyOf(x, y, z)) end end)
        nav.blocksDug = nav.blocksDug + math.max(0, before - leftCount - 1)
      end
    end
    tries[bk] = (tries[bk] or 0) + 1
    if done or tries[bk] >= 2 then unmark(bk) end -- dug, unbreakable, or not reachable twice in a row
    os.sleep(0)
  end
  win = nil
  return start - leftCount, "ok"
end

return M
