-- MAXIM-ELECTRONICS // Miner v1.0: decides what to dig next
-- One move opens at most 9 new blocks, so the best a robot can do is: one 3x3 swing, one move, and nothing else.
--   * Every swing is 3x3 and stands where it takes the most. Blocks of another kind (dirt in stone, ...) are collected
--     over three slices and then taken with the cheapest swings (takeAll), never one by one.
--   * If the middle of a wall is already gone, a filler block goes there (patch): hitting it takes everything of its kind
--     around it. Placing costs no energy, walking around to hit the rest from elsewhere does.
--   * Swings are free and tell the truth: 9 items came in = the slice is empty. Only when fewer come in, or when the
--     ground ahead is not known to be solid, the robot looks (10 energy for 7 slices; a move costs 15).
--   * Nothing is remembered as a plan. After every run the cheapest next one is chosen from the map of the layer, so an
--     interruption (charging, power cut, a cave, an animal) never needs special treatment.

local sides = require("sides")
local os = require("os")
local tasks = require("tasks")

local M = {}

local DX = { [0] = 1, [1] = 0, [2] = -1, [3] = 0 }
local DZ = { [0] = 0, [1] = 1, [2] = 0, [3] = -1 }
local floor, abs, min, max = math.floor, math.abs, math.min, math.max

-- Prices = energy + ticks
local MOVE, TURN, SWING, SWAP, LOOK, PLACE = 25, 12, 6, 5, 11, 13
local GAP = 2       -- empty slices inside a run that are simply walked through
local LANE = 6      -- slight preference for the first lanes, so that no single lane stays behind
local STALL = 24    -- so many decisions in a row that brought nothing: the rest of the layer is given up
local LOST = 6      -- so many places in a row that could not be reached: the others around here cannot either
local SOLID = 3     -- so many full slices in a row: the ground is solid, no need to look before digging

local FREE, BLOCK, UNSEEN, ROCK, OUT, LATER, ABOVE = 0, 1, 2, 3, 4, 5, 6

local tools, nav, loot, eyes = nil, nil, nil, nil -- eyes: map functions; canLook: is there a working scanner?
local canLook = false
local lakes = {} -- layers left wet: where the lake was at the first look. Later on nobody can tell it from what has run in
local tries, noStart, later = {}, {}, {} -- swings per block; starts nobody can get to; blocks given up (nil = second round)
local map, layer, plan, lanes, up, quarry = nil, nil, nil, nil, false, false
local items = 0               -- what the last swing brought in
local calm, full = 0, 0       -- swings in a row that met one kind of ground only / that were completely filled
local above = {}              -- blocks that stayed in the layer before (bedrock, ...): not everything up there is free
local final = false           -- bedrock: this is the last layer
local claims = {}             -- blocks whose kind is only what they say themselves: a swing that shows otherwise counts more
local entering = false        -- the way in was found just now: do not look for it again
local ENDS = { again = true, abort = true, pause = true, stuck = true } -- codes that end a layer: everything else only means that a place cannot be reached
local compass = 3             -- tries to find the scanner's direction in the pit
local swings, quick = 0, 0     -- in this layer: all 3x3 swings, and those that broke the block at once
local ctx = nil               -- what the navigation has to know about the task
local house = nil             -- function(x, y, z): service, keys, telemetry -> "ok" or a stop code
local log = nil
M.state = "DIGGING"
M.wider = false               -- the user allows 3x3 swings that reach out of an area less than 3 wide or high
M.quick = 0.7                 -- share of the swings in the last layer that broke the block at once
M.lane, M.done = 0, 0         -- progress: finished lanes, finished slices of the next one

function M.init(toolsMod, navMod, lootMod, houseFn, logFn)
  tools, nav, loot, house, log, lakes = toolsMod, navMod, lootMod, houseFn, logFn, {}
  nav.onDig = function(x, y, z) if map then M.free(x, y, z) end end
  nav.fill = function(side, kind)
    local slot, h = loot.filler(kind)
    if not slot then return end
    local placed = tools.place(side, slot)
    loot.used(slot, placed)
    if placed then tools.strike(side, h, true) end
  end
end

-- Forget the map (RAM for the route planner). The layer is looked at anew afterwards.
function M.reset()
  map, eyes, calm, full, package.loaded.fluid = nil, nil, 0, 0, nil
  if nav then nav.map = nil end
end
function M.layer() return layer end

-------------------------------------------------------------------------------
-- What is where

local function state(x, y, z)
  local b = map.b
  if x < b.minX or x > b.maxX or z < b.minZ or z > b.maxZ then return OUT end
  local r = y - map.y0
  if r < 0 then return y < layer.taskYMin and OUT or up and FREE or LATER end
  if r >= map.rows then return y > layer.taskYMax and ABOVE or up and LATER or above[eyes.keyOf(x, y, z)] and ROCK or FREE end
  local bit = 2 ^ r
  local v = eyes.get(map, x, z)
  local need = floor(map.need / bit) % 2 == 1
  if v == nil then
    if floor(map.dug / bit) % 2 == 1 or map.part[eyes.keyOf(x, y, z)] then return map.skip[eyes.keyOf(x, y, z)] and ROCK or FREE end
    return need and UNSEEN or LATER
  end
  if floor(v / bit) % 2 == 0 then return map.skip[eyes.keyOf(x, y, z)] and ROCK or FREE end
  return need and BLOCK or LATER
end

-- Can the robot fly there? Over the pit, at the height of the dock, there is usually nothing in the way (nav.step looks).
local avoid = nil -- function(x, y, z): fly around these places (water that would come back)
local function open(x, y, z)
  if avoid and avoid(x, y, z) then return false end
  local st = state(x, y, z)
  return st == FREE or st == ABOVE and y == 0 and not up, st == FREE
end

local function forget(k) map.near[k], map.kind[k], map.sure[k], map.fixed[k] = nil, nil, nil, nil end

-- This cell is empty now
function M.free(x, y, z)
  local r = y - map.y0
  local b = map.b
  if r < 0 or r >= map.rows or x < b.minX or x > b.maxX or z < b.minZ or z > b.maxZ then return end
  local k = eyes.keyOf(x, y, z)
  forget(k)
  local v, bit = eyes.get(map, x, z), 2 ^ r
  if v then
    if floor(v / bit) % 2 == 1 then eyes.set(map, x, z, v - bit) end
    return
  end
  -- a column nobody has seen yet: it is known as soon as all its rows are free
  map.part[k] = true
  for i = 0, map.rows - 1 do
    if floor(map.need / 2 ^ i) % 2 == 1 and not map.part[eyes.keyOf(x, map.y0 + i, z)] then return end
  end
  for i = 0, map.rows - 1 do map.part[eyes.keyOf(x, map.y0 + i, z)] = nil end
  eyes.set(map, x, z, 0)
end

