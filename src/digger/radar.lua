-- MAXIM-ELECTRONICS // Eyes v7.0: Geolyzer, compass and the map of a layer
-- One geo.scan covers up to 64 blocks and costs 10 energy, two thirds of a move. So the robot looks only at what it does
-- not know, and never twice at the same thing: what a swing took is known from the items that came in (miner.lua).
-- Scan noise is +-0.06 per block of distance: solid or air is exact everywhere, the kind of block only nearby.

local robot = require("robot")
local component = require("component")

local M = {}

local BEDROCK_MAX = -0.5
local floor, abs, min, max = math.floor, math.abs, math.min, math.max

local tools, nav, geo = nil, nil, nil
local worldYaw = nil

function M.init(toolsMod, navMod)
  tools, nav, worldYaw = toolsMod, navMod, nil
  geo = component.isAvailable("geolyzer") and component.geolyzer or nil
end

-------------------------------------------------------------------------------
-- Compass: a geolyzer scans in world directions, the robot thinks in its own ones

function M.isCalibrated() return worldYaw ~= nil end
function M.yaw() return worldYaw end
function M.setYaw(yaw) worldYaw = yaw end

local function toWorld(lx, lz)
  if worldYaw == 0 then return lx, lz elseif worldYaw == 1 then return -lz, lx elseif worldYaw == 2 then return -lx, -lz end
  return lz, -lx
end
local function toLocal(wx, wz)
  if worldYaw == 0 then return wx, wz elseif worldYaw == 1 then return wz, -wx elseif worldYaw == 2 then return -wx, -wz end
  return -wz, wx
end

function M.geoScan(wx, wz, wy, w, d, h)
  if not geo then return nil end
  local ok, data = pcall(geo.scan, wx, wz, wy, w, d, h, true)
  if not ok or type(data) ~= "table" then return nil end
  local wet = nil
  for i = 1, #data do if data[i] >= 90 then data[i] = 0; wet = wet or {}; wet[i] = true end end -- water/lava are passable
  if wx <= 0 and wx + w > 0 and wz <= 0 and wz + d > 0 and wy <= 0 and wy + h > 0 then data[1 - wx + (-wz - wy * d) * w] = 0 end -- the robot itself
  return data, wet
end

function M.calibrateCompass()
  if not geo then return false end
  if worldYaw ~= nil then return true end
  local data = M.geoScan(-1, -1, 0, 3, 3, 1)
  if not data then return false end
  local wS = { [0] = (data[6] or 0) ~= 0, [1] = (data[8] or 0) ~= 0, [2] = (data[4] or 0) ~= 0, [3] = (data[2] or 0) ~= 0 }
  local lS = {}
  for d = 0, 3 do
    local kind = tools.toolKindForBlock(tools.analyze(nav.relSide(d)))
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

-- Distance to the first block straight below (1 = right under the robot), or 32 when nothing is that near
function M.depthBelow()
  local data = M.geoScan(0, 0, -32, 1, 1, 32)
  for i = 32, 1, -1 do if data and data[i] ~= 0 then return 33 - i end end
  return data and 32 or nil
end

-- Scan a box given in LOCAL offsets from the robot (max 64 blocks); fn(x, y, z, hardness, water or lava?) in job coordinates
local function scanBox(x0, x1, y0, y1, z0, z1, fn)
  local ax, az = toWorld(x0, z0)
  local bx, bz = toWorld(x1, z1)
  local mx, mz = min(ax, bx), min(az, bz)
  local w, d, h = abs(ax - bx) + 1, abs(az - bz) + 1, y1 - y0 + 1
  local data, wet = M.geoScan(mx, mz, y0, w, d, h)
  if not data then return false end
  local px, py, pz, i = nav.pos.x, nav.pos.y, nav.pos.z, 0
  for iy = 0, h - 1 do
    for iz = 0, d - 1 do
      for ix = 0, w - 1 do
        i = i + 1
        local lx, lz = toLocal(mx + ix, mz + iz)
        fn(px + lx, py + y0 + iy, pz + lz, data[i] or 0, wet and wet[i])
      end
    end
  end
  return true
end

-- 64 blocks in a row through the robot along x or z, `up` rows higher and `side` to the side: fn(x, z, solid) in job coordinates
function M.row(alongX, up, side, fn)
  local a, b = -31, 31
  return scanBox(alongX and a or side, alongX and b or side, up, up, alongX and side or a, alongX and side or b, function(x, _, z, h) fn(x, z, h ~= 0) end)
