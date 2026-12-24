-- MAXIM-ELECTRONICS // Geolyzer Look-Ahead Window & Leftover Sniper v4.0
-- One geo.scan costs 1 tick for up to 64 blocks, so a 3x3x7 window (scanned once per 5 steps) tells the
-- robot the centre block, the right tool and every leftover BEFORE it swings. Blocks a swing could not
-- take are remembered exactly (no rescans) and picked up at the end of the layer, cheapest-first.
-- Scan noise is +-0.06 per block of distance: dirt/sand (<= 0.6) and stone (>= 1.5) never mix within 7 blocks.

local robot = require("robot")
local component = require("component")
local sides = require("sides")
local os = require("os")
local tasks = require("tasks")

local M = {}

local DX = { [0] = 1, [1] = 0, [2] = -1, [3] = 0 }
local DZ = { [0] = 0, [1] = 1, [2] = 0, [3] = -1 }
local SOFT_MAX, HARD_MIN, BEDROCK_MAX = 1.05, 12, -0.3

local cfg, tools, nav, geo = nil, nil, nil, nil
local worldYaw = nil
local pass = nil              -- { b = bounds, yMin, yMax } of the current layer
local win = nil               -- rolling window: { dir, x, y, z, v = {} }, slice 0 at (x, z)
local stale = false
local left, leftCount = {}, 0 -- blocks swings could not take: key -> true

M.softKind = "soft" -- what low-hardness blocks really need (dirt = "soft", netherrack = "stone")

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

local function keyOf(x, y, z) return (x + 256) + (z + 256) * 512 + (y + 512) * 262144 end
local function mark(k) if not left[k] and leftCount < 600 then left[k] = true; leftCount = leftCount + 1 end end
local function unmark(k) if left[k] then left[k] = nil; leftCount = leftCount - 1 end end

function M.setPass(bounds, yMin, yMax, keepLeft)
  pass = { b = bounds, yMin = yMin, yMax = yMax }
  win = nil
  if not keepLeft then left, leftCount = {}, 0 end
end
function M.yaw() return worldYaw end
function M.setYaw(yaw) worldYaw = yaw end
function M.leftCount() return leftCount end
function M.invalidate() stale = true end -- odd block: rescan at the next step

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

local function loadWindow(dir)
  local dx, dz = DX[dir], DZ[dir]
  local rx, rz = DX[(dir + 1) % 4], DZ[(dir + 1) % 4]
  local ax, az, bx, bz = -dx - rx, -dz - rz, 5 * dx + rx, 5 * dz + rz
  local w = { dir = dir, x = nav.pos.x - dx, y = nav.pos.y, z = nav.pos.z - dz, v = {} }
  local ok = scanBox(math.min(ax, bx), math.max(ax, bx), -1, 1, math.min(az, bz), math.max(az, bz), function(x, y, z, h)
    local ox, oz = x - w.x, z - w.z
    if not inPass(x, y, z) then h = 0 elseif h == 0 then unmark(keyOf(x, y, z)) end
    w.v[cell(ox * dx + oz * dz, y - w.y, ox * rx + oz * rz)] = h
  end)
  win = ok and w or nil
  return ok
end

local function solid(v) return v ~= nil and v ~= 0 and v > BEDROCK_MAX end
local function matches(v) return tools.breaks(v < SOFT_MAX and M.softKind or "stone") end

-- Swing at the plane spanned by cells idx[1..9] (idx[5] = centre) and update the window like the mod does.
local function hitPlane(side, idx)
  local v = win.v
  local centre = v[idx[5]]
  local r = nav.strike(side, true, centre, true)
  if r == "dug" or r == "air" then
    v[idx[5]] = 0
    -- 3x3 only triggers when the centre suits the tool, and skips neighbours >10x harder than the centre
    if r == "dug" and tools.getCurrentAoe() == 3 and matches(centre) then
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

-- Work at the current cell of a 3-wide lane: open the next slice, then take leftovers with as few extra
-- swings as possible (an up/down/side 3x3 covers three slices, so it waits until the last useful moment).
function M.work(dir, last)
  local i = win and win.dir == dir and win.y == nav.pos.y
    and (nav.pos.x - win.x) * DX[dir] + (nav.pos.z - win.z) * DZ[dir] or -1
  if stale or i < 1 or i > 5 or (nav.pos.x - win.x) * DZ[dir] ~= (nav.pos.z - win.z) * DX[dir] then
    if not loadWindow(dir) then return nil end
    i, stale = 1, false
  end
  local v, ahead = win.v, "clear"
  local fc = v[cell(i + 1, 0, 0)]
  if fc and fc <= BEDROCK_MAX then ahead = "bedrock"
  elseif solid(fc) then
    local n, idx = 0, {}
    for a = -1, 1 do for c = -1, 1 do n = n + 1; idx[n] = cell(i + 1, a, c) end end
    local r = hitPlane(sides.front, idx)
    if r == "bedrock" then ahead = r end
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
  forget(i - 1)
  if last then forget(i); forget(i + 1) end
  return ahead