local function giveUp(x, y, z, why)
  local k = eyes.keyOf(x, y, z)
  if state(x, y, z) == BLOCK and why ~= "bedrock" and why ~= "hard" and why ~= "deep" and later then later[#later + 1] = { x, y, z, map.kind[k] } end
  M.free(x, y, z)
  map.skip[k] = why
end

-- What could not be reached or taken gets a second chance when the rest of the layer is gone: by then there are filler
-- blocks on board and other ways to get there. true = there is something to try
local function secondChance()
  local list = later
  later = nil
  for i = 1, #list do
    local x, y, z = list[i][1], list[i][2], list[i][3]
    local k = eyes.keyOf(x, y, z)
    local v = eyes.get(map, x, z)
    local r = y - map.y0
    if v and r >= 0 and r < map.rows and floor(v / 2 ^ r) % 2 == 0 then
      eyes.set(map, x, z, v + 2 ^ r)
      map.skip[k], tries[k], map.kind[k] = nil, nil, list[i][4]
    end
  end
  noStart = {}
  return #list > 0
end

local function kindAt(k)
  local kind = map.kind[k]
  if kind then return kind end
  kind = tools.getCurrentType()
  return kind == "soft" and kind or "stone"
end

-- Does the tool for one kind also take the other one?
local function same(a, b) return a == b or (tools.isUniversal() and (a == "soft" or a == "stone") and (b == "soft" or b == "stone")) end

-- A swing did not take this block although its kind should have come along: it is of the other kind, or of none
local function doubt(k)
  if map.fixed[k] and not canLook then -- blind, and neither kind came in: it is empty
    M.free(k % 512 - 256, floor(k / 262144) - 512, floor(k / 512) % 512 - 256)
    return
  end
  map.fixed[k] = (not map.fixed[k] or claims[k]) and (kindAt(k) == "soft" and "stone" or "soft") or "none"
  claims[k] = nil
  map.kind[k], map.near[k], map.sure[k] = map.fixed[k], nil, nil
end

-- fn(x, y, z) for the 9 blocks around (x, y, z) that a swing along this axis hits: "y" = up/down, else a direction;
-- "one" = only the middle
local function plane(x, y, z, axis, fn)
  if axis == "one" then return fn(x, y, z) end
  for i = -1, 1 do
    for j = -1, 1 do
      if axis == "y" then fn(x + i, y, z + j) elseif axis % 2 == 0 then fn(x, y + i, z + j) else fn(x + i, y + j, z) end
    end
  end
end

-- The plane that a swing cuts: "y", a direction it is square to, or "one": to the east and west fast tools take only the
-- middle of soft blocks (tools.thin)
local function axisOf(d, kind, h, unsure)
  return d ~= "y" and tools.thin(d, kind, h, unsure) and "one" or d
end

-- What did this swing at the front really take? The number of items tells. nil = no idea, look
local function seenAxis(d, x, y, z, kind, h, got, own)
  local rim = tools.shifted and d % 2 ~= tools.eastWest -- Shift only because of the border: says nothing about east
  if tools.slow or tools.eastWest and d % 2 ~= tools.eastWest and not rim then return d end
  local less = (tools.eastWest or rim) and "one" or (d + 1) % 4 -- (without a compass and without Shift: lengthwise)
  local function range(axis) -- items that this plane must and may give
    local lo, hi = own, own
    plane(x, y, z, axis, function(cx, cy, cz)
      local st = state(cx, cy, cz)
      if cx == x and cy == y and cz == z or st == FREE or st == ROCK then return end
      local k = eyes.keyOf(cx, cy, cz)
      local sure, fits = st == BLOCK and map.sure[k], st ~= BLOCK or same(kind, kindAt(k))
      if sure and fits then lo = lo + 1 end
      if fits or not sure then hi = hi + 1 end
    end)
    return lo, hi
  end
  local guess, long = nil, nil
  if rim then guess = tools.atOnce(kind, h) else guess = tools.thin(d, kind, h) end
  local alo, ahi = range(d)
  local llo, lhi = range(less)
  local a, l = got >= alo and got <= ahi, got >= llo and got <= lhi
  if (rim or not tools.eastWest) and own == 1 and ahi > lhi + 1 then -- where is east? Exactly 9 or exactly 6 items tell
    if got == ahi then a, l = true, false elseif got == lhi then a, l = false, true end
  end
  if a ~= l then
    long = l
    if not rim then tools.learnCut(d, kind, h, l) end
  end
  if canLook and (long == nil and guess == nil or long ~= nil and long ~= (guess or false)) then return nil end
  if long == nil and guess == nil and ahi ~= lhi then long = got == lhi end
  if long == nil then long = guess end
  return long and less or d
end

local function assumeSolid() return not canLook or (calm >= 2 and full >= SOLID) end

-------------------------------------------------------------------------------
-- Looking

-- A box along direction d: slices from..from+6 seen from the robot, as wide as the lane
local function lookAlong(d, from)
  if not canLook then return false end
  local w = plan.aoe == 3 and 1 or 0
  local n = min(16, floor(64 / ((2 * w + 1) * map.rows)))
  local p, b = nav.pos, map.b
  local ax, az = p.x + DX[d] * from, p.z + DZ[d] * from
  local bx, bz = ax + DX[d] * (n - 1), az + DZ[d] * (n - 1)
  local wx, wz = abs(DZ[d]) * w, abs(DX[d]) * w
  local x0, x1 = max(b.minX, min(ax, bx) - wx), min(b.maxX, max(ax, bx) + wx)
  local z0, z1 = max(b.minZ, min(az, bz) - wz), min(b.maxZ, max(az, bz) + wz)
  if x0 > x1 or z0 > z1 then return false end
  local seen = eyes.look(map, x0, x1, z0, z1)
  if not seen then return false end
  -- What does it look like? One kind only: calm. Everything solid: full.
  local kind, mixed, blocks, cells = nil, false, 0, 0
  for x = x0, x1 do
    for z = z0, z1 do
      for y = map.y0, map.y0 + map.rows - 1 do
        local st = state(x, y, z)
        if st == BLOCK then
          local k = kindAt(eyes.keyOf(x, y, z))
          blocks = blocks + 1
          if kind and not same(kind, k) then mixed = true end
          kind = k
        end
        if st == BLOCK or st == FREE and floor(map.dug / 2 ^ (y - map.y0)) % 2 == 0 then cells = cells + 1 end
      end
    end
  end
  calm = mixed and 0 or max(calm, 2)
  if blocks < cells * 0.9 then full = 0 end
  return true
end

-------------------------------------------------------------------------------
-- One swing, and what it says about the blocks behind it

-- side = sides.front/up/down. single = take only the centre block. Returns
--   "ok" (the map is right again) | "look" (something unexpected) | "rock" | "wait" (an animal) | "edge" (single impossible)
-- filler = hardness of the block the robot has just put there itself
local function hit(side, single, filler)
  local p = nav.pos
  local axis = side == sides.front and nav.dir or "y"
  local x, y, z = p.x, p.y, p.z
  if axis == "y" then y = y + (side == sides.up and 1 or -1) else x, z = x + DX[axis], z + DZ[axis] end
  local k = eyes.keyOf(x, y, z)
  local kind = map.kind[k]
  local before = not canLook and tools.counts() or nil
  local r, got, suited, h = tools.strike(side, filler or map.near[k], filler or map.sure[k], single)
  if r == "edge" then -- not possible, but now it is known what this is
    if type(got) == "string" and got ~= kind and kind ~= "tough" and not map.fixed[k] then
      map.kind[k], map.fixed[k], claims[k], r = got, got, true, "ok"
    end
    return r
  end
  if filler and r == "dug" then got = max(0, got - 1) end
  items = got or 0
  if r == "entity" then return "wait" end
  if r == "bedrock" or r == "hard" then giveUp(x, y, z, r); calm = 0; return "rock" end
  if r == "air" then
    M.free(x, y, z)
    calm, full = 0, 0
    if not canLook then plane(x, y, z, axis, function(cx, cy, cz) if side ~= sides.front then M.free(cx, cy, cz) end end) end
    return "look"
  end
  nav.blocksDug = nav.blocksDug + max(filler and 0 or 1, min(9, got))
  single = single or tools.single -- (at the rim of the task: only the middle)
  if single or suited == false or tools.getCurrentAoe() ~= 3 then
    M.free(x, y, z)
    if before and got <= 2 then tools.adapt(before, suited == false) end
    if single or tools.getCurrentAoe() ~= 3 or kind == "none" or kind == "wood" then return "ok" end
    calm = 0
    return "look"
  end
  if tools.vague and canLook then M.free(x, y, z); return "look" end -- ore that gives several items: the number proves nothing
  -- 3x3: everything of the same kind is gone, if as many items came in
  if not kind or got > 1 then kind = tools.getCurrentType() end
  local fast = tools.atOnce(kind, filler or h)
  if fast ~= nil then swings, quick = swings + 1, quick + (fast and 1 or 0) end
  if side == sides.front then
    if not filler then tools.proveEast(axis, got) end
    axis = seenAxis(axis, x, y, z, kind, filler or h, got, filler and 0 or 1)
    if not axis then M.free(x, y, z); calm, full = 0, 0; return "look" end
  end
  if got > 9 and canLook then M.free(x, y, z); return "look" end -- things from the ground came in too
  local gone, unseen, other, more, sure = {}, 0, 0, 0, true -- more = blocks of other layers (or outside) may come in too
  plane(x, y, z, axis, function(cx, cy, cz)
    local st, middle = state(cx, cy, cz), cx == x and cy == y and cz == z -- (the middle came in for certain)
    if st == BLOCK and not middle and map.sure[eyes.keyOf(cx, cy, cz)] ~= true then sure = false end
    if st == BLOCK and not middle and not same(kind, kindAt(eyes.keyOf(cx, cy, cz))) then other = other + 1
    elseif st == BLOCK or st == UNSEEN then
      gone[#gone + 1] = { cx, cy, cz }
      if st == UNSEEN then unseen = unseen + 1 end
    elseif st ~= FREE and st ~= ROCK then more = more + 1 end
  end)
  local right = got >= #gone + more and (got == #gone or more > 0 or unseen == 0)
  if other > 0 and got >= #gone + other and more == 0 then -- more than expected: it was all of one kind
    right, other = true, 0
    plane(x, y, z, axis, function(cx, cy, cz) local st = state(cx, cy, cz); if st == BLOCK then gone[#gone + 1] = { cx, cy, cz } end end)
  end
  if other > 0 and not sure then right = false end -- (the number may be right by chance)
  if not right and (canLook or filler and got == 0) then
    M.free(x, y, z)
    calm, full = 0, 0
    if got > (filler and 0 or 1) or canLook and unseen > 0 then return "look" end
    if not filler and not suited then return h and "ok" or "look" end -- the tool did not suit the middle: that says nothing about the others
    for i = 1, #gone do -- only the middle came in: what was expected with it is something else
      if state(gone[i][1], gone[i][2], gone[i][3]) ~= FREE then doubt(eyes.keyOf(gone[i][1], gone[i][2], gone[i][3])) end
    end
    return "ok"
  end
  if right and (got ~= #gone or more > 0 or other > 0) then shaky = true end
  if right then for i = 1, #gone do M.free(gone[i][1], gone[i][2], gone[i][3]) end end
  M.free(x, y, z)
  if before and got <= 2 then tools.adapt(before, false) end
  if other == 0 then calm = calm + 1 else calm = 0 end
  if axis == "one" then -- (says nothing about the rest)
  elseif other == 0 and #gone >= 6 and got >= #gone then full = full + 1 else full = max(0, full - 1) end
  return right and "ok" or "look"
end

-------------------------------------------------------------------------------
-- Moving through known ground

local function dirTo(dx, dz) return dx == 1 and 0 or dz == 1 and 1 or dx == -1 and 2 or 3 end

-- One step to the neighbour cell (x, y, z)
local function stepTo(x, y, z)
  local p = nav.pos
  if y == p.y then nav.face(dirTo(x - p.x, z - p.z)) end
  local _, sure = open(x, y, z)
  local ok, err = nav.step(y > p.y and sides.up or y < p.y and sides.down or sides.front, sure)
  if not ok and err ~= "hover_limit" and err ~= "energy" then above[eyes.keyOf(x, y, z)] = true end
  return ok
end

-- Search a way through cells that are known to be free, for example out of a pocket under bedrock, and walk it.
-- Without x and z any cell at height y will do. Small on purpose (RAM): it looks at 150 cells at most.
local function follow(x, y, z)
  local start = eyes.keyOf(nav.pos.x, nav.pos.y, nav.pos.z)
  local K, G, F, P, seen, n = { start }, { 0 }, { 0 }, { 0 }, { [start] = true }, 1
  for _ = 1, 150 do
    local at, best = nil, math.huge
    for i = 1, n do if F[i] and F[i] < best then at, best = i, F[i] end end
    if not at then return false end
    F[at] = false
    local k = K[at]
    local cx, cy, cz = k % 512 - 256, floor(k / 262144) - 512, floor(k / 512) % 512 - 256
    if cy == y and (not x or cx == x and cz == z) then
      local way = {}
      while at > 1 do way[#way + 1] = K[at]; at = P[at] end
      for i = #way, 1, -1 do
        k = way[i]
        if not stepTo(k % 512 - 256, floor(k / 262144) - 512, floor(k / 512) % 512 - 256) then return false end
      end
      return true
    end
    for d = 0, 5 do
      local nx, ny, nz = cx + (DX[d] or 0), cy + (d == 4 and 1 or d == 5 and -1 or 0), cz + (DZ[d] or 0)
      local nk = eyes.keyOf(nx, ny, nz)
      if not seen[nk] and open(nx, ny, nz) then
        n = n + 1
        seen[nk], K[n], P[n], G[n] = true, nk, at, G[at] + 1
        F[n] = G[n] + 1.2 * (abs(ny - y) + (x and abs(nx - x) + abs(nz - z) or 0))
      end
    end
  end
  return false
end

local ORDERS = { { "y", "x", "z" }, { "y", "z", "x" }, { "x", "z", "y" }, { "z", "x", "y" }, { "x", "y", "z" }, { "z", "y", "x" } }

-- Straight there if one of the simple ways is free, else let the navigation find or dig a way
local function walk(x, y, z, only) -- only = give up instead of digging a way
  local p, t = nav.pos, { x = x, y = y, z = z }
  if p.x == x and p.y == y and p.z == z then return true end
  local best, turns = nil, 99
  for i = 1, #ORDERS do
    local c, ok, n, dir = { x = p.x, y = p.y, z = p.z }, true, 0, nav.dir
    for _, a in ipairs(ORDERS[i]) do
      local s = t[a] > c[a] and 1 or -1
      if a ~= "y" and t[a] ~= c[a] then
        local d = a == "x" and (s == 1 and 0 or 2) or a == "z" and (s == 1 and 1 or 3)
        if d ~= dir then n = n + ((d - dir) % 4 == 2 and 2 or 1); dir = d end
      end
      while ok and c[a] ~= t[a] do
        c[a] = c[a] + s
        if not open(c.x, c.y, c.z) then ok = false end
      end
    end
    if ok and n < turns then best, turns = ORDERS[i], n end
  end
  if best then
    for _, a in ipairs(best) do
      while p[a] ~= t[a] do
        local s = t[a] > p[a] and 1 or -1
        if not stepTo(a == "x" and p.x + s or p.x, a == "y" and p.y + s or p.y, a == "z" and p.z + s or p.z) then return follow(x, y, z) or not only and nav.goTo(x, y, z) end
      end
    end
    return true
  end
  return follow(x, y, z) or not only and nav.goTo(x, y, z)
end

local function go(x, y, z, wet) -- a few blocks are not worth breaking something outside the task on the way. wet = see avoid
  nav.strict = not M.wider
  local ok = false
  if wet then
    avoid = function(a, b, c) return (a ~= x or b ~= y or c ~= z) and wet(a, b, c) end
    ok = walk(x, y, z, true)
    avoid = nil
  end
  ok = ok or walk(x, y, z)
  nav.strict = false
  return ok
end

-------------------------------------------------------------------------------
-- Blocks that the swing along the lane did not take

-- A filler block that brings out the blocks of this kind (a Fluxbore takes everything: any filler will do)
local function fillerFor(kind)
  local slot, h = loot.filler(kind)
  if not slot and tools.isUniversal() then slot, h = loot.filler(kind == "soft" and "stone" or "soft") end
  return slot, h
end

-- Would this 3x3 take the chest or the charger at the dock along?
local function atDock(x, y, z, axis)
  for _, c in ipairs(ctx.kept or {}) do
    local dx, dy, dz = abs(c[1] - x), abs(c[2] - y), abs(c[3] - z)
    if dx < 2 and dy < 2 and dz < 2 and (axis == "y" and dy or axis ~= "y" and (axis % 2 == 0 and dx or dz)) == 0 then return true end
  end
  return false
end

-- Does a 3x3 swing at the front stay inside the task?
local function fits(d)
  if atDock(nav.pos.x + DX[d], nav.pos.y, nav.pos.z + DZ[d], d) then return false end
  if M.wider then return true end
  local ok = true
  plane(nav.pos.x + DX[d], nav.pos.y, nav.pos.z + DZ[d], d, function(cx, cy, cz) local s = state(cx, cy, cz); if s == OUT or s == ABOVE then ok = false end end)
  return ok
end

-- Put a filler block of this kind there and hit it: the 3x3 around it is taken without a step.
-- Returns what hit() says, or nil when that is not possible here.
local function patch(side, kind)
  if tools.aoeFor(kind) ~= 3 then return nil end
  local slot, h = fillerFor(kind)
  if not slot or side == sides.front and (not fits(nav.dir) or not tools.eastWest and tools.thin(nav.dir, kind, h) ~= false) then return nil end
  if side ~= sides.front then nav.arrived() end
  local placed = tools.place(side, slot)
  loot.used(slot, placed)
  if not placed then return nil end
  local p = nav.pos
  local x, y, z = p.x, p.y, p.z
  if side == sides.front then x, z = x + DX[nav.dir], z + DZ[nav.dir] else y = y + (side == sides.up and 1 or -1) end
  map.kind[eyes.keyOf(x, y, z)] = kind
  return hit(side, false, h)
end

local ADJ = { -- where the robot stands to hit a block, the side it swings to, and the direction it has to face
  { 0, -1, 0, sides.up, "y" }, { 0, 1, 0, sides.down, "y" },
  { -1, 0, 0, sides.front, 0 }, { 1, 0, 0, sides.front, 2 }, { 0, 0, -1, sides.front, 1 }, { 0, 0, 1, sides.front, 3 },
}

local function clamp(v, lo, hi) return max(lo, min(hi, v)) end

-- Blocks of this kind that a swing at (x, y, z) takes. h = hardness of what is or will be in the middle
local function count(x, y, z, axis, kind, h)
  local n = 0
  axis = axisOf(axis, kind, h or map.near[eyes.keyOf(x, y, z)])
  plane(x, y, z, axis, function(cx, cy, cz)
    local st = state(cx, cy, cz)
    if st == UNSEEN or st == BLOCK and same(kind, kindAt(eyes.keyOf(cx, cy, cz))) then n = n + 1 end
  end)
  return n
end

-- Take all blocks that collect() lists ({ x, y, z } each), always with the cheapest swing per block: way there (and the
-- way back to the anchor, if there is one) + turn + tool change, divided by the blocks it takes. The middle of the 3x3
-- always lies inside the task, so nothing outside is ever hit; is it empty, a filler block goes there.
-- limit = do not pay more than this per block (many blocks are worth a longer way). Returns "ok", what is left | a stop code
local function takeAll(collect, anchor, limit)
  local b, noFill, noStand = map.b, {}, {}
  local lonely = false -- no 3x3 swing gets the rest: one by one
  local lost = 0       -- places in a row that could not be reached
  local wide = b.maxX - b.minX >= 2 and b.maxZ - b.minZ >= 2 and (layer.peel or layer.taskYMax - layer.taskYMin >= 2)
  for _ = 1, 400 do
    local cells, p = collect(), nav.pos
    if #cells == 0 then break end
    local best, bc, ba, bk, bMode = limit and limit * max(1, #cells / 8) or math.huge, nil, nil, nil, nil
    local home = anchor and abs(p.x - anchor.x) + abs(p.y - anchor.y) + abs(p.z - anchor.z) or 0
    local fillers = {}
    local function canFill(kind)
      if fillers[kind] == nil then
        local slot, h = fillerFor(kind)
        fillers[kind] = slot and h or false
      end
      return fillers[kind]
    end
    local function try(c, kind, a, x, y, z, mode, hits) -- (x, y, z) = what is hit
      local sx, sy, sz = x + a[1], y + a[2], z + a[3]
      local way = abs(sx - p.x) + abs(sy - p.y) + abs(sz - p.z)
      local cost = way * MOVE + SWING + (mode == "fill" and PLACE or mode == "single" and 8 or 0)
      if anchor then cost = cost + (abs(sx - anchor.x) + abs(sy - anchor.y) + abs(sz - anchor.z) - home) * MOVE end
      if cost / 9 >= best or way > 0 and (not open(sx, sy, sz) or noStand[eyes.keyOf(sx, sy, sz)]) then return end
      if a[5] ~= "y" then
        local t = (a[5] - nav.dir) % 4
        cost = cost + (t == 0 and 0 or t == 2 and 2 or 1) * TURN + (anchor and t ~= 0 and TURN or 0)
      end
      if not tools.breaks(kind) and (kind == "soft" or kind == "stone") then cost = cost + SWAP end
      hits = hits or count(x, y, z, a[5], kind, mode == "fill" and canFill(kind) or nil)
      if hits > 0 and cost / hits < best then best, bc, ba, bk, bMode = cost / hits, { x, y, z, c }, a, kind, mode end
    end
    local function spans(a) -- does the 3x3 reach further in x, z, y than its middle?
      if a[5] == "y" then return true, true, false end
      return a[5] % 2 == 1, a[5] % 2 == 0, true
    end
    local function inside(x, y, z, a) -- the 3x3 around it stays in the task
      local sx, sz, sy = spans(a)
      return not atDock(x, y, z, a[5]) and (not sx or x > b.minX and x < b.maxX) and (not sz or z > b.minZ and z < b.maxZ) and (not sy or y > layer.taskYMin and y < layer.taskYMax)
    end
    local kinds = {}
    for i = 1, #cells do
      local c = cells[i]
      local kind = kindAt(eyes.keyOf(c[1], c[2], c[3]))
      local aoe = tools.aoeFor(kind) -- 3 | 1 | 0 = a 3x3 swing is not allowed here
      if aoe == 3 and not (wide and plan.aoe == 3) then aoe = 0 end
      if aoe == 3 then kinds[kind] = kinds[kind] or c end
      for j = 1, 6 do
        local a = ADJ[j]
        if aoe == 1 then -- leaves, logs, very hard blocks: hit directly. At the rim the block is identified first
          local x, y, z = c[1], c[2], c[3]
          if M.wider or inside(x, y, z, a) then try(c, kind, a, x, y, z, "hit", kind == "tough" and 1 + count(x, y, z, a[5], "stone") or 1)
          elseif kind ~= "tough" or tools.canSingle("stone") then try(c, kind, a, x, y, z, "single", 1) end
        elseif layer.peel and a[5] ~= "y" and aoe == 3 then -- (a swing at a wall would cut the floor)
        elseif aoe ~= 3 then
          if M.wider then try(c, kind, a, c[1], c[2], c[3], "hit")
          elseif tools.canSingle(kind) then try(c, kind, a, c[1], c[2], c[3], "single", 1) end
        else
          local x, y, z = c[1], c[2], c[3]
          local k = eyes.keyOf(x, y, z)
          local sx, sz, sy = spans(a)
          if sx then x = clamp(x, b.minX + 1, b.maxX - 1) end
          if sy and not layer.peel then y = clamp(y, layer.taskYMin + 1, layer.taskYMax - 1) end
          if sz then z = clamp(z, b.minZ + 1, b.maxZ - 1) end
          local st = state(x, y, z)
          local k2 = eyes.keyOf(x, y, z)
          if (st == BLOCK or st == UNSEEN) and same(kind, kindAt(k2)) then
            if M.wider or k2 == k or inside(x, y, z, a) then try(c, kind, a, x, y, z, "hit") end
          elseif st == FREE and canFill(kind) and not noFill[eyes.keyOf(x, y, z)] and inside(x, y, z, a) then try(c, kind, a, x, y, z, "fill")
          end
          if lonely and (tools.canSingle(kind) or not map.sure[eyes.keyOf(c[1], c[2], c[3])]) then try(c, kind, a, c[1], c[2], c[3], "single", 1) end
        end
      end
    end
    if layer.peel then kinds = {} end
    for kind, c in pairs(kinds) do -- a filler block right next to the robot
      for j = 1, 6 do
        local a = ADJ[j]
        local x, y, z = p.x - a[1], p.y - a[2], p.z - a[3]
        if state(x, y, z) == FREE and not noFill[eyes.keyOf(x, y, z)] and canFill(kind) and inside(x, y, z, a) then try(c, kind, a, x, y, z, "fill") end
      end
    end
    if not bc then
      if lonely then break end
      lonely = true
    else
    lonely = false
    local c = bc[4]
    local k = eyes.keyOf(c[1], c[2], c[3])
    tries[k] = (tries[k] or 0) + 1
    if tries[k] > 6 then giveUp(c[1], c[2], c[3], "tries")
    elseif not go(bc[1] + ba[1], bc[2] + ba[2], bc[3] + ba[3]) then -- no way there: hit it from another side
      noStand[eyes.keyOf(bc[1] + ba[1], bc[2] + ba[2], bc[3] + ba[3])] = true
      tries[k] = tries[k] - 1
      lost = lost + 1
      local st = house()
      if st ~= "ok" then return st end
      if lost >= LOST then break end
    else
      if ba[5] ~= "y" then nav.face(ba[5]) end
      lost = 0
      local r
      if bMode == "fill" then
        r = patch(ba[4], bk)
        if not r then noFill[eyes.keyOf(bc[1], bc[2], bc[3])] = true end
      else r = hit(ba[4], bMode == "single") end
      if r == "wait" then os.sleep(0.3)
      elseif r == "edge" then giveUp(c[1], c[2], c[3], "edge")
      elseif r == "look" and canLook then lookAlong(nav.dir, -2) end
      local st = house()
      if st ~= "ok" then return st end
    end
    end
  end
  -- nobody can get at these from here
  local rest = collect()
  if anchor and (nav.pos.x ~= anchor.x or nav.pos.y ~= anchor.y or nav.pos.z ~= anchor.z) then go(anchor.x, anchor.y, anchor.z) end
  return "ok", rest
end

-- Blocks left in the slices from..to of the lane, counted along direction d from the place p
local function around(p, d, from, to)
  local out, w = {}, plan.aoe == 3 and 1 or 0
  for i = from, to do
    for c = -w, w do
      local x, z = p.x + DX[d] * i + abs(DZ[d]) * c, p.z + DZ[d] * i + abs(DX[d]) * c
      for y = map.y0, map.y0 + map.rows - 1 do
        local st = state(x, y, z)
        if st == BLOCK or st == UNSEEN then out[#out + 1] = { x, y, z, st } end
      end
    end
  end
  return out
end

-- Clean up around the robot. An up, down or side swing covers three slices, so it waits until the last moment: when
-- there is something left in the slice behind, or when the run ends here.
local function tidy(d, last)
  local r = plan.aoe == 3 and 1 or 0
  local p = nav.getPose()
  local left = around(p, d, -r, last and r or -r)
  if #left == 0 then return "ok" end
  if canLook and not assumeSolid() then
    for i = 1, #left do if left[i][4] == UNSEEN then lookAlong(d, -r); break end end
  end
  local st, rest = takeAll(function() return around(p, d, -r, r) end, p, not canLook and 30 or nil) -- blind: only what is close
  if st == "ok" and not canLook and rest then
    for i = 1, #rest do M.free(rest[i][1], rest[i][2], rest[i][3]) end -- blind: that was all the robot can do
  end
  return st
end

-------------------------------------------------------------------------------
-- Digging along a line

-- After the swing: blocks of the other kind in the slice ahead. If an up or down swing from the lane will take them later
-- together with those of the next slices, they can wait; otherwise a filler block goes into the middle.
local function rest(d)
  local x, y, z = nav.pos.x + DX[d], nav.pos.y, nav.pos.z + DZ[d]
  for _, kind in ipairs({ "stone", "soft" }) do
    local _, h = fillerFor(kind)
    if h and tools.thin(d, kind, h) then goto next end -- it would bring out nothing: tidy() finds a better swing
    local row = { [-1] = 0, [0] = 0, [1] = 0 }
    plane(x, y, z, d, function(cx, cy, cz)
      if state(cx, cy, cz) == BLOCK and same(kindAt(eyes.keyOf(cx, cy, cz)), kind) then row[cy - y] = row[cy - y] + 1 end
    end)
    local function waits(r) return row[r] == 0 or state(x, y + r, z) == BLOCK and same(kindAt(eyes.keyOf(x, y + r, z)), kind) end
    if (row[0] > 0 or not waits(1) or not waits(-1)) and patch(sides.front, kind) == "look" then lookAlong(d, 1) end
    ::next::
  end
end

-- No scanner: too few items came in, so something is left. Whatever it is, one filler block of each kind gets it.
local function restBlind(d)
  local x, y, z = nav.pos.x + DX[d], nav.pos.y, nav.pos.z + DZ[d]
  local function open()
    local n = 0
    plane(x, y, z, d, function(cx, cy, cz) if state(cx, cy, cz) == UNSEEN then n = n + 1 end end)
    return n
  end
  local first, single, all = tools.getCurrentType() == "soft" and "soft" or "stone", items <= 1, true
  for _, kind in ipairs({ first == "soft" and "stone" or "soft", first }) do
    if open() > 0 and (kind ~= first or single) and not patch(sides.front, kind) then
      if fillerFor(kind) then all = true; break end -- it does not stick: there is nothing around, this is a cave
      all = false
    end
  end
  if all then plane(x, y, z, d, function(cx, cy, cz) M.free(cx, cy, cz) end) end
end

-- Open the slice in front of the robot. Returns "ok" | "rock"
local function cut(d)
  if layer.peel then return "ok" end -- flying one row above the blocks: tidy() digs straight down
  local x, y, z = nav.pos.x + DX[d], nav.pos.y, nav.pos.z + DZ[d]
  local k, edge = eyes.keyOf(x, y, z), plan.aoe ~= 3
  for _ = 1, 4 do
    if canLook and not assumeSolid() then
      local unseen = false
      plane(x, y, z, d, function(cx, cy, cz) if state(cx, cy, cz) == UNSEEN then unseen = true end end)
      if unseen then lookAlong(d, 1) end
    end
    local st = state(x, y, z)
    if st == ROCK then return "rock" end
    if st ~= BLOCK and st ~= UNSEEN then break end
    edge = plan.aoe ~= 3 or not fits(d)
    local r = hit(sides.front, edge and not M.wider)
    if r == "edge" then giveUp(x, y, z, r); return "rock" end -- no tool on board that takes just this one
    if r == "rock" or edge and r == "ok" then return r end
    if r == "ok" then break end
    if r == "wait" then os.sleep(0.3) elseif canLook then lookAlong(d, 1) else restBlind(d); return "ok" end
  end
  if canLook and not edge then rest(d) end
  return "ok"
end

-- Is there work in the next slices of this lane?
local function moreAhead(d)
  for try = 1, 2 do
    local unseen = nil
    for i = 1, GAP + 1 do
      for _, c in ipairs(around(nav.pos, d, i, i)) do
        if c[4] == BLOCK or assumeSolid() then return true end
        unseen = unseen or i
      end
    end
    if not unseen or try == 2 or not lookAlong(d, unseen) then return unseen ~= nil end
  end
end

-- Trust, but verify: one scan over the slices just dug (they are 0..6 behind the robot). Whatever the item count got wrong
-- and whatever fell in since then is on the map again, while the robot is still next to it.
-- As many items as blocks are proof enough, so in solid ground it is done only at the ends of the lanes; `shaky` = something
-- was crossed off without that proof. Once a check has found something, the next ones are done in any case.
M.missed = 0
local shaky, alert = false, 0
local function lookBack(d, last)
  if not canLook or layer.peel or not (last or shaky or alert > 0) then return end
  shaky, alert = false, max(0, alert - 1)
  local p, b, w, old = nav.pos, map.b, plan.aoe == 3 and 1 or 0, {}
  local n = min(16, floor(64 / ((2 * w + 1) * map.rows))) - 1
  local wx, wz = abs(DZ[d]) * w, abs(DX[d]) * w
  local x0, x1 = max(b.minX, min(p.x, p.x - DX[d] * n) - wx), min(b.maxX, max(p.x, p.x - DX[d] * n) + wx)
  local z0, z1 = max(b.minZ, min(p.z, p.z - DZ[d] * n) - wz), min(b.maxZ, max(p.z, p.z - DZ[d] * n) + wz)
  if x0 > x1 or z0 > z1 then return end
  for x = x0, x1 do for z = z0, z1 do old[#old + 1] = eyes.get(map, x, z) or 8 end end
  if not eyes.look(map, x0, x1, z0, z1) then return end
  local i, found = 0, 0
  for x = x0, x1 do for z = z0, z1 do
    i = i + 1
    local v = eyes.get(map, x, z)
    if old[i] < 8 and v > old[i] then found = found + map.pop[v] - map.pop[old[i]] end
  end end
  if found > 0 then M.missed = M.missed + found; calm, full, alert = 0, 0, 12 end
end

-- Dig and walk `steps` cells in direction d; lane = go on until the lane is empty ahead.
-- Returns "done" | "rock" | "hover" | "blocked" | "moved" (somewhere else after a trip home) or a stop code.
local function bore(d, steps, lane)
  local n, stuck, checked = 0, 0, 0
  while true do
    nav.face(d)
    if not canLook and compass > 0 and nav.hasGeolyzer() and state(nav.pos.x + DX[d], nav.pos.y, nav.pos.z + DZ[d]) == UNSEEN then
      compass = compass - 1 -- one wall ahead and nothing around: now the scanner can find out where front is
      if nav.calibrateCompass() then return "again" end
    end
    local r = cut(d)
    local last = n >= steps or r ~= "ok" or map.fresh or lane and not moreAhead(d)
    if n - checked >= 6 or last and n > checked then lookBack(d, last); checked = n end
    local st = tidy(d, last)
    if st ~= "ok" then return st end
    if r == "rock" and n < steps then return "rock" end
    if last then return "done" end
    nav.face(d)
    local x, z = nav.pos.x + DX[d], nav.pos.z + DZ[d]
    if lane and state(x, nav.pos.y, z) == OUT then return "done" end
    local ok, err = nav.step(sides.front, state(x, nav.pos.y, z) == FREE)
    if ok then
      n = n + 1
      st = house()
      if st ~= "ok" then return st end
      if nav.pos.x ~= x or nav.pos.z ~= z or nav.pos.y ~= layer.walkY then return "moved" end
    elseif err == "hover_limit" then
      if canLook or not lane then return "hover" end -- (with a scanner nextRun() knows what is on the other side)
      local b, p = map.b, nav.getPose()
      local far = d == 0 and b.maxX - p.x or d == 2 and p.x - b.minX or d == 1 and b.maxZ - p.z or p.z - b.minZ
      local over = nav.cross(d, layer.walkY, far)
      local gone = abs(nav.pos.x - p.x) + abs(nav.pos.z - p.z)
      for _, c in ipairs(around(p, d, 1, gone)) do M.free(c[1], c[2], c[3]) end
      if not over then return "hover" end
      st = house()
      if st ~= "ok" then return st end
    else
      stuck = stuck + 1
      if err == "bedrock" or err == "hard" then giveUp(x, nav.pos.y, z, err); return "rock" end
      if stuck > 3 then return "blocked" end
      if canLook then lookAlong(d, 1) else os.sleep(0.5) end
    end
  end
end

-- Down (or up) into the layer, 3x3 blocks at a time. Returns "ok" | "rock" | "hover" | "blocked"
local function plunge()
  local dirty, dirtyKind = nil, nil -- row of the shaft where something was left for want of a filler block
  for _ = 1, 150 do
    local p = nav.pos
    if dirty == p.y + 1 and patch(sides.up, dirtyKind) then dirty = nil end
    if p.y == layer.walkY then return "ok" end
    local s = p.y > layer.walkY and -1 or 1
    local side = s == 1 and sides.up or sides.down
    local st = state(p.x, p.y + s, p.z)
    if (st == UNSEEN or st == BLOCK) and canLook and not assumeSolid() and not map.near[eyes.keyOf(p.x, p.y + s, p.z)] then
      local w = plan.aoe == 3 and 1 or 0
      eyes.look(map, max(map.b.minX, p.x - w), min(map.b.maxX, p.x + w), max(map.b.minZ, p.z - w), min(map.b.maxZ, p.z + w))
      st = state(p.x, p.y + s, p.z)
    end
    if st == ROCK then return "rock" end
    if st == ABOVE and s < 0 and p.y <= 0 and plan.aoe == 3 and tools.detectDown() then -- the shaft from the dock down: 3x3, clean, so that it is the way back too
      local k = eyes.keyOf(p.x, p.y - 1, p.z)
      if nav.hasGeolyzer() then map.near[k], map.sure[k] = 1, false end -- (have it identified)
      if hit(side) == "rock" then return "rock" end
      if items < 9 then
        local kind = tools.getCurrentType() == "soft" and "stone" or "soft"
        if not patch(side, kind) then dirty, dirtyKind = p.y - 1, kind end
      end
      st = FREE
    end
    if st == BLOCK or st == UNSEEN then
      local r = hit(side, plan.aoe ~= 3 and not M.wider)
      if r == "edge" then giveUp(p.x, p.y + s, p.z, r); return "rock"
      elseif r == "rock" then return r
      elseif r == "look" and canLook then lookAlong(nav.dir, -1) end
    else
      local ok, err = nav.step(side, st == FREE and p.y > (layer.taskYMax or 0) == false)
      if err == "bedrock" or err == "hard" then giveUp(p.x, p.y + s, p.z, err); return "rock" end
      if not ok then return err == "hover_limit" and "hover" or "blocked" end
    end
  end
  return "blocked"
end

local function bedrockSeen()
  for _, why in pairs(map.skip) do if why == "bedrock" or why == "rock" or why == "hard" and not canLook then return true end end
end

-- Bedrock in the walking row: the robot walks one row higher for the rest of the layer, which is the last one then
local function lift(rows)
  if not quarry or rows < 1 or rows > 2 then return false end
  local L = {}
  for k, v in pairs(layer) do L[k] = v end
  L.walkY, L.yMin, L.yMax, L.workMin = layer.walkY + rows, layer.yMin + rows, layer.yMax + rows, layer.yMin + rows
  layer, final = L, true
  eyes.lift(map, rows)
  nav.setZone(plan.bounds, L, quarry, up)
  return true
end

-- Walk to the cell (x, z) of this layer, digging where the way is not free. Returns "ok" or why not
local function travel(x, z)
  local p = nav.pos
  if p.y < layer.walkY and not up and (follow(x, layer.walkY, z) or follow(nil, layer.walkY)) and p.x == x and p.z == z then return "ok" end
  if p.y ~= layer.walkY then
    local ok, err = nav.goToWork(x, z, plan, layer, ctx)
    if not ok and p.y <= layer.walkY then return err or "blocked" end
    local r = plunge()
    if r == "rock" and quarry and bedrockSeen() then
      if not lift(p.y - layer.walkY) then return p.y > layer.walkY and "bottom" or "rock" end
    elseif r ~= "ok" then return r end
  end
  local function leg(axis, from) -- blocks on the way along one axis
    local n, s, t = 0, 0, axis == "x" and x or z
    local c = { x = from.x, z = from.z }
    s = t > c[axis] and 1 or -1
    while c[axis] ~= t do
      c[axis] = c[axis] + s
      if state(c.x, layer.walkY, c.z) ~= FREE then n = n + 1 end
    end
    return n
  end
  local first = plan.axis
  local other = first == "x" and "z" or "x"
  local function price(a, b)
    local mid = { x = a == "x" and x or p.x, z = a == "z" and z or p.z }
    return leg(a, p) + leg(b, mid)
  end
  if price(other, first) < price(first, other) then first, other = other, first end
  for try = 1, 2 do
    local r = "done"
    for _, a in ipairs({ first, other }) do
      local t = a == "x" and x or z
      if r == "done" and p[a] ~= t then
        if leg(a, p) == 0 then
          local ok, err = nav.moveToXZ(a == "x" and x or p.x, a == "z" and z or p.z)
          if ok and p.y ~= layer.walkY then ok, err = nav.moveToY(layer.walkY) end
          if not ok then r = err or "blocked" end
        else
          local d = a == "x" and (t > p.x and 0 or 2) or a == "z" and (t > p.z and 1 or 3)
          r = bore(d, abs(t - p[a]), false)
        end
      end
    end
    if r == "done" then return "ok" end
    if r == "moved" or ENDS[r] then return r end
    if r == "rock" and quarry and bedrockSeen() then return r end
    first, other = other, first
    if try == 2 then
      if nav.goTo(x, layer.walkY, z) then return "ok" end
      return r
    end
  end
end

-------------------------------------------------------------------------------
-- What next?

local function laneCell(L, u, c) if L.ax then return u, L.v + (c or 0) end return L.v + (c or 0), u end

-- Blocks of this layer in one slice of a lane; -1 = not seen yet
local function slice(L, u)
  local n = 0
  for c = -L.w, L.w do
    local x, z = laneCell(L, u, c)
    local v = eyes.get(map, x, z)
    if v == nil and final then -- (after lift() a column may be finished without anybody having noticed)
      v = 0
      for y = map.y0, map.y0 + map.rows - 1 do if state(x, y, z) == UNSEEN then v = nil end end
    end
    if v == nil then return -1 end
    n = n + (v > 0 and map.pop[v] or 0)
  end
  return n
end

local function cellsOf(L, a, e)
  local out = {}
  for u = a, e do
    for c = -L.w, L.w do
      local x, z = laneCell(L, u, c)
      if eyes.get(map, x, z) ~= 0 then
        for y = map.y0, map.y0 + map.rows - 1 do
          local s = state(x, y, z)
          if s == BLOCK or s == UNSEEN then out[#out + 1] = { x, y, z } end
        end
      end
    end
  end
  return out
end

-- Is a lake beside this run that has to wait? Dug now it would fill up: everything else comes first
local function beside(L, a, e)
  if not map.wait or map.through then return 0 end
  for u = a - 1, e + 1 do
    for c = -L.w - 1, L.w + 1 do
      local x, z = laneCell(L, u, c)
      if (eyes.get(map.wait, x, z) or 0) > 0 then return 5000 end
    end
  end
  return 0
end

-- The cheapest next thing from here: a run of blocks along a lane, or a place that nobody has seen yet
local function nextRun()
  local p, best, run, first = nav.pos, math.huge, nil, nil
  local solid = assumeSolid()
  local ax = plan.axis == "x"
  local pu, pv = ax and p.x or p.z, ax and p.z or p.x
  local deep = abs(p.y - layer.walkY)
  for i = 1, #lanes do
    local L = lanes[i]
    local side = abs(L.v - pv)
    local a, e, n, unseen = nil, nil, 0, false
    local open = 0
    for u = L.lo, L.hi + GAP + 1 do
      local s = u <= L.hi and slice(L, u) or 0
      if s ~= 0 then open = open + 1 end
      if s < 0 and not solid then
        local cost = (abs(u - pu) + side + deep) * MOVE + LOOK
        if cost < best then best, run = cost, { look = true, lane = L, i = i, u = u } end
        s = 0
      end
      if s ~= 0 then
        if not a then a, n, unseen = u, 0, false end
        e = u
        if s < 0 then n, unseen = n + 9, true else n = n + s end
      elseif a and u - e > GAP then
        local few, stuck = n <= (e - a + 1) * 3 and not unseen and L.w > 0, 0
        local wet = beside(L, a, e)
        if not few then
          for back = 0, 1 do
            local su = back == 0 and max(L.lo + L.w, a - 1) or min(L.hi - L.w, e + 1)
            local d = (ax and 0 or 1) + back * 2
            local x, z = laneCell(L, su)
            if state(x, layer.walkY, z) == ROCK then su = back == 0 and max(L.lo + L.w, a) or min(L.hi - L.w, e) end
            local t = (d - nav.dir) % 4
            local cost = (abs(su - pu) + side + deep) * MOVE + (t == 0 and 0 or t == 2 and 2 or 1) * TURN + i * LANE + wet
            if noStart[x .. ":" .. z .. ":" .. d] then stuck = stuck + 1
            elseif cost < best then best, run = cost, { lane = L, i = i, a = a, e = e, su = su, d = d, key = x .. ":" .. z .. ":" .. d } end
          end
        end
        if few or stuck == 2 then -- just a few blocks, or no way to either end: hit them from wherever it is possible
          local cost = (abs(max(a, min(e, pu)) - pu) + max(0, side - 1) + deep) * MOVE + i * LANE + wet
          if cost < best then best, run = cost, { few = true, lane = L, i = i, a = a, e = e } end
        end
        a = nil
      end
    end
    if open > 0 and not first then first, M.done = i, L.hi - L.lo + 1 - open end
  end
  M.lane = (first or #lanes + 1) - 1
  return run
end

-- This did not work. A run is tried from its other end next, then block by block; what is left after that stays.
local function failed(run, why)
  calm, full = 0, 0 -- a cave: from now on look before digging
  if run.key then noStart[run.key] = true; return end
  if log and not run.look then log("Lane " .. run.i .. ": " .. tostring(why)) end
  for u = run.a or run.u, run.e or run.u do
    for c = -run.lane.w, run.lane.w do
      local x, z = laneCell(run.lane, u, c)
      if run.look then if eyes.get(map, x, z) == nil then eyes.set(map, x, z, 0) end
      else
        for y = map.y0, map.y0 + map.rows - 1 do
          local s = state(x, y, z)
          if s == BLOCK or s == UNSEEN then giveUp(x, y, z, "way") end
        end
      end
    end
  end
end

-- Look at the place chosen by nextRun, from here if it is in sight. Returns "ok" or a stop code.
local function lookAt(run)
  local L, u = run.lane, run.u
  local pu = L.ax and nav.pos.x or nav.pos.z
  local n = min(16, floor(64 / ((2 * L.w + 1) * map.rows)))
  local a, e = u, u
  local s = u >= pu and 1 or -1
  while e + s >= L.lo and e + s <= L.hi and abs(e + s - u) < n and slice(L, e + s) < 0 do e = e + s end
  while abs(e - a) + 1 < n and a - s >= L.lo and a - s <= L.hi and slice(L, a - s) < 0 do a = a - s end
  if a > e then a, e = e, a end
  local x0, z0 = laneCell(L, a, -L.w)
  local x1, z1 = laneCell(L, e, L.w)
  if eyes.look(map, x0, x1, z0, z1) then return "ok" end
  -- too far away: fly closer (the cell of that lane that is 25 blocks from it, or right above it)
  local tx, tz = laneCell(L, max(L.lo + L.w, min(L.hi - L.w, u)))
  local dx, dz = tx - nav.pos.x, tz - nav.pos.z
  local far = max(abs(dx), abs(dz))
  local part = far > 12 and max(0, (far - 12) / far) or 1
  tx, tz = nav.pos.x + floor(dx * part + 0.5), nav.pos.z + floor(dz * part + 0.5)
  local st = house(tx, layer.walkY, tz)
  if st ~= "ok" then return st end
  local x, y, z = nav.pos.x, nav.pos.y, nav.pos.z
  M.state = "SCOUTING"
  nav.goToWork(tx, tz, plan, layer, ctx)
  M.state = "DIGGING"
  if nav.pos.x == x and nav.pos.y == y and nav.pos.z == z then
    if y ~= layer.walkY and nav.moveToY(layer.walkY) then return "ok" end
    failed(run)
  end
  return "ok"
end

local POPS = {}
for need = 0, 7 do
  POPS[need] = {}
  for v = 0, 7 do
    local n = 0
    for r = 0, 2 do if floor(v / 2 ^ r) % 2 == 1 and floor(need / 2 ^ r) % 2 == 1 then n = n + 1 end end
    POPS[need][v] = n
  end
end

-- A stop code that ends the layer, or nil: a trip home ("moved") only does when the map had to go for the charger trip
local function stopped(st)
  if st == "moved" then return not map and "again" or nil end
  return ENDS[st] and st or nil
end

-- A room in the rock: the only way in is the shaft at the dock
local function outside() return not up and (ctx.startY or 0) < 0 and nav.pos.y > layer.taskYMax end
local function down()
  if not outside() then return "ok" end
  if nav.pos.y == 0 and not nav.atHome() then nav.moveToXZ(0, 0) end
  return travel(nav.shaftMid(plan.bounds))
end

-- Water and lava (fluid.lua): "more" = there is something to dig again
M.fluids = true
M.flood = 0 -- leaks of the last layer that could not be closed: no blocks, or nothing there for them to hold on to
M.source = nil -- the row in a layer above from which it still comes
M.soaked = false -- it did not get dry
M.back = false -- this layer has been dug before (main.lua goes back to leaks)
local flooded, old = false, false -- the layer before was left wet; this one is not new
local wetTimes, trips = 0, 0
local function dry()
  if not canLook or not M.fluids then return "ok" end
  if wetTimes >= 6 then M.soaked = true; return "ok" end
  local top = layer.taskYMax + 1
  local list = eyes.leaks(map, (up or top < 0) and top or nil, function(x, y, z) return state(x, y, z) == FREE end)
  if #list == 0 and not map.damp then return "ok" end
  local fluid = require("fluid")
  wetTimes = wetTimes + 1
  M.state = "FLUIDS"
  for k, why in pairs(wetTimes == 1 and map.skip or {}) do -- what could not be taken in the water gets another chance
    if why ~= "bedrock" and why ~= "hard" and why ~= "deep" and why ~= "dock" then map.skip[k], tries[k], noStart = nil, nil, {} end
  end
  local st = down()
  if st == "ok" then st = fluid.dry({ map = map, layer = layer, eyes = eyes, nav = nav, tools = tools, loot = loot, log = log, house = house, state = state, go = go, times = wetTimes, leaks = list }) end
  M.flood, M.source, M.refused = fluid.open or 0, fluid.source, fluid.refused
  M.state = "DIGGING"
  if st ~= "ok" and st ~= "more" and trips < 20 then wetTimes, trips = wetTimes - 1, trips + 1 end -- (a trip home in between: go on with it)
  return st
end

-- Fluids first: a lake is drained before anything is dug beside it, and a leak is closed after the run that has opened it
local function wetFirst()
  if not map.fresh and not map.ring and not map.wait then return "ok" end
  if not M.fluids then map.fresh, map.ring = nil, nil; return "ok" end
  if ctx.passIdx == 1 and outside() then return "ok" end -- the shaft from the dock comes first
  local function leaks(all) -- all = also those that would not hold
    local out = {}
    for _, l in ipairs(map.ring or {}) do
      if not l.done and (all or (l.n or 0) < 2) and state(l[4], l[5], l[6]) == FREE then out[#out + 1] = l end
    end
    return out
  end
  if not map.fresh then
    local n = #leaks()
    if M.refused or n == 0 or loot.plugs() < min(n, 16) then return "ok" end
    map.fresh, map.wait = map.wait, nil
  end
  M.state = "FLUIDS"
  local fluid = require("fluid")
  local st = "moved"
  for _ = 1, 20 do -- (after a trip home it goes on with it)
    if st ~= "moved" or not map then break end
    st = down()
    if st ~= "ok" then break end
    st = fluid.first({ map = map, eyes = eyes, nav = nav, tools = tools, loot = loot, log = log, house = house, state = state, go = go, leaks = leaks, flooded = flooded, old = old })
  end
  M.refused, M.state = fluid.refused, "DIGGING"
  return st
end

-- Dig one layer. Returns "ok" (done), "bottom" (done, and there is bedrock below), "again" (start it once more), "shut" (the
-- dock is walled in, no swing stays inside the task) or a stop code.
function M.dig(L, planNow, context, isQuarry)
  eyes = require("radar")
  canLook = nav.eyes() ~= nil
  layer, plan, ctx, quarry, up = L, planNow, context, isQuarry, context.vertical == "up"
  final, tries, noStart, later, claims = false, {}, {}, {}, {}
  above = map and map.skip or {}
  map = eyes.newMap(plan.bounds, L)
  map.part, map.pop = {}, POPS[map.need]
  nav.map = canLook and map or nil
  nav.setZone(plan.bounds, L, quarry, up)
  nav.anywhere = M.wider
  for _, c in ipairs(ctx.kept or {}) do -- chest and charger at the dock
    M.free(c[1], c[2], c[3])
    map.skip[eyes.keyOf(c[1], c[2], c[3])] = "dock"
  end
  lanes = {}
  for i = 1, plan.segCount do
    local sg = plan.segments[i]
    local ax = plan.axis == "x"
    lanes[i] = { ax = ax, v = ax and sg.z1 or sg.x1, w = sg.wide and 1 or 0, lo = ax and plan.bounds.minX or plan.bounds.minZ, hi = ax and plan.bounds.maxX or plan.bounds.maxZ }
  end
  if not canLook then -- after a power cut: the finished lanes are known to be finished
    for i = 1, min(ctx.lane or 0, #lanes) do
      local n = lanes[i]
      for u = n.lo, n.hi do for c = -n.w, n.w do
        if n.ax then eyes.set(map, u, n.v + c, 0) else eyes.set(map, n.v + c, u, 0) end
      end end
    end
  end
  local stall, was = 0, nav.blocksDug
  local dug0, edge0, second = was, tools.edges, entering
  entering = false
  -- Is the dock walled in, so that every swing from there would reach out of the task? "shut" | "again" (found a way in) | nil
  local function shut()
    if ctx.passIdx ~= 1 or M.wider or final or nav.blocksDug - dug0 > 17 or tools.edges == edge0 then return nil end
    local n = 0
    for _, why in pairs(map.skip) do if why ~= "bedrock" and why ~= "rock" and why ~= "hard" and why ~= "dock" then n = n + 1 end end
    if n <= nav.blocksDug - dug0 then return nil end
    if second or not nav.goTo(0, 0, 0) or not nav.enter(plan.bounds, up) then return "shut" end
    entering = true
    return "again"
  end
  if up and ctx.passIdx == 1 and nav.atHome() and not M.wider and plan.aoe == 3 then nav.enter(plan.bounds, true); second = true end
  flooded, old = M.flood > 0 or M.source ~= nil or M.soaked, M.back or (ctx.lane or 0) > 0
  swings, quick, wetTimes, trips, M.flood, M.source, M.soaked = 0, 0, 0, 0, 0, nil, false
  local lake = lakes[L.workMin]
  if lake then map.wet, map.gone, map.known, map.fresh = lake.wet, lake.gone, true, lake.wet end
  if canLook and M.fluids then -- water and lava right outside: known before a swing opens the way in
    map.ring = eyes.leaks(map, nil, function() return true end)
    if #map.ring == 0 then map.ring = nil end
  end
  while true do
    local st = house()
    if stopped(st) then return stopped(st) end
    map.pop = POPS[map.need]
    -- Whatever happens, this ends: every decision digs something, shows something new, or counts towards the limit
    stall, was = nav.blocksDug == was and stall + 1 or 0, nav.blocksDug
    if stall >= 2 then map.through = true end -- the dry side cannot be reached: past the lake then
    if stall == 6 then
      st = shut()
      if st then return st end
    end
    if stall > STALL then
      if log then log("No progress, going on with the next layer") end
      break
    end
    if outside() and not map.shut then -- first of all down the shaft, whatever is to be done there
      st = down()
      if stopped(st) then return stopped(st) end
      map.shut = st ~= "ok" and st ~= "moved"
    end
    st = wetFirst()
    if stopped(st) then return stopped(st) end
    local run = nextRun()
    if not run and later and not final and secondChance() then run = nextRun() end
    if not run then -- everything is dug: is there water or lava? What it puts in there is dug next
      st = dry()
      if stopped(st) then return stopped(st) end
      if st == "ok" then break end
    elseif run.look then
      st = lookAt(run)
      if stopped(st) then return stopped(st) end
      local x, z = laneCell(run.lane, run.u)
      if eyes.get(map, x, z) ~= nil then stall = stall - 1 end
    elseif run.few then
      if nav.pos.y > layer.walkY + 3 or nav.atHome() then
        local x, z = laneCell(run.lane, max(run.lane.lo + 1, min(run.lane.hi - 1, run.a)))
        st = house(x, layer.walkY, z)
        if stopped(st) then return stopped(st) end
        if st == "ok" then nav.goToWork(x, z, plan, layer, ctx) end
      end
      local rest, before = nil, #cellsOf(run.lane, run.a, run.e)
      if st == "ok" then st, rest = takeAll(function() return cellsOf(run.lane, run.a, run.e) end, nil, final and 45 or not canLook and 60 or nil) end -- blind: only what is close
      if stopped(st) then return stopped(st) end
      if rest and #rest > 0 then
        if final then for i = 1, #rest do giveUp(rest[i][1], rest[i][2], rest[i][3], "deep") end else failed(run, "cannot get there") end
      end
      if map and #cellsOf(run.lane, run.a, run.e) < before then stall = stall - 1 end -- (crossing off what is not worth it is progress too)
    else
      local x, z = laneCell(run.lane, run.su)
      st = house(x, layer.walkY, z)
      if stopped(st) then return stopped(st) end
      local y, dug = layer.walkY, nav.blocksDug
      local r = st == "ok" and travel(x, z) or st
      if r == "ok" and layer.walkY == y then
        r = bore(run.d, 9999, true)
        if nav.blocksDug == dug then failed(run, r) elseif r == "done" then r = "ok" end -- (it must not be chosen again and again)
      end
      if r == "rock" then
        -- Bedrock right in the way? One row higher.
        if not (bedrockSeen() and lift(1) and nav.moveToY(layer.walkY)) then failed(run, r) end
      elseif r == "bottom" then return r
      elseif stopped(r) then return stopped(r)
      elseif r ~= "done" and r ~= "ok" and r ~= "moved" then failed(run, r) end
    end
    if nav.blocksDug == was then os.sleep(0) end -- (otherwise it has waited often enough)
  end
  local st = shut()
  if st then return st end
  lakes[L.workMin] = (M.flood > 0 or M.source or M.soaked) and map.wet and not final and { wet = map.wet, gone = map.gone } or nil
  if swings > 0 then M.quick = quick / swings end
  return final and "bottom" or "ok"
end

-------------------------------------------------------------------------------
-- A world without bedrock (End islands): is there only void below this layer? Then it has to stay as the floor: without
-- one the robot has nothing to hold on to and never gets home. Is there nothing 26 blocks straight down, then nine columns
-- are looked at; most of them have to be empty.
function M.overVoid(L)
  local lib = nav.eyes()
  if not lib or not L or nav.pos.y - L.yMin > 6 then return false end
  local b, void, ground = plan.bounds, 0, 0
  local function look(x, z)
    local c = lib.column(x, z, L.yMin - 1, 26)
    for y = 1, c and 26 or 0 do if c[y] then ground = ground + 1; return end end
    if c then void = void + 1 end
  end
  look(nav.pos.x, nav.pos.z)
  if ground > 0 then return false end
  for i = 0, 2 do
    for j = 0, 2 do look(floor(b.minX + (b.maxX - b.minX) * i / 2 + 0.5), floor(b.minZ + (b.maxZ - b.minZ) * j / 2 + 0.5)) end
  end
  return void > ground
end

-- Where does the ground start? A few columns are looked at from the dock. The layers begin where fewest slices have to be
-- visited: with flat ground one row below the dock, one row lower, so that the robot stands in the middle of the wall.
function M.survey(task, det)
  local lib = nav.eyes()
  if not lib or task.vertical == "up" or task.shift or tasks.isFlat(task) then return end
  if (task.startY or 0) < 0 then task.shift = 0; return end -- a room in the rock: a cave or a lake in it is no low ground
  local b = tasks.computeBounds(task)
  local top, cols, wet = (task.startY or 0) - 1, {}, false
  for i = 0, 3 do
    for j = 0, 3 do
      local x = floor(b.minX + (b.maxX - b.minX) * (i + 0.5) / 4 + 0.5)
      local z = floor(b.minZ + (b.maxZ - b.minZ) * (j + 0.5) / 4 + 0.5)
      local c = lib.column(x, z, top, 18)
      if c then cols[#cols + 1], wet = c, wet or c.wet end
    end
  end
  if wet then task.shift = 0; return end -- (a lake at the surface is no low ground either)
  local best, bs = math.huge, 0
  for s = 0, 2 do
    task.shift = s
    local n, idx = 0, 1
    while true do
      local L = tasks.planPass(task, idx, det)
      if not L or L.workMax < top - 14 then break end
      local part = min(1, (L.workMax - (top - 14) + 1) / (L.workMax - L.workMin + 1)) -- windows that reach below the 15 rows count in part
      for i = 1, #cols do
        for y = L.workMin, L.workMax do if cols[i][top - y + 1] then n = n + part; break end end
      end
      idx = idx + 1
    end
    if n < best - 0.5 then best, bs = n, s end
  end
  task.shift = bs
  if bs > 0 and log then log("Ground: layers start " .. bs .. " lower") end
end

return M
