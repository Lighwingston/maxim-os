-- MAXIM-ELECTRONICS // Autopilot v1.0 (shared by every robot)
-- Flies a robot to a world position by the shortest route it knows, WITHOUT ever breaking a block (it never swings).
--   * Unknown space counts as free: A* plans straight, obstacles are learned on the way (geolyzer look-ahead if
--     installed, otherwise by touch) and the route is planned again. Learned obstacles are kept for the next trip.
--   * Knows the flight limit: without a Hover Upgrade a robot >8 blocks above ground can only sink or touch a wall.
-- World coordinates come from a Navigation Upgrade (relative to its map centre) or are typed in from F3.
-- The program supplies a small `drive`:
--   where() -> x, y, z, dir     dir: 0 = +X (east), 1 = +Z (south), 2 = -X (west), 3 = -Z (north)
--   face(dir); move(side) -> ok, reason     side: "front" | "up" | "down" (must not dig)
--   extra(x, y, z) -> cost      optional: ticks of penalty for cells to keep away from
--   onStep(state, stepsLeft) -> stop        optional: a returned string ends the trip with that reason

local component = require("component")
local computer = require("computer")
local os = require("os")

local M = {}

M.STEP_ENERGY = 26 -- one move incl. idle draw (15 + 10 ticks x 0.8) plus a share of the turns

local STORE = "/maxim/places.txt"
local MAP = "/maxim/places_map.txt" -- obstacles met on earlier trips, loaded only while flying
local MAX_KNOWN = 1500
local DX = { [0] = 1, [1] = 0, [2] = -1, [3] = 0, [4] = 0, [5] = 0 }
local DZ = { [0] = 0, [1] = 1, [2] = 0, [3] = -1, [4] = 0, [5] = 0 }
local DY = { [0] = 0, [1] = 0, [2] = 0, [3] = 0, [4] = 1, [5] = -1 }
local BACK = { [0] = 2, [1] = 3, [2] = 0, [3] = 1, [4] = 5, [5] = 4 }
local FACING = { [5] = 0, [3] = 1, [4] = 2, [2] = 3 } -- Minecraft side number -> dir

-------------------------------------------------------------------------------
-- Position and saved places

-- Real position of the robot: { x, y, z, dir } or nil, reason
function M.locate()
  if not component.isAvailable("navigation") then return nil, "no Navigation Upgrade" end
  local nav = component.navigation
  local ok, x, y, z = pcall(nav.getPosition)
  if not ok or not x then return nil, "outside the upgrade's map" end
  local okF, f = pcall(nav.getFacing)
  return { x = math.floor(x), y = math.floor(y), z = math.floor(z), dir = okF and FACING[f] or 0 }
end

local places -- name -> { x, y, z, typed }

local function readAll(path)
  local f = io.open(path, "r")
  if not f then return "" end
  local text = f:read("*a") or ""
  f:close()
  return text
end

local function loadPlaces()
  if places then return end
  places = {}
  for name, x, y, z, t in readAll(STORE):gmatch("P (%S+) (%-?%d+) (%-?%d+) (%-?%d+) (%d)") do
    places[name] = { x = tonumber(x), y = tonumber(y), z = tonumber(z), typed = t == "1" }
  end
end

local function storePlaces()
  local f = io.open(MAP, "w") -- the known obstacles belong to the old coordinates
  if f then f:close() end
  f = io.open(STORE, "w")
  if not f then return false end
  for name, p in pairs(places) do f:write(string.format("P %s %d %d %d %d\n", name, p.x, p.y, p.z, p.typed and 1 or 0)) end
  f:close()
  return true
end

function M.place(name) loadPlaces(); return places[name] end
-- typed = coordinates come from F3, not from the Navigation Upgrade (the two must never be mixed)
function M.savePlace(name, x, y, z, typed)
  loadPlaces()
  places[name] = { x = x, y = y, z = z, typed = typed and true or false }
  return storePlaces()
end
function M.forgetPlace(name) loadPlaces(); places[name] = nil; return storePlaces() end

-- Energy to get from a to b before the way is known (detours included)
function M.estimate(a, b)
  return (math.abs(a.x - b.x) + math.abs(a.y - b.y) + math.abs(a.z - b.z)) * M.STEP_ENERGY * 1.4 + 800
end