end

-- Whole-layer look: total blocks + first/last solid step of every lane, so empty lanes and lane ends are skipped.
-- Returns nil when part of the layer is out of scanner range. markAll = remember every solid block as a leftover.
function M.surveyPass(plan, markAll)
  if not geo or not worldYaw then return nil end
  local b, p = pass.b, nav.pos
  local x0, x1, z0, z1 = b.minX - p.x, b.maxX - p.x, b.minZ - p.z, b.maxZ - p.z
  local y0, y1 = pass.yMin - p.y, pass.yMax - p.y
  if math.max(-x0, x1, -z0, z1, -y0, y1) > 32 then return nil end
  local out = { count = 0, first = {}, last = {} }
  local few = math.min(24, math.floor((x1 - x0 + 1) * (z1 - z0 + 1) * (y1 - y0 + 1) / 4)) -- nearly empty layer
  local h = y1 - y0 + 1
  local tw = math.min(8, x1 - x0 + 1)
  local td = math.floor(64 / h / tw)
  for x = x0, x1, tw do
    for z = z0, z1, td do
      local ok = scanBox(x, math.min(x + tw - 1, x1), y0, y1, z, math.min(z + td - 1, z1), function(cx, cy, cz, cv)
        if cv == 0 then return end
        out.count = out.count + 1
        if cv > BEDROCK_MAX and (markAll or out.count <= few) then mark(keyOf(cx, cy, cz)) end
        for i = 1, plan.segCount do
          local sg = plan.segments[i]
          local alongX = sg.dir == 0 or sg.dir == 2
          if math.abs((alongX and cz or cx) - (alongX and sg.z1 or sg.x1)) <= (sg.wide and 1 or 0) then
            local s = ((alongX and cx or cz) - (alongX and sg.x1 or sg.z1)) * (sg.dir < 2 and 1 or -1)
            if not out.first[i] or s < out.first[i] then out.first[i] = s end
            if not out.last[i] or s > out.last[i] then out.last[i] = s end
          end
        end
      end)
      if not ok then return nil end
    end
  end
  out.few = out.count <= few
  if not out.few and not markAll then left, leftCount = {}, 0 end
  return out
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
function M.cleanLeftovers(wideOk, onStatus, checkServiceFn, minHits)
  if leftCount == 0 then return 0, "ok" end
  local start = leftCount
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
          if cost / 9 < best then
            local hits, safe = 0, wideOk
            eachPlane(a, x, y, z, function(cx, cy, cz)
              if left[keyOf(cx, cy, cz)] then hits = hits + 1 end
              if not inPass(cx, cy, cz) then safe = false end
            end)
            if not safe then hits = 1 end
            if hits >= (minHits or 1) and cost / hits < best then best, bs, bk, bx, by, bz, bWide = cost / hits, a, k, x, y, z, safe end
          end
        end
      end
    end
    if not bs then break end -- the rest is buried behind bedrock

    local before = leftCount
    if nav.goTo(bx + bs[1], by + bs[2], bz + bs[3]) then
      if bs[5] then nav.face(bs[5]) end
      local r = nav.strike(bs[4], bWide, nil, true)
      if r == "dug" and bWide and tools.getCurrentAoe() == 3 then
        local x0, x1, y0, y1, z0, z1 = 99, -99, 99, -99, 99, -99
        eachPlane(bs, bx - nav.pos.x, by - nav.pos.y, bz - nav.pos.z, function(x, y, z)
          x0, x1, y0, y1, z0, z1 = math.min(x0, x), math.max(x1, x), math.min(y0, y), math.max(y1, y), math.min(z0, z), math.max(z1, z)
        end)
        scanBox(x0, x1, y0, y1, z0, z1, function(x, y, z, v) if v == 0 then unmark(keyOf(x, y, z)) end end)
        nav.blocksDug = nav.blocksDug + math.max(0, before - leftCount - 1)
      end
    end
    unmark(bk) -- dug, already gone, unbreakable or unreachable: never try the same block twice
    os.sleep(0)
  end
  win = nil
  return start - leftCount, "ok"
end

return M