end

-- Is there a block dx, dy, dz away from the robot? (false = none, or too far away)
function M.solid(dx, dy, dz)
  local found = false
  if max(abs(dx), abs(dy), abs(dz)) <= 31 then scanBox(dx, dx, dy, dy, dz, dz, function(_, _, _, h) found = h ~= 0 end) end
  return found
end

-- Is there something beside the place dx, dy, dz away from the robot, or up to `deep` blocks below it?
function M.hold(dx, dy, dz, deep)
  local found = false
  local px, py, pz = nav.pos.x + dx, nav.pos.y + dy, nav.pos.z + dz
  scanBox(dx - 1, dx + 1, dy - 1, dy + 1, dz - 1, dz + 1, function(x, y, z, h)
    if h ~= 0 and abs(x - px) + abs(y - py) + abs(z - pz) == 1 then found = true end
  end)
  if not found and deep > 0 then scanBox(dx, dx, dy - deep, dy - 1, dz, dz, function(_, _, _, h) if h ~= 0 then found = true end end) end
  return found
end

-- The column (x, z) from row y down: { true = block, ... } for n rows, or nil when it is out of reach or not loaded by
-- the server (such places look like air; loaded ones always show some ground within 32 blocks)
function M.column(x, z, y, n)
  local wx, wz = toWorld(x - nav.pos.x, z - nav.pos.z)
  if max(abs(wx), abs(wz)) > 32 then return nil end
  local out, any, data, wet = {}, false, M.geoScan(wx, wz, -32, 1, 1, 64)
  for i = 1, data and 64 or 0 do if data[i] ~= 0 then any = true end end
  if not any then return nil end
  for i = 1, n do
    local k = y - i + 1 - nav.pos.y + 33
    out[i], out.wet = (data[k] or 0) ~= 0, out.wet or i < 4 and wet and wet[k] -- (wet = at the surface)
  end
  return out
end

-------------------------------------------------------------------------------
-- Map of one layer. Every column (x, z) holds 3 bits, one per row (1 = lowest): is there still a block? Unknown columns
-- are not stored. 16 columns share two numbers, so even 128x128 fits into a small robot.
local P2, P8 = {}, {}
for i = 0, 16 do P2[i], P8[i] = 2 ^ i, 8 ^ i end
local FULL = 7

-- need = rows (bits) that belong to this layer; dug = rows that are surely free already
function M.newMap(b, layer)
  local rows = layer.yMax - layer.yMin + 1
  local need, dug = 0, 0
  for r = 0, rows - 1 do
    local y = layer.yMin + r
    if y >= layer.workMin and y <= layer.workMax then need = need + P2[r] elseif y >= (layer.freeMin or 1e9) or y <= (layer.freeMax or -1e9) then dug = dug + P2[r] end
  end
  return { b = b, y0 = layer.yMin, rows = rows, need = need, dug = dug, z = {}, x0 = b.minX, near = {}, kind = {}, sure = {}, skip = {}, part = {}, fixed = {} }
end

function M.get(m, x, z)
  local row = m.z[z]
  if not row then return nil end
  local i = x - m.x0
  local c = floor(i / 16) * 2
  local known = row[c + 1]
  i = i % 16
  if not known or floor(known / P2[i]) % 2 == 0 then return nil end
  return floor(row[c + 2] / P8[i]) % 8
end

function M.set(m, x, z, v)
  local row = m.z[z]
  if not row then row = {}; m.z[z] = row end
  local i = x - m.x0
  local c = floor(i / 16) * 2
  i = i % 16
  local known, bits = row[c + 1] or 0, row[c + 2] or 0
  if floor(known / P2[i]) % 2 == 0 then known = known + P2[i] else bits = bits - floor(bits / P8[i]) % 8 * P8[i] end
  row[c + 1], row[c + 2] = known, bits + v * P8[i]
end

local function keyOf(x, y, z) return (x + 256) + (z + 256) * 512 + (y + 512) * 262144 end
M.keyOf = keyOf