-------------------------------------------------------------------------------
-- Route planning

local function keyOf(x, y, z) return (x + 32768) + (z + 32768) * 65536 + y * 4294967296 end

-- A* from s to goal; returns a list of directions (0..5), plus true if the goal is reached by it.
local function plan(trip, sx, sy, sz, sdir)
  local gx, gy, gz = trip.x, trip.y, trip.z
  local solid, noLift, extra, visits = trip.solid, trip.noLift, trip.extra, trip.visits
  local limit = math.max(400, math.min(4000, math.floor((computer.freeMemory() - 30000) / 130)))
  local hf, hk, n = {}, {}, 0           -- binary heap: f, key
  local info = {}                       -- key -> g * 8 + arrival direction
  local function h(x, y, z)
    local ax, az = math.abs(x - gx), math.abs(z - gz)
    return (ax + az + math.abs(y - gy)) * 10 + ((ax > 0 and az > 0) and 10 or 0)
  end
  local function push(f, k)
    n = n + 1
    local i = n
    while i > 1 do
      local p = math.floor(i / 2)
      if hf[p] <= f then break end
      hf[i], hk[i] = hf[p], hk[p]
      i = p
    end
    hf[i], hk[i] = f, k
  end
  local function pop()
    local f, k = hf[1], hk[1]
    local lf, lk = hf[n], hk[n]
    hf[n], hk[n] = nil, nil
    n = n - 1
    if n > 0 then
      local i = 1
      while true do
        local c = i * 2
        if c > n then break end
        if c < n and hf[c + 1] < hf[c] then c = c + 1 end
        if hf[c] >= lf then break end
        hf[i], hk[i] = hf[c], hk[c]
        i = c
      end
      hf[i], hk[i] = lf, lk
    end
    return f, k
  end

  local goal, start = keyOf(gx, gy, gz), keyOf(sx, sy, sz)
  info[start] = sdir
  push(h(sx, sy, sz) * 1.001, start)
  local nodes, bestK, bestH, found = 0, start, h(sx, sy, sz), false
  while n > 0 do
    local f, k = pop()
    local y = math.floor(k / 4294967296)
    local r = k - y * 4294967296
    local z = math.floor(r / 65536)
    local x = r - z * 65536 - 32768
    z = z - 32768
    local v = info[k]
    local g, from = math.floor(v / 8), v % 8
    local hh = h(x, y, z)
    if f <= g + hh * 1.001 + 0.01 then -- not outdated
      if k == goal then found, bestK = true, k; break end
      if hh < bestH then bestK, bestH = k, hh end
      nodes = nodes + 1
      if nodes > limit then break end
      if nodes % 200 == 0 then os.sleep(0) end
      for d = 0, 5 do
        local ny = y + DY[d]
        if (d == 5 or not noLift[k]) and ny >= 1 and ny <= 255 then
          local nx, nz = x + DX[d], z + DZ[d]
          local nk = keyOf(nx, ny, nz)
          if not solid[nk] then
            local ng = g + 10 + ((d < 4 and from < 4 and d ~= from) and ((d - from) % 4 == 2 and 20 or 10) or 0)
              + (visits[nk] or 0) + (extra and extra(nx, ny, nz) or 0)
            local old = info[nk]
            if not old or ng < math.floor(old / 8) then
              info[nk] = ng * 8 + d
              push(ng + h(nx, ny, nz) * 1.001, nk)
            end
          end
        end
      end
    end
  end
  if bestK == start then return nil end
  local path, k = {}, bestK
  while k ~= start do
    local d = info[k] % 8
    path[#path + 1] = d
    k = k - DX[d] - DZ[d] * 65536 - DY[d] * 4294967296
  end
  for i = 1, math.floor(#path / 2) do path[i], path[#path + 1 - i] = path[#path + 1 - i], path[i] end
  return path, found
end

-- Scan a box (world offsets, max 64 blocks, one tick) into the map. Offsets are world axes: no compass needed.
local function scan(trip, x, y, z, x0, x1, y0, y1, z0, z1)
  local ok, data = pcall(component.geolyzer.scan, x0, z0, y0, x1 - x0 + 1, z1 - z0 + 1, y1 - y0 + 1, true)
  if not ok or type(data) ~= "table" then return end
  local i, solid = 0, trip.solid
  for cy = y0, y1 do for cz = z0, z1 do for cx = x0, x1 do
    i = i + 1
    local v = data[i] or 0
    if cx ~= 0 or cy ~= 0 or cz ~= 0 then
      local k = keyOf(x + cx, y + cy, z + cz)
      if v ~= 0 and v < 90 then -- 100 = water/lava, a robot flies through
        if not solid[k] then solid[k] = true; trip.count = trip.count + 1 end
      elseif solid[k] then solid[k] = nil; trip.count = trip.count - 1 end
    end
  end end end
end

-- Something is in the way: look around once (16 x 16 x 4 blocks, 16 ticks) to see walls, corners and doors as a whole
local function survey(trip, x, y, z)
  if not component.isAvailable("geolyzer") then return end
  if trip.lx and math.abs(x - trip.lx) + math.abs(z - trip.lz) < 6 and math.abs(y - trip.ly) < 3 then return end
  trip.lx, trip.ly, trip.lz = x, y, z
  local y0 = trip.y < y and -3 or 0
  for bx = -8, 4, 4 do for bz = -8, 4, 4 do scan(trip, x, y, z, bx, bx + 3, y0, y0 + 3, bz, bz + 3) end end
end

-- Look-ahead: 63 blocks in the flight direction
local function look(trip, x, y, z, d)
  if not component.isAvailable("geolyzer") then return end
  local x0, x1, y0, y1, z0, z1 = -1, 1, -1, 1, -1, 1
  if d == 0 then x0, x1, z0, z1 = 1, 3, -3, 3 elseif d == 2 then x0, x1, z0, z1 = -3, -1, -3, 3
  elseif d == 1 then z0, z1, x0, x1 = 1, 3, -3, 3 elseif d == 3 then z0, z1, x0, x1 = -3, -1, -3, 3
  elseif d == 4 then y0, y1 = 1, 7 else y0, y1 = -7, -1 end
  scan(trip, x, y, z, x0, x1, y0, y1, z0, z1)
end

local function unkey(k)
  local y = math.floor(k / 4294967296)
  local r = k - y * 4294967296
  local z = math.floor(r / 65536)
  return r - z * 65536 - 32768, y, z - 32768
end

-- MAP file: line "R <from> <to> <steps>" = best route flown so far (a digit per step), then one obstacle per line
local function loadMap(trip, from)
  local text = readAll(MAP)
  local a, b, steps = text:match("^R (%d+) (%d+) (%d+)\n")
  a, b = tonumber(a), tonumber(b)
  if a then trip.best = { a, b, steps } end
  if a == from and b == keyOf(trip.x, trip.y, trip.z) then
    trip.route = {}
    for i = 1, #steps do trip.route[i] = tonumber(steps:sub(i, i)) end
  elseif b == from and a == keyOf(trip.x, trip.y, trip.z) then -- the same way back
    trip.route = {}
    for i = #steps, 1, -1 do trip.route[#trip.route + 1] = BACK[tonumber(steps:sub(i, i))] end
  end
  for x, y, z in text:gsub("^R [^\n]*\n", ""):gmatch("(%-?%d+) (%-?%d+) (%-?%d+)\n") do
    local k = keyOf(tonumber(x), tonumber(y), tonumber(z))
    if not trip.solid[k] then trip.solid[k] = true; trip.count = trip.count + 1 end
  end
  trip.old = trip.count > 0
end

local function saveMap(trip)
  local f = io.open(MAP, "w")
  if not f then return end
  if trip.best then f:write(string.format("R %.0f %.0f %s\n", trip.best[1], trip.best[2], trip.best[3])) end
  for k in pairs(trip.solid) do
    if trip.solid[k] ~= "entity" then f:write(string.format("%d %d %d\n", unkey(k))) end
  end
  f:close()
end

-- Low RAM: forget what is far from both the robot and the destination
local function trim(trip, px, py, pz)
  for _, reach in ipairs({ 24, 10 }) do
    if trip.count <= MAX_KNOWN then return end
    for k in pairs(trip.solid) do
      local x, y, z = unkey(k)
      if math.abs(x - px) + math.abs(y - py) + math.abs(z - pz) > reach
        and math.abs(x - trip.x) + math.abs(y - trip.y) + math.abs(z - trip.z) > reach then
        trip.solid[k] = nil; trip.count = trip.count - 1
      end
    end
  end
end

-- Fly to world position (x, y, z). Returns true, stats | false, reason, stats   (stats = { steps, energy })
-- Reasons: "no route" | "energy" | whatever drive.onStep returned
function M.go(drive, x, y, z)
  local trip = { x = x, y = y, z = z, solid = {}, count = 0, noLift = {}, visits = {}, extra = drive.extra }
  local sx, sy, sz = drive.where()
  loadMap(trip, keyOf(sx, sy, sz))
  local flown, at = {}, { [keyOf(sx, sy, sz)] = 0 } -- steps so far without loops; cell -> number of steps to it
  trip.solid[keyOf(x, y, z)] = nil
  local stats, e0 = { steps = 0, energy = 0 }, computer.energy()
  local function finish(ok, reason)
    stats.energy = math.max(0, e0 - computer.energy())
    saveMap(trip)
    if ok then return true, stats end
    return false, reason, stats
  end
  for _ = 1, 600 do
    local px, py, pz, dir = drive.where()
    if px == x and py == y and pz == z then
      local a, b, best = keyOf(sx, sy, sz), keyOf(x, y, z), trip.best
      local same = best and ((best[1] == a and best[2] == b) or (best[1] == b and best[2] == a))
      if #flown > 0 and (not same or trip.lost or #flown < #best[3]) then trip.best = { a, b, table.concat(flown) } end
      return finish(true)
    end
    trim(trip, px, py, pz)
    local path, complete = plan(trip, px, py, pz, dir)
    if not path and trip.old then -- the map of earlier trips may be outdated: try once with a fresh one
      trip.solid, trip.count, trip.old, trip.lx = {}, 0, false, nil
      path, complete = plan(trip, px, py, pz, dir)
    end
    if trip.route then -- fly the proven route unless the map promises a much shorter one
      if not (path and complete and #path * 1.25 < #trip.route) then path, complete, trip.proven = trip.route, true, true end
      trip.route = nil
    end
    if not path then return finish(false, "no route") end
    local seenDir, sinceLook = nil, 0
    for i = 1, #path do
      local d = path[i]
      if d < 4 then drive.face(d) end
      if d ~= seenDir or sinceLook >= 3 then look(trip, px, py, pz, d); seenDir, sinceLook = d, 0 end
      local nx, ny, nz = px + DX[d], py + DY[d], pz + DZ[d]
      if trip.solid[keyOf(nx, ny, nz)] and not (nx == x and ny == y and nz == z) then
        trip.lost = trip.lost or trip.proven
        survey(trip, px, py, pz)
        break
      end
      local side = d == 4 and "up" or d == 5 and "down" or "front"
      local ok, reason
      for wait = 1, 20 do -- somebody stands in the way: give them 10 s
        ok, reason = drive.move(side)
        if ok or reason ~= "entity" then break end
        os.sleep(0.5)
      end
      if not ok then
        if reason == "not enough energy" then return finish(false, "energy") end
        trip.lost = trip.lost or trip.proven
        if reason == "impossible move" then trip.noLift[keyOf(px, py, pz)] = true -- too high: only down from here
        else -- "entity": somebody stands there, no reason to avoid the place forever
          trip.solid[keyOf(nx, ny, nz)] = (reason == "entity") and "entity" or true
          trip.count = trip.count + 1
          survey(trip, px, py, pz)
        end
        break
      end
      px, py, pz = nx, ny, nz
      stats.steps, sinceLook = stats.steps + 1, sinceLook + 1
      local here = keyOf(px, py, pz)
      if at[here] then -- been here before: cut the loop out of the route
        for j = #flown, at[here] + 1, -1 do flown[j] = nil end
        for c, n in pairs(at) do if n > at[here] then at[c] = nil end end
      else
        flown[#flown + 1] = d
        at[here] = #flown
      end
      if not complete then -- planned only part of the way: walking back over old ground gets more and more expensive
        local k = keyOf(px, py, pz)
        trip.visits[k] = (trip.visits[k] or 0) + 20
      end
      local stop = drive.onStep and drive.onStep(#path - i)
      if stop then return finish(false, stop) end
    end
    if trip.solid[keyOf(x, y, z)] then return finish(false, "no route") end -- something stands on the destination
  end
  return finish(false, "no route")
end

return M
