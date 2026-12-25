-- MAXIM-ELECTRONICS // Fluids v1.0: water and lava out of the pit (loaded only where there is any)
-- A robot that moves into a fluid block deletes it, but water comes back between two sources, and what runs in through a
-- wall never ends. What is dug beside a lake fills up as well: every free place between two sources becomes a source. So:
--   1. A lake is drained as soon as the scanner sees it, before anything is dug beside it (M.first). The robot flies through
--      all sources, line by line from the top, so that a place it leaves has a source on one side at most. Where the water
--      would come back all the same, a block goes there. What has only flowed in dries up by itself.
--   2. Leaks: every wet block right outside the border, next to a free place, gets a block (placed, never dug).
--   3. When a layer is dug, it looks again (M.dry). New stone (water and lava) and the blocks put in are dug like any others.
-- Sources are what was wet at the very first look (radar.lua).

local sides = require("sides")
local os = require("os")

local M = {}
M.refused = false -- nobody may place blocks outside here (the claim of somebody else): leaks stay open

local DX = { [0] = 1, [1] = 0, [2] = -1, [3] = 0 }
local DZ = { [0] = 0, [1] = 1, [2] = 0, [3] = -1 }
local floor, abs, min, max = math.floor, math.abs, math.min, math.max
local MOVE, TURN = 25, 12

local c, map, nav, b, eyes = nil, nil, nil, nil, nil -- c = what miner.lua hands over

local function has(m, x, y, z) -- is this cell set in a bit map?
  local r = y - map.y0
  if r < 0 or r >= map.rows then return false end
  local v = m and eyes.get(m, x, z)
  return v ~= nil and floor(v / 2 ^ r) % 2 == 1
end
local function mark(m, x, y, z, on)
  if has(m, x, y, z) ~= on then eyes.set(m, x, z, (eyes.get(m, x, z) or 0) + (on and 1 or -1) * 2 ^ (y - map.y0)) end
end

-- Put a block to this side of the robot. true | false (it does not hold there) | nil (nothing on board)
local function plug(side, x, y, z, inside)
  local bad = nil
  for try = 1, 2 do
    local slot, kind, h = c.loot.plug(try == 2)
    if not slot then return bad and false end
    local ok = c.tools.place(side, slot)
    if ok then
      c.loot.used(slot, ok)
      if bad then c.loot.noPlug(bad, 3) end -- this one holds, so the other one was no block
      M.placed = M.placed + 1
      if inside then
        local k = eyes.keyOf(x, y, z)
        mark(map, x, y, z, true)
        map.kind[k], map.near[k], map.sure[k] = kind, h, true
      end
      return true
    end
    if slot == bad then break end
    bad = slot
  end
  c.loot.noPlug(bad, 1)
  return false
end

-------------------------------------------------------------------------------
-- Leaks

-- Is there anything solid beside this place, so that a block holds? One scan instead of a flight there
local function holds(l)
  local solid = false
  local seen = eyes.box(map, l[1] - 1, l[1] + 1, l[2] - 1, l[2] + 1, l[3] - 1, l[3] + 1, function(x, y, z, h, wet)
    if h ~= 0 and not wet and abs(x - l[1]) + abs(y - l[2]) + abs(z - l[3]) == 1 and not (x == l[4] and y == l[5] and z == l[6]) then solid = true end
  end)
  return solid or not seen
end