-- Which blocks a view shows. Far away only solid or air counts; nearby (8 blocks) also what kind of block it is.
local function note(m, x, y, z, h, near)
  if h == 0 then return 0 end
  local k = keyOf(x, y, z)
  if m.skip[k] then return 0 end
  if near then
    if h <= BEDROCK_MAX then m.skip[k] = "rock"; return 0 end
    local d = math.sqrt((x - nav.pos.x) ^ 2 + (y - nav.pos.y) ^ 2 + (z - nav.pos.z) ^ 2)
    m.kind[k], m.near[k], m.sure[k] = tools.kindOf(h, d * 0.0607 + 0.01)
    if m.fixed[k] then m.kind[k] = m.fixed[k] elseif h > 10 then m.kind[k] = "tough" end -- (tough = never breaks as a neighbour)
  end
  return P2[y - m.y0]
end

-- Parts of the world the server has not loaded look like air. Loaded ones always show some ground in a 64 high column,
-- so the far corner of each view quarter is checked once per position; without ground there only 15 blocks are believed.
local view = {}
function M.reach(m, dx, dz)
  if max(abs(dx), abs(dz)) <= 15 then return 32 end
  if view.x ~= nav.pos.x or view.z ~= nav.pos.z then view = { x = nav.pos.x, z = nav.pos.z } end
  local q = (dx < 0 and 1 or 2) + (dz < 0 and 0 or 2)
  if not view[q] then
    local b = m.b
    view[q] = M.column(nav.pos.x + (dx < 0 and max(-32, b.minX - nav.pos.x) or min(32, b.maxX - nav.pos.x)),
      nav.pos.z + (dz < 0 and max(-32, b.minZ - nav.pos.z) or min(32, b.maxZ - nav.pos.z)), 0, 0) and 32 or 15
  end
  return view[q]
end

-- Any box (at most 64 blocks) in job coordinates: fn(x, y, z, hardness, wet). false = out of reach
function M.box(m, x0, x1, y0, y1, z0, z1, fn)
  local px, py, pz = nav.pos.x, nav.pos.y, nav.pos.z
  local fx = abs(x0 - px) > abs(x1 - px) and x0 - px or x1 - px
  local fz = abs(z0 - pz) > abs(z1 - pz) and z0 - pz or z1 - pz
  local far = max(abs(fx), abs(fz))
  if max(far, abs(y0 - py), abs(y1 - py)) > 32 or far > M.reach(m, fx, fz) then return false end
  return scanBox(x0 - px, x1 - px, y0 - py, y1 - py, z0 - pz, z1 - pz, fn)
end

-- Look at the columns x0..x1, z0..z1 (at most 64 blocks). Returns blocks seen, or nil = out of reach.
function M.look(m, x0, x1, z0, z1)
  local px, py, pz = nav.pos.x, nav.pos.y, nav.pos.z
  local fx = abs(x0 - px) > abs(x1 - px) and x0 - px or x1 - px
  local fz = abs(z0 - pz) > abs(z1 - pz) and z0 - pz or z1 - pz
  local y0, y1 = m.y0 - py, m.y0 + m.rows - 1 - py
  local far = max(abs(fx), abs(fz))
  if max(far, abs(y0), abs(y1)) > 32 or far > M.reach(m, fx, fz) then return nil end
  local near = far <= 9 and max(abs(y0), abs(y1)) <= 5
  if near then -- forget details of places left behind
    for k in pairs(m.near) do
      if abs(k % 512 - 256 - px) > 9 or abs(floor(k / 512) % 512 - 256 - pz) > 9 then m.near[k], m.kind[k], m.sure[k] = nil, nil, nil end
    end
  end
  local n, col = 0, {}
  if not scanBox(x0 - px, x1 - px, y0, y1, z0 - pz, z1 - pz, function(x, y, z, h, wet)
    local c = (x - x0) * 64 + z - z0
    if wet then -- water or lava: what is wet at the first look has always been there, the rest has only flowed in (fluid.lua)
      local r = P2[y - m.y0]
      m.damp = true
      if m.now then M.set(m.now, x, z, (M.get(m.now, x, z) or 0) + r) end
      if not m.known and M.get(m, x, z) == nil and floor(m.need / r) % 2 == 1 and not m.part[keyOf(x, y, z)] then
        m.wet, m.fresh = m.wet or { z = {}, x0 = m.x0 }, m.fresh or { z = {}, x0 = m.x0 } -- (fresh = not drained yet)
        M.set(m.wet, x, z, (M.get(m.wet, x, z) or 0) + r)
        M.set(m.fresh, x, z, (M.get(m.fresh, x, z) or 0) + r)
      end
    end
    local bit = note(m, x, y, z, h, near)
    if bit > 0 then n = n + 1 else local k = keyOf(x, y, z); m.near[k], m.kind[k] = nil, nil end
    col[c] = (col[c] or 0) + bit
  end) then return nil end
  for x = x0, x1 do for z = z0, z1 do
    local v, old = col[(x - x0) * 64 + z - z0], M.get(m, x, z)
    if old and m.damp and v > old then m.grown = true end -- water and lava have met: that makes stone
    M.set(m, x, z, v)
  end end
  return n