-- Close them. In open water a block only holds next to another one, so the wall grows from the shore: what did not hold is
-- tried again as soon as its neighbour is there. Returns "ok" | "none" (no blocks on board) | a stop code, and what is open
-- It did not hold although there is something solid? Three times and never once a block that held: the server forbids it.
local held, proofs = false, 0
local function stop(list)
  local waiting = {}
  while #list > 0 do
    local p, best, at = nav.pos, math.huge, nil
    for i = 1, #list do
      local l = list[i]
      local t = l[7] == "up" and 0 or (l[7] - nav.dir) % 4
      local cost = (abs(l[4] - p.x) + abs(l[5] - p.y) + abs(l[6] - p.z)) * MOVE + (t == 0 and 0 or t == 2 and 2 or 1) * TURN
      if cost < best then best, at = cost, i end
    end
    local l = table.remove(list, at)
    if not holds(l) then waiting[#waiting + 1], l.n = l, (l.n or 0) + 1
    elseif c.go(l[4], l[5], l[6]) then
      if l[7] ~= "up" then nav.face(l[7]) end
      local ok = plug(l[7] == "up" and sides.up or sides.front, l[1], l[2], l[3])
      if ok == nil then
        list[#list + 1] = l
        for i = 1, #waiting do list[#list + 1] = waiting[i] end
        return "none", list
      end
      l.done, l.n = ok, (l.n or 0) + 1
      if ok then
        held = true
        for i = #waiting, 1, -1 do
          local w = waiting[i]
          if abs(w[1] - l[1]) + abs(w[2] - l[2]) + abs(w[3] - l[3]) == 1 then list[#list + 1] = table.remove(waiting, i) end
        end
      else
        waiting[#waiting + 1] = l
        proofs = proofs + 1
        M.refused = not held and proofs >= 3
        if M.refused then
          if c.log then c.log("No blocks allowed outside: leaks stay open") end
          break
        end
      end
    else l.n = (l.n or 0) + 1 end -- (no way there)
    local st = c.house()
    if st ~= "ok" then return st, waiting end
  end
  for i = 1, #waiting do list[#list + 1] = waiting[i] end
  return "ok", list
end

-------------------------------------------------------------------------------
-- Lakes

-- What is wet inside right now: a bit map, the number of wet blocks, and the box around them. a = only look in this box
local function survey(a)
  local n = floor(64 / map.rows)
  local w = max(1, floor(n ^ 0.5))
  local d = floor(n / w)
  a = a or { b.minX, b.maxX, b.minZ, b.maxZ }
  map.now = { z = {}, x0 = map.x0 }
  for x = a[1], a[2], w do
    for z = a[3], a[4], d do eyes.look(map, x, min(a[2], x + w - 1), z, min(a[4], z + d - 1)) end
  end
  local now, wet = map.now, 0
  map.now = nil
  for z in pairs(now.z) do
    for x = a[1], a[2] do wet = wet + (map.pop[eyes.get(now, x, z) or 0] or 0) end
  end
  return now, wet
end

local function boxOf(s) -- (one block wider)
  local a = { 1e9, -1e9, 1e9, -1e9 }
  for z in pairs(s.z) do
    for x = b.minX, b.maxX do
      if (eyes.get(s, x, z) or 0) > 0 then a = { min(a[1], x), max(a[2], x), min(a[3], z), max(a[4], z) } end
    end
  end
  return { max(b.minX, a[1] - 1), min(b.maxX, a[2] + 1), max(b.minZ, a[3] - 1), min(b.maxZ, a[4] + 1) }
end

-- How far does the lake go? Look around it until nothing new turns up. Returns the box around it
local function explore()
  local n = floor(64 / map.rows)
  local w = max(1, floor(n ^ 0.5))
  local d, a = floor(n / w), nil
  for _ = 1, 16 do
    if not map.fresh then break end
    local e = boxOf(map.fresh)
    a = a and { min(a[1], e[1]), max(a[2], e[2]), min(a[3], e[3]), max(a[4], e[4]) } or e
    map.fresh = nil
    for x = a[1], a[2], w do
      for z = a[3], a[4], d do
        local x1, z1, new = min(a[2], x + w - 1), min(a[4], z + d - 1), false
        for cx = x, x1 do for cz = z, z1 do new = new or eyes.get(map, cx, cz) == nil end end
        if new then eyes.look(map, x, x1, z, z1) end
      end
    end
  end
  return a
end

-- The sources: wet since the first look, and what has become one between two of them. gone = drained already: what is wet
-- there has only flowed in (nil = it did not dry up, so one of them has come back); all = it can be anywhere
local function sources(now, gone, all)
  local first = map.wet or { z = {}, x0 = map.x0 } -- (nothing wet at the first look: all of it has run in)
  local s = { z = {}, x0 = map.x0 }
  local y0, y1 = map.y0, map.y0 + map.rows - 1
  local function each(fn) for z = b.minZ, b.maxZ do if now.z[z] then for x = b.minX, b.maxX do for y = y0, y1 do if has(now, x, y, z) then fn(x, y, z) end end end end end end
  local count = 0
  each(function(x, y, z) if all or has(first, x, y, z) and not (gone and has(gone, x, y, z)) then mark(s, x, y, z, true) end end)
  -- Free places between two of them are sources as well, or will be in a moment: where the robot is now, or just was
  local list = {}
  each(function(x, y, z) if has(s, x, y, z) then list[#list + 1] = eyes.keyOf(x, y, z) end end)
  local i = 1
  while list[i] do
    local k = list[i]
    local x, y, z = k % 512 - 256, floor(k / 262144) - 512, floor(k / 512) % 512 - 256
    for d = 0, 3 do
      local x2, z2, n = x + DX[d], z + DZ[d], 0
      if c.state(x2, y, z2) == 0 and not has(s, x2, y, z2) then
        for e = 0, 3 do if has(s, x2 + DX[e], y, z2 + DZ[e]) then n = n + 1 end end
        if n >= 2 and (has(now, x2, y, z2) or c.state(x2, y - 1, z2) ~= 0 or has(s, x2, y - 1, z2)) then
          mark(s, x2, y, z2, true)
          list[#list + 1] = eyes.keyOf(x2, y, z2)
        end
      end
    end
    i = i + 1
  end
  count = #list
  return s, count
end

-- Connected sources of the row y, each group as a list of { x, z }
local function groups(s, y)
  local out, seen = {}, {}
  local function key(x, z) return x * 1024 + z end
  for z0 = b.minZ, b.maxZ do
    for x0 = b.minX, s.z[z0] and b.maxX or b.minX - 1 do
      if has(s, x0, y, z0) and not seen[key(x0, z0)] then
        local g = { { x0, z0 } }
        seen[key(x0, z0)] = true
        local i = 1
        while g[i] do
          for dx = -1, 1 do for dz = -1, 1 do
            local x, z = g[i][1] + dx, g[i][2] + dz
            if x >= b.minX and x <= b.maxX and z >= b.minZ and z <= b.maxZ and not seen[key(x, z)] and has(s, x, y, z) then seen[key(x, z)] = true; g[#g + 1] = { x, z } end
          end end
          i = i + 1
        end
        out[#out + 1] = g
      end
    end
  end
  return out
end

-- The way through a group: line by line along its longer side, back and forth, from the corner that is nearest. That way a
-- place the robot leaves has a source on one side at most
local function order(g)
  local lo, hi = { 1e9, 1e9 }, { -1e9, -1e9 }
  for i = 1, #g do for a = 1, 2 do lo[a], hi[a] = min(lo[a], g[i][a]), max(hi[a], g[i][a]) end end
  local along = hi[1] - lo[1] >= hi[2] - lo[2] and 1 or 2
  local across = 3 - along
  local p = { nav.pos.x, nav.pos.z }
  local up = abs(p[across] - lo[across]) <= abs(p[across] - hi[across])
  local rows, out = {}, {}
  for i = 1, #g do local r = g[i][across]; rows[r] = rows[r] or {}; table.insert(rows[r], g[i]) end
  local at = p[along]
  for i = 0, hi[across] - lo[across] do
    local row = rows[up and lo[across] + i or hi[across] - i]
    if row then
      table.sort(row, function(x, y) return x[along] < y[along] end)
      local fwd = abs(at - row[1][along]) <= abs(at - row[#row][along])
      for j = 1, #row do out[#out + 1] = row[fwd and j or #row + 1 - j] end
      at = out[#out][along]
    end
  end
  return out
end

-- Does the water come back here when the robot leaves (to the column n)? Between two sources, on something solid or wet
local function returns(s, x, y, z, n)
  if c.state(x, y - 1, z) == 0 and not has(s, x, y - 1, z) then return false end
  local k = 0
  for d = 0, 3 do
    local x2, z2 = x + DX[d], z + DZ[d]
    if has(s, x2, y, z2) and not (n and n[1] == x2 and n[2] == z2) then k = k + 1 end
  end
  return k >= 2
end

-- Lava, or another fluid that never makes new sources? side = where the robot has it
local function dead(side)
  local info = c.tools.analyze(side)
  return info ~= nil and not tostring(info.name):find("water")
end

-- Leaks are still open: then water comes back from there while the robot is draining. It has to wait until they are closed
local function pointless(open)
  local l = open[1]
  if not l then return false end
  if not c.go(l[4], l[5], l[6]) then return true end
  if l[7] ~= "up" then nav.face(l[7]) end
  return not dead(l[7] == "up" and sides.up or sides.front)
end

-- One step backwards and a block into the place left: nothing can come back there. d = direction to go
local function leave(d, x, y, z)
  nav.face((d + 2) % 4)
  if not nav.nudge(-1) then return false end
  return plug(sides.front, x, y, z, true)
end

-- Fly through all sources, the highest row first: where a robot moves in, the fluid is gone
local function drink(s)
  local function wet(x, y, z) return has(s, x, y, z) end -- (not through the lake: that would fill up again)
  for y = map.y0 + map.rows - 1, map.y0, -1 do
    local list = groups(s, y)
    while #list > 0 do
      local best, at = math.huge, nil
      for i = 1, #list do
        for j = 1, #list[i] do
          local d = abs(list[i][j][1] - nav.pos.x) + abs(list[i][j][2] - nav.pos.z)
          if d < best then best, at = d, i end
        end
      end
      local g, lava = order(table.remove(list, at)), nil
      for i = 1, #g do
        local x, z = g[i][1], g[i][2]
        if c.go(x, y, z, wet) then
          mark(s, x, y, z, false)
          map.gone = map.gone or { z = {}, x0 = map.x0 }
          mark(map.gone, x, y, z, true)
          local n = g[i + 1]
          local back = returns(s, x, y, z, n)
          for d = 0, back and lava == nil and 3 or -1 do
            if lava == nil and has(s, x + DX[d], y, z + DZ[d]) then lava = dead(nav.relSide(d)) end
          end
          if back and not lava then
            local d = n and abs(n[1] - x) + abs(n[2] - z) == 1 and (n[1] > x and 0 or n[1] < x and 2 or n[2] > z and 1 or 3) or nil
            for a = 0, not d and 3 or -1 do -- (the next one is not beside this one: any free place will do)
              local x2, z2 = x + DX[a], z + DZ[a]
              if not d and c.state(x2, y, z2) == 0 and not has(s, x2, y, z2) then d = a end
            end
            if d then leave(d, x, y, z) end
          end
        end
        local st = c.house()
        if st ~= "ok" then return st end
      end
    end
  end
  return "ok"
end

-------------------------------------------------------------------------------
-- Does it come from above? Then nothing helps down here. Returns the row in which it starts (a source that came back in a
-- finished layer, or a leak that is still open), or nil
local function above(a)
  a = a or { b.minX, b.maxX, b.minZ, b.maxZ }
  local y, falls, top = map.y0 + map.rows, {}, nil
  for x = a[1], a[2], 8 do for z = a[3], a[4], 8 do
    eyes.box(map, x, min(a[2], x + 7), y, y, z, min(a[4], z + 7), function(cx, _, cz, _, wet) if wet then falls[#falls + 1] = { cx, cz } end end)
  end end
  for i = 1, #falls, max(1, floor(#falls / 6)) do -- a few of them are enough
    local x, z = falls[i][1], falls[i][2]
    local up = y
    eyes.box(map, x, x, y, min(y + 40, nav.pos.y + 32), z, z, function(_, cy, _, _, wet) if wet and cy == up + 1 then up = cy end end)
    top = max(top or up, up)
  end
  return top
end

-- What has only run in dries up by itself: wait for it, as long as it gets less. Returns what is still wet, how much | nil, stop code
local function settle(box, now, wet)
  local same = 0
  while wet > 0 and same < 8 do
    os.sleep(1)
    local st = c.house()
    if st ~= "ok" then return nil, st end
    local n = wet
    now, wet = survey(box)
    same = wet == n and same + 1 or 0
  end
  return now, wet
end

-- The geolyzer tells right beside the robot what is a source (metadata 0), what has run out of one (1-7, more with every
-- block) and what falls down from above (8-15). d = direction 0-3, 4 = down. Returns nil when there is no fluid
local function level(d)
  if d < 4 then nav.face(d) end
  local info = c.tools.analyze(d < 4 and sides.front or sides.down)
  return info and (tonumber(info.hardness) or 0) >= 90 and tonumber(info.metadata) or nil
end

-- Up the stream from there: does it come from a source inside the task?
local function spring(d)
  for _ = 1, 8 do
    local m, p = level(d), nav.pos
    if not m or m > 7 then return false elseif m == 0 then return true end
    local x, y, z = p.x + (DX[d] or 0), d == 4 and p.y - 1 or p.y, p.z + (DZ[d] or 0)
    if c.state(x, y, z) ~= 0 or not c.go(x, y, z) then return false end
    local first = nav.dir
    d = nil
    for i = 0, 3 do
      local e = (first + i) % 4
      local n = c.state(p.x + DX[e], p.y, p.z + DZ[e]) == 0 and level(e)
      if n == 0 then return true end
      if n and n < m then d, m = e, n end
    end
    if not d then return false end
  end
  return false
end

-- Is it only running water? Up to three places are followed to where it comes from, starting where it is dry
local function runs(s, now)
  local seen, last = 0, {}
  while seen < 3 do
    local p, best, at = nav.pos, 40, nil
    for y = map.y0, map.y0 + map.rows - 1 do for x = b.minX, b.maxX do for z = b.minZ, b.maxZ do
      if s.z[z] and has(s, x, y, z) then
        for d = 0, 4 do
          local x2, y2, z2 = x - (DX[d] or 0), d == 4 and y + 1 or y, z - (DZ[d] or 0)
          local cost = abs(x2 - p.x) + abs(y2 - p.y) + abs(z2 - p.z)
          for i = 1, #last do if abs(x - last[i][1]) + abs(z - last[i][2]) < 5 then cost = 99 end end
          if cost < best and c.state(x2, y2, z2) == 0 and not has(now, x2, y2, z2) then best, at = cost, { x, z, x2, y2, z2, d } end
        end
      end
    end end end
    if not at then break end
    last[#last + 1] = at
    if c.go(at[3], at[4], at[5]) then
      if spring(at[6]) then return false end
      seen = seen + 1
    end
    if #last > 5 then break end
  end
  return seen > 0
end

-- A lake has just come into sight, or a swing has opened a leak: that comes first. Returns "ok" | a stop code.
-- map.wait = a lake that has to wait, for want of blocks for its leaks (miner.lua digs far away from it then)
function M.first(context)
  c, map, nav, eyes = context, context.map, context.nav, context.eyes
  b, M.placed = map.b, 0
  local a = map.fresh and explore() or nil
  local st, try = "ok", c.leaks()
  if #try > 0 and not M.refused then st = stop(try) end
  if st ~= "ok" and st ~= "none" then
    map.fresh = map.fresh or a and map.wet -- (a trip home in between: go on with it)
    return st
  end
  if not a then return "ok" end
  local now, wet = survey(a)
  if wet > 0 and c.flooded and above() and runs(sources(now, map.gone), now) then -- it comes from the layer above, where a leak is still open: no lake
    map.unsure = true
    return "ok"
  end
  if c.old and wet > 0 and not map.known then -- the robot has been here before: is this what is left of the last time?
    now, wet = settle(a, now, wet)
    if not now then map.fresh = map.wet; return wet end
  end
  local s, count = sources(now, map.gone)
  if count == 0 then return "ok" end
  local open = {}
  for _, l in ipairs(c.leaks(true)) do
    if l[4] >= a[1] and l[4] <= a[2] and l[6] >= a[3] and l[6] <= a[4] then open[#open + 1] = l end
  end
  if pointless(open) then map.wait = s; return "ok" end
  if c.log then c.log("Draining " .. count .. " blocks of water or lava") end
  st = drink(s)
  if st == "ok" then map.drained = true else map.fresh = s end
  return st
end

-- "ok" = dry, or nothing more can be done | "more" = there is something to dig (the blocks put in) | a stop code
function M.dry(context)
  c, map, nav, eyes = context, context.map, context.nav, context.eyes
  b, M.placed = map.b, 0
  local list = c.leaks
  M.source = nil -- the row above from which it comes
  M.open = 0 -- leaks that could not be closed
  if #list > 0 and c.times == 1 and c.log and not M.refused then c.log("Closing " .. #list .. " leaks") end
  local st, open = "ok", list
  if not M.refused then st, open = stop(list) end
  M.open = #open
  local closed = M.placed -- (what is stopped here may find another way in: look again)
  if st ~= "ok" and st ~= "none" then return st end
  local box = not map.grown and map.wetBox or nil
  map.grown, map.wait = nil, nil -- (grown: set again by the next look that finds new stone: that has to be dug)
  local now, wet = survey(box)
  if wet == 0 then return (closed > 0 or map.grown) and "more" or "ok" end
  map.wetBox = map.wetBox or boxOf(now)
  local s, count = sources(now, map.gone)
  if count == 0 or c.times > 1 or map.unsure then -- every source is gone. What ran out of them needs a moment
    M.source = above(box)
    if M.source or #open > 0 then return map.grown and "more" or "ok" end
    if closed > 0 and c.times == 1 then return "more" end
    now, wet = settle(box, now, wet)
    if not now then return wet end
    if wet == 0 then return (closed > 0 or map.grown) and "more" or "ok" end
    s, count = sources(now) -- it does not dry up: one of them has come back
    if count == 0 or c.times > 2 then s, count = sources(now, nil, true) end
  end
  if pointless(open) then return "ok" end
  st = drink(s)
  return st == "ok" and "more" or st
end

return M