end

-- Water or lava right outside the border of this layer, and over the ceiling of a room, next to a place that is free:
-- { x, y, z, the robot's x, y, z, direction or "up" }, for fluid.lua. free(x, y, z) = is this cell free? (One scan per side)
function M.leaks(m, top, free)
  local out, b, y0, y1 = {}, m.b, m.y0, m.y0 + m.rows - 1
  local n = floor(64 / m.rows)
  for d = 0, 3 do
    local dx, dz = d == 0 and 1 or d == 2 and -1 or 0, d == 1 and 1 or d == 3 and -1 or 0
    local line = d == 0 and b.maxX + 1 or d == 2 and b.minX - 1 or d == 1 and b.maxZ + 1 or b.minZ - 1
    local lo, hi = dx ~= 0 and b.minZ or b.minX, dx ~= 0 and b.maxZ or b.maxX
    for a = lo, hi, n do
      local e = min(hi, a + n - 1)
      M.box(m, dx ~= 0 and line or a, dx ~= 0 and line or e, y0, y1, dz ~= 0 and line or a, dz ~= 0 and line or e, function(x, y, z, _, wet)
        if wet and free(x - dx, y, z - dz) then out[#out + 1] = { x, y, z, x - dx, y, z - dz, d } end
      end)
    end
  end
  if top == y1 + 1 then
    for x = b.minX, b.maxX, 8 do for z = b.minZ, b.maxZ, 8 do
      M.box(m, x, min(b.maxX, x + 7), top, top, z, min(b.maxZ, z + 7), function(cx, y, cz, _, wet)
        if wet and free(cx, y - 1, cz) and not (cx == 0 and cz == 0 and y <= 0) then out[#out + 1] = { cx, y, cz, cx, y - 1, cz, "up" } end -- (0, 0: the way home)
      end)
    end end
  end
  return out
end

-- The whole window goes one row up (the robot walks higher over bedrock); the new top row is free
function M.lift(m, rows)
  m.y0 = m.y0 + rows
  local function shift(row)
    for c = 2, 16, 2 do
      local v = row[c]
      if v then
        local new = 0
        for i = 0, 15 do new = new + floor(floor(v / P8[i]) % 8 / P2[rows]) * P8[i] end
        row[c] = new
      end
    end
  end
  for _, row in pairs(m.z) do shift(row) end
  for _, row in pairs(m.wet and m.wet.z or {}) do shift(row) end
  for _, row in pairs(m.fresh and m.fresh.z or {}) do shift(row) end
  for _, row in pairs(m.gone and m.gone.z or {}) do shift(row) end
  for _, row in pairs(m.wait and m.wait.z or {}) do shift(row) end
  m.dug = FULL - (P2[max(0, m.rows - rows)] - 1)
  m.need = FULL - m.dug
end

-- For COMPLEX: cells of q x q blocks, row by row from (minX, minZ), 0 = not seen, 1 = air or dug, 2 = blocks;
-- three cells per letter ("a" = 0 .. "{" = 26).
function M.picture(m)
  local b = m.b
  local q = math.ceil(max(b.maxX - b.minX + 1, b.maxZ - b.minZ + 1) / 32)
  local nz = floor((b.maxZ - b.minZ) / q) + 1
  local n, c = nz * (floor((b.maxX - b.minX) / q) + 1), {}
  for z in pairs(m.z) do
    for x = b.minX, b.maxX do
      local v = M.get(m, x, z)
      if v then
        local p, st = floor((x - b.minX) / q) * nz + floor((z - b.minZ) / q) + 1, v > 0 and 2 or 1
        if (c[p] or 0) < st then c[p] = st end
      end
    end
  end
  local out = {}
  for p = 1, n, 3 do out[#out + 1] = string.char(97 + (c[p] or 0) + (c[p + 1] or 0) * 3 + (c[p + 2] or 0) * 9) end
  return q, table.concat(out)
end

return M
