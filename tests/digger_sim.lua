-- Tick-accurate offline simulator for DIGGER (runs the real main.lua on a mock OpenComputers robot).
-- Timings/rules were read from OpenComputers-MC1.12.2-1.8.10 + CoFHCore 4.6.6 bytecode and settings.conf:
--   move/turn: 0.4 s pause (also when BLOCKED!) = 10 ticks | non-direct component call = 1 tick
--   energy: move 15, turn 2.5, scan/analyze 10 each, 0.05 per broken block; the computer itself takes 0.25 per tick,
--   nothing while it is paused (during moves and swings) and a tenth of it while it sleeps
--   Shift (sneaky) is taken back before the block breaks: it only gives 1x1 when the block breaks at once (speed >= 30 x hardness)
--   swing: hardness*1.5/toolSpeed seconds of the CENTRE block only = floor(t*20)+2 ticks
--   3x3 only when the centre's MATERIAL suits the tool (CoFH ignores harvestTool for that) and not sneaking;
--   a block that breaks at once is broken inside the click, while the fake player still stands in the middle of the robot
--   and looks south (OpenComputers never turns its head): a swing to the east or west then cuts the north-south plane, a
--   slice that contains the robot's own way instead of the wall in front of it (P.speed = tool speed, e.g. Efficiency)
--   neighbours need a matching tool class or material and at least 1/8 of the centre's break speed.
local P = ...            -- params table supplied by digger_sim.py
local S = { ticks = 0, moves = 0, blockedMoves = 0, turns = 0, swings = 0, airSwings = 0, dug = 0, calls = 0,
            outOfBounds = 0, wrongTool = 0, homeTrips = 0, log = {}, lost = 0, hoverFail = 0, scans = 0, equips = 0 }
local OWN = nil -- blocks the robot placed itself (bridges, pillars)
local PROF, PCAT, CPU = nil, nil, nil
local FLOW = nil -- lets water and lava flow
local MAX_TICKS = P.maxTicks or 4000000

-------------------------------------------------------------------------------
-- World (local job coordinates; world coordinates are rotated by P.yaw for the geolyzer)
local BLOCKS = {
  stone   = { name = "minecraft:stone", h = 1.5, tool = "pickaxe", drop = "minecraft:cobblestone" },
  dirt    = { name = "minecraft:dirt", h = 0.5, tool = "shovel", drop = "minecraft:dirt" },
  grass   = { name = "minecraft:grass", h = 0.6, tool = "shovel", drop = "minecraft:dirt" },
  gravel  = { name = "minecraft:gravel", h = 0.6, tool = "shovel", drop = "minecraft:gravel" },
  granite = { name = "minecraft:stone", h = 1.5, tool = "pickaxe", drop = "granite" },
  iron    = { name = "minecraft:iron_ore", h = 3, tool = "pickaxe", drop = "minecraft:iron_ore" },
  coal    = { name = "minecraft:coal_ore", h = 3, tool = "pickaxe", drop = "minecraft:coal" },
  copper  = { name = "thermalfoundation:ore", h = 3, tool = "pickaxe", drop = "thermalfoundation:ore" },
  nether  = { name = "minecraft:netherrack", h = 0.4, tool = "pickaxe", drop = "minecraft:netherrack" },
  obsidian = { name = "minecraft:obsidian", h = 50, tool = "pickaxe", drop = "minecraft:obsidian" },
  water   = { name = "minecraft:water", h = 100, fluid = "water", level = 0 },
  lava    = { name = "minecraft:lava", h = 100, fluid = "lava", level = 0 },
  bedrock = { name = "minecraft:bedrock", h = -1 },
  -- Mod blocks that mislead a robot: `tool` is what the geolyzer reports, `mat` is what the tool really cares about
  shale   = { name = "modgeo:shale", h = 2, mat = "ground" },                        -- hard, no tool reported, needs a shovel
  peat    = { name = "modgeo:peat_block", h = 0.8, tool = "pickaxe", mat = "ground" }, -- reports the wrong tool
  oilrock = { name = "modgeo:oil_bed", h = 0.9, tool = "shovel", mat = "rock" },     -- the other way round
  marble  = { name = "chisel:marble2", h = 1.5, mat = "rock", tool = "pickaxe" },
  hardclay = { name = "minecraft:stained_hardened_clay", h = 1.25, mat = "rock", tool = "pickaxe" },
  chalk   = { name = "modgeo:chalk", h = 0.4, mat = "rock" },
  log     = { name = "minecraft:log", h = 2, mat = "wood", tool = "axe" },
  ruby    = { name = "modgeo:gem_ore", h = 3, mat = "rock", tool = "pickaxe", drop = "modgeo:ruby" },
  moss    = { name = "legacyfuture:moss_block", h = 1, tool = "pickaxe", mat = "ground", lvl = 1 }, -- real block: says pickaxe, is Material.GRASS
  leaves  = { name = "minecraft:leaves", h = 0.2, mat = "leaves", drop = false },   -- suits neither hammer nor excavator, drops nothing
  locked  = { name = "modgeo:ward_stone", h = 5, mat = "rock", tool = "pickaxe", lvl = 9 }, -- no tool can break it
}
for i = 1, 15 do -- flowing: 1..7 = that far from the source, 8.. = falling
  for _, n in ipairs({ "water", "lava" }) do BLOCKS[n .. i] = { name = "minecraft:flowing_" .. n, h = 100, fluid = n, level = i } end
end
BLOCKS.cobble = { name = "minecraft:cobblestone", h = 2, tool = "pickaxe" } -- made by lava and water
-- P.terrain = "many": a modded world, where every wall is made of several kinds of stone and a dozen ores
local MANY_STONES = { "granite", "diorite", "andesite", "marble", "limestone", "basalt", "slate" }
local MANY_ORES = { "coal", "iron", "copper", "tin", "lead", "silver", "nickel", "gold", "redstone", "lapis", "uranium", "ruby", "quartz" }
for _, n in ipairs({ "diorite", "andesite", "limestone", "basalt", "slate" }) do BLOCKS[n] = { name = "chisel:" .. n, h = 1.5, tool = "pickaxe", drop = "chisel:" .. n } end
for _, n in ipairs({ "tin", "lead", "silver", "nickel", "gold", "redstone", "lapis", "uranium", "quartz" }) do BLOCKS[n] = { name = "ore:" .. n .. "_ore", h = 3, tool = "pickaxe", drop = "ore:" .. n .. "_ore" } end
BLOCKS.redstone.drop, BLOCKS.lapis.drop, BLOCKS.quartz.drop = "minecraft:redstone", "minecraft:dye", "minecraft:quartz"
BLOCKS.chest = { name = "minecraft:chest", h = 2.5, tool = "axe", mat = "wood", dock = true } -- breaking one of these is a failure
BLOCKS.steelchest = { name = "ironchest:iron_chest", h = 3, tool = "pickaxe", dock = true }
BLOCKS.charger = { name = "opencomputers:charger", h = 2, tool = "pickaxe", dock = true }
BLOCKS.filler = { name = "minecraft:cobblestone", h = 2, tool = "pickaxe" } -- placed by the robot itself for bridging
for _, bl in pairs(BLOCKS) do bl.mat = bl.mat or (bl.tool == "shovel" and "ground") or "rock" end
-- What one block really gives (from, to), before Fortune (P.fortune = its level, like Block.quantityDroppedWithBonus)
for n, d in pairs({ redstone = { 4, 5 }, lapis = { 4, 8 }, coal = { 1, 1, true }, quartz = { 1, 2, true }, ruby = { 1, 1, true } }) do BLOCKS[n].per = d; d[3] = true end
BLOCKS.clay = { name = "minecraft:clay", h = 0.6, tool = "shovel", mat = "ground", drop = "minecraft:clay_ball", per = { 4, 4 } }
local USEFUL = {}
for _, n in ipairs({ "tin", "lead", "silver", "nickel", "gold", "redstone", "lapis", "uranium", "quartz" }) do USEFUL["ore:" .. n .. "_ore"] = true end
for n in pairs({ ["minecraft:iron_ore"] = true, ["minecraft:coal"] = true, ["minecraft:redstone"] = true, ["minecraft:dye"] = true, ["minecraft:quartz"] = true, ["thermalfoundation:ore"] = true, ["modgeo:ruby"] = true, ["minecraft:obsidian"] = true }) do USEFUL[n] = true end
local seed = P.seed or 1
local function rnd() seed = (seed * 1103515245 + 12345) % 2147483648; return seed / 2147483648 end
local function ri(a, b) return a + math.floor(rnd() * (b - a + 1)) end

local world = {}
local function key(x, y, z) return (x + 512) + (z + 512) * 1024 + (y + 512) * 1048576 end
local b = P.bounds
local PAD = 6
local depth = P.depth
local function set(x, y, z, k) world[key(x, y, z)] = k end
local function get(x, y, z)
  local v = world[key(x, y, z)]
  if v == nil then return (y < 0 and y >= -depth - (P.void and 0 or 6)) and "stone" or nil end
  return v or nil
end
for x = b.minX - PAD, b.maxX + PAD do
  for z = b.minZ - PAD, b.maxZ + PAD do
    for y = -1, -depth, -1 do
      local k = "stone"
      if P.terrain ~= "pure" then
        if y >= -1 then k = "grass" elseif y >= -3 or (y == -4 and rnd() < 0.5) then k = "dirt" end
      end
      set(x, y, z, k)
    end
    if P.bedrock then
      for i = 0, 4 do if i == 0 or rnd() < (5 - i) / 5 then set(x, -depth + i, z, "bedrock") end end
    end
  end
end
if P.solidUp then -- dock carved into a mountain
  for x = b.minX - PAD, b.maxX + PAD do for z = b.minZ - PAD, b.maxZ + PAD do for y = 0, P.solidUp do set(x, y, z, rnd() < 0.05 and "dirt" or "stone") end end end
  set(0, 0, 0, false)
end
if P.sunk then -- dock in a hole, one block deep
  for x = -2, 2 do for z = -2, 2 do if x ~= 0 or z ~= 0 then set(x, 0, z, "stone") end end end
end
for _, c in ipairs(P.open or {}) do set(c[1], c[2], c[3], false) end
local function blob(k, r, n)
  for _ = 1, n do
    local cx, cy, cz = ri(b.minX - 3, b.maxX + 3), -ri(6, math.max(7, depth - 6)), ri(b.minZ - 3, b.maxZ + 3)
    local rr = r * (0.7 + rnd() * 0.6)
    local R = math.ceil(rr)
    for dx = -R, R do for dy = -R, R do for dz = -R, R do
      if dx * dx + dy * dy + dz * dz <= rr * rr and cy + dy < -4 then
        local cur = get(cx + dx, cy + dy, cz + dz)
        if cur and cur ~= "bedrock" then set(cx + dx, cy + dy, cz + dz, k) end
      end
    end end end
  end
end
local vol = (b.maxX - b.minX + 7) * (b.maxZ - b.minZ + 7) * depth
if P.terrain == "normal" or P.terrain == "caves" then
  blob("granite", 2.5, math.floor(vol / 2500)); blob("dirt", 1.9, math.floor(vol / 4500)); blob("gravel", 1.9, math.floor(vol / 4500))
  blob("coal", 1.2, math.floor(vol / 900)); blob("iron", 1.1, math.floor(vol / 900)); blob("copper", 1.1, math.floor(vol / 1200))
end
if P.terrain == "many" then
  for _, k in ipairs(MANY_STONES) do blob(k, 2.6, math.floor(vol / 1300)) end
  blob("dirt", 2.2, math.floor(vol / 1800)); blob("gravel", 2.2, math.floor(vol / 2200))
  for _, k in ipairs(MANY_ORES) do blob(k, 1.1, math.floor(vol / 2600)) end
end
if P.terrain == "caves" then
  blob(false, 3.2, math.floor(vol / 4000)); blob((P.seed or 1) % 2 == 0 and "water" or "lava", 1.4, math.floor(vol / 9000)); blob("obsidian", 1.0, math.floor(vol / 9000))
end
 if P.terrain == "mods" then
  blob("granite", 2.5, math.floor(vol / 3000)); blob("marble", 3, math.floor(vol / 2500)); blob("dirt", 1.9, math.floor(vol / 3000)); blob("gravel", 1.9, math.floor(vol / 3000))
  for _, k in ipairs({ "shale", "peat", "oilrock", "hardclay", "chalk" }) do blob(k, 2.4, math.floor(vol / 2500)) end
  blob("coal", 1.2, math.floor(vol / 900)); blob("iron", 1.1, math.floor(vol / 900)); blob("copper", 1.1, math.floor(vol / 1200)); blob("ruby", 0.9, math.floor(vol / 2500))
  blob("log", 0.9, math.floor(vol / 9000)); if P.locked then blob("locked", 0.5, math.floor(vol / 600)) end
end
if P.terrain == "wild" then -- hilly forest floor: moss, trees, slopes up to 5 blocks below the dock
  local f1, f2, f3 = 0.25 + rnd() * 0.2, 0.25 + rnd() * 0.2, rnd() * 6
  for x = b.minX - PAD, b.maxX + PAD do
    for z = b.minZ - PAD, b.maxZ + PAD do
      local top = -1 - math.floor((math.sin(x * f1 + f3) + math.cos(z * f2 + f3) + 2) * 1.3)
      if math.abs(x) + math.abs(z) <= 1 then top = -1 end
      local moss = math.sin(x * 0.5 + f3) + math.sin(z * 0.45) > 0
      for y = -1, top + 1, -1 do set(x, y, z, false) end
      for y = top, math.max(top - 3, P.bedrock and 5 - depth or -999), -1 do set(x, y, z, moss and y > top - 2 and "moss" or y == top and "grass" or y > top - 3 and "dirt" or "stone") end
    end
  end
  for _ = 1, math.floor((b.maxX - b.minX + 1) * (b.maxZ - b.minZ + 1) / 40) do -- trees standing in the hollows, crowns at dock level
    local cx, cz = ri(b.minX, b.maxX), ri(b.minZ, b.maxZ)
    if math.abs(cx) + math.abs(cz) > 4 then
      for dx = -2, 2 do for dz = -2, 2 do for y = -4, -1 do
        if get(cx + dx, y, cz + dz) == nil and (y > -4 or math.abs(dx) + math.abs(dz) < 3) then set(cx + dx, y, cz + dz, "leaves") end
      end end end
      for y = -6, -2 do local k = get(cx, y, cz); if k == nil or k == "leaves" then set(cx, y, cz, "log") end end
    end
  end
end
if P.terrain == "plain" then -- ordinary ground: P.low blocks below the dock, gentle hills of P.hill blocks, a hollow here and there
  local f3, amp = rnd() * 6, P.hill or 0
  for x = b.minX - PAD, b.maxX + PAD do
    for z = b.minZ - PAD, b.maxZ + PAD do
      local top = -1 - (P.low or 0) - math.floor((math.sin(x * 0.11 + f3) + math.cos(z * 0.13 + f3) + 2) / 4 * (amp + 0.99))
      if math.abs(x) + math.abs(z) <= 1 then top = -1 end
      for y = -1, top + 1, -1 do set(x, y, z, false) end
      for y = top, top - 4, -1 do set(x, y, z, y == top and "grass" or "dirt") end
    end
  end
end
if P.terrain == "islands" then -- mostly air: scattered mounds of different height on a flat floor P.ground below the dock
  local g = P.ground or 9
  for x = b.minX - PAD, b.maxX + PAD do for z = b.minZ - PAD, b.maxZ + PAD do
    if math.abs(x) + math.abs(z) > 2 then for y = -1, -g, -1 do set(x, y, z, false) end end
  end end
  for _ = 1, math.max(2, math.floor((b.maxX - b.minX + 1) * (b.maxZ - b.minZ + 1) / (P.per or 260))) do
    local cx, cz, r, top = ri(b.minX, b.maxX), ri(b.minZ, b.maxZ), 0.6 + rnd() * 3.2, ri(1, g - 1)
    for dx = -4, 4 do for dz = -4, 4 do
      if dx * dx + dz * dz <= r * r then for y = -top - math.floor(math.sqrt(dx * dx + dz * dz)), -g, -1 do set(cx + dx, y, cz + dz, y > -5 and "dirt" or "stone") end end
    end end
  end
end
if P.ravine then P.ravine = math.min(P.ravine, depth - 6) end -- never through the bedrock
if P.ravine then -- a cleft through the area, open to the sky, with lava on its floor; the dock stands on solid ground
  local mid = b.minX + math.floor((b.maxX - b.minX) * 0.6)
  for z = b.minZ - PAD, b.maxZ + PAD do
    local c = mid + math.floor(math.sin(z * 0.4) * 2 + 0.5)
    for x = c - 3, c + 3 do
      if math.abs(x) + math.abs(z) > 3 then
        for y = -1, -P.ravine + (math.abs(x - c) == 3 and 4 or 0), -1 do set(x, y, z, false) end
        set(x, -P.ravine, z, P.pool or "lava")
      end
    end
  end
end
-- P.lakes = { { kind, x, y, z, rx, ry, rz }, ... }: flat-topped pools (y = the highest row), also across the border
for _, l in ipairs(P.lakes or {}) do
  local k, cx, cy, cz, rx, ry, rz = l[1], l[2], l[3], l[4], l[5], l[6], l[7]
  for x = cx - rx, cx + rx do for z = cz - rz, cz + rz do for y = cy - ry, cy + (l[8] or 0) do
    local e = ((x - cx) / (rx + 0.4)) ^ 2 + ((z - cz) / (rz + 0.4)) ^ 2 + (math.min(0, y - cy) / (ry + 0.4)) ^ 2
    if e <= 1 and get(x, y, z) and get(x, y, z) ~= "bedrock" then set(x, y, z, y <= cy and k) end -- (l[8] = rows of air above)
  end end end
end
for _, l in ipairs(P.springs or {}) do set(l[2], l[3], l[4], l[1]) end -- single sources in the rock: { kind, x, y, z }
if P.terrain == "nether" then for k2, v in pairs(world) do if v == "stone" or v == "dirt" or v == "grass" then world[k2] = "nether" end end end
if P.obstacles then for _ = 1, 6 do set(ri(b.minX, b.maxX), 0, ri(b.minZ, b.maxZ), "dirt") end; set(0, 0, 0, false) end

for _, w in ipairs(P.walls or {}) do -- boxes above ground the autopilot has to fly around: x0,y0,z0,x1,y1,z1
  for x = w[1], w[4] do for y = w[2], w[5] do for z = w[3], w[6] do set(x, y, z, "stone") end end end
end
local CH = P.charger -- remote charger: the dock itself gives no power then
if P.chest ~= false then set(-1, 0, 0, (P.seed or 1) % 2 == 0 and "chest" or "steelchest") end -- dock chest behind the robot
if P.dockCharger then set(P.dockCharger[1], P.dockCharger[2], P.dockCharger[3], "charger") end

-------------------------------------------------------------------------------
-- Robot state
local R = { x = 0, y = 0, z = 0, d = 0, sel = 1 }
local DX, DZ = { [0] = 1, [1] = 0, [2] = -1, [3] = 0 }, { [0] = 0, [1] = 1, [2] = 0, [3] = -1 }
local maxE = P.energy or 60000
local energy = maxE
local slots = {}
local TOOLS = {
  hammer    = { name = "thermalfoundation:tool.hammer_diamond", label = "Diamond Hammer", speed = 8, dig = { pickaxe = true }, mats = { rock = true }, aoe = true },
  excavator = { name = "thermalfoundation:tool.excavator_diamond", label = "Diamond Excavator", speed = 8, dig = { shovel = true }, mats = { ground = true }, aoe = true },
  fluxbore  = { name = "thermalinnovation:drill", label = "Fluxbore", speed = 8, dig = { pickaxe = true, shovel = true }, mats = { rock = true, ground = true }, aoe = true },
  shovel    = { name = "minecraft:diamond_shovel", label = "Diamond Shovel", speed = 8, dig = { shovel = true }, mats = { ground = true } },
  pickaxe   = { name = "minecraft:diamond_pickaxe", label = "Diamond Pickaxe", speed = 8, dig = { pickaxe = true }, mats = { rock = true } },
}
if P.wear then TOOLS.excavator.damage = 2200 end
if P.speed then for _, t in pairs(TOOLS) do t.speed = P.speed end end
local equipped = nil
local function giveTools()
  equipped = TOOLS[P.tools[1]]
  for i = 2, #P.tools do slots[i - 1] = { tool = TOOLS[P.tools[i]], n = 1 } end
  for i, it in ipairs(P.items or {}) do slots[#P.tools - 1 + i] = { item = it[1], n = it[2] } end -- (what the player puts in)
end
if not P.lateTools then giveTools() end -- lateTools: they are put in when the program already runs

local tripAt
S.eMove, S.eTurn, S.eScan, S.eAnalyze, S.eIdle, S.eUsed = 0, 0, 0, 0, 0, 0
local function use(what, e) energy = energy - e; S[what] = S[what] + e; S.eUsed = S.eUsed + e end
-- rate: 1 = the computer runs, 0 = paused by a move or swing, 0.1 = asleep
local function tick(n, rate)
  if P.crashTrip and tripAt and not S.rebooted and S.ticks >= tripAt + P.crashTrip then P.crashAt = 0 end
  S.ticks = S.ticks + n
  FLOW()
  if P.cpu then -- how much does the program think between two calls? In 1000 Lua instructions
    if not CPU then CPU = { 0, 0, 0 }; debug.sethook(function() CPU[1] = CPU[1] + 1; CPU[2] = CPU[2] + 1; if CPU[1] == 300 then S.slowest = debug.traceback("", 2):sub(1, 700) end end, "", 1000) end
    if CPU[1] >= 100 then CPU[3] = CPU[3] + 1 end
    S.cpuMax = math.max(S.cpuMax or 0, CPU[1]); S.cpu = CPU[2]; S.cpuLong = CPU[3]; CPU[1] = 0
  end
  if P.profile then -- where does the time go? component call + the line of the digger that made it
    local what, where = "?", nil
    for lv = 2, 14 do
      local i = debug.getinfo(lv, "Sln")
      if not i then break end
      if i.short_src:find("sim") then if i.name and i.name ~= "call" then what = i.name end
      elseif not where and i.currentline > 0 then where = i.short_src:gsub('[%[%]"]', ""):gsub("string ", "") .. ":" .. i.currentline end
    end
    local k2 = what .. " " .. tostring(where)
    PROF = PROF or {}; PROF[k2] = (PROF[k2] or 0) + n
    PCAT = PCAT or {}; PCAT[what] = (PCAT[what] or 0) + n
  end
  if S.crashed or (P.crashAt and not S.rebooted and S.ticks >= P.crashAt) then S.cutWhileRefused = S.cutWhileRefused or S.refusing; S.crashed = true; error("SIM: power cut", 0) end
  use("eIdle", 0.25 * n * (rate or 1))
  local off = math.abs(R.x - (CH and CH[1] or 0)) + math.abs(R.y - (CH and CH[2] or 0)) + math.abs(R.z - (CH and CH[3] or 0))
  if off == (P.onBlock and 1 or 0) and not P.chargerDead and not (P.outFrom and S.ticks > P.outFrom and S.ticks < P.outTo) then
    if CH and energy < maxE * 0.9 then S.charged = true end
    energy = math.min(maxE, energy + 100 * n) end
  S.lowestE = math.min(S.lowestE or energy, energy)
  if P.squatFrom and CH then set(CH[1], CH[2], CH[3], S.ticks > P.squatFrom and S.ticks < P.squatTo and not (R.x == CH[1] and R.y == CH[2] and R.z == CH[3]) and "iron" or false) end -- another robot stands on the charger
  if energy <= 0 then error("SIM: robot ran out of energy at " .. R.x .. "," .. R.y .. "," .. R.z, 0) end
  if S.ticks > MAX_TICKS then error("SIM: tick limit", 0) end
end

-------------------------------------------------------------------------------
-- Water and lava, after BlockDynamicLiquid and BlockLiquid of Minecraft 1.12.2: a fluid block looks at its neighbours 5
-- (lava 30) ticks after one of them has changed. Two sources next to each other make a third one out of water (not lava).
-- A robot is a solid block; where it moves to, the fluid is gone, and the place it came from is air after the move.
local FQ, fqMin = {}, math.huge -- tick -> cells to look at
local FD = { { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 } }
local function fluidAt(x, y, z) -- kind, level ("robot" = the robot stands there, nil = no fluid)
  if x == R.x and y == R.y and z == R.z then return "robot" end
  local k = get(x, y, z)
  local bl = k and BLOCKS[k]
  if bl and bl.fluid then return bl.fluid, bl.level end
  return nil, k
end
local function wake(x, y, z, wait, slow)
  local f = fluidAt(x, y, z)
  if not f or f == "robot" then return end
  local t, k = S.ticks + (wait or f == "lava" and 30 or 5), key(x, y, z)
  if not FQ[t] then FQ[t] = {} end
  if not FQ[t][k] then FQ[t][k] = { x, y, z, slow }; if t < fqMin then fqMin = t end end
end
local put
local function touch(x, y, z) -- something changed here: the neighbours notice
  local function mix(a, c, e) -- lava next to water (not below it) turns to stone
    local f, l = fluidAt(a, c, e)
    if f ~= "lava" then return end
    for _, d in ipairs({ { 1, 0, 0 }, { -1, 0, 0 }, { 0, 0, 1 }, { 0, 0, -1 }, { 0, 1, 0 } }) do
      if fluidAt(a + d[1], c + d[2], e + d[3]) == "water" then
        if l == 0 then put(a, c, e, "obsidian") elseif l <= 4 then put(a, c, e, "cobble") end
        S.mixed = (S.mixed or 0) + 1
        return
      end
    end
  end
  mix(x, y, z)
  for _, d in ipairs({ { 0, 0, 0 }, { 1, 0, 0 }, { -1, 0, 0 }, { 0, 0, 1 }, { 0, 0, -1 }, { 0, 1, 0 }, { 0, -1, 0 } }) do
    mix(x + d[1], y + d[2], z + d[3]); wake(x + d[1], y + d[2], z + d[3])
  end
end
function put(x, y, z, k) set(x, y, z, k); touch(x, y, z) end
local function solidF(x, y, z) local f, k = fluidAt(x, y, z); return f == "robot" or f == nil and k ~= nil end
local function into(f, x, y, z) -- can this fluid flow in there?
  local g = fluidAt(x, y, z)
  return g ~= f and g ~= "lava" and not solidF(x, y, z)
end
local function pour(f, x, y, z, l) if into(f, x, y, z) then put(x, y, z, f .. l) end end
local function slope(f, x, y, z, n, from) -- steps to the next edge
  local best = 1000
  for i, d in ipairs(FD) do
    if i ~= from then
      local a, c = x + d[1], z + d[2]
      local g, l = fluidAt(a, y, c)
      if not solidF(a, y, c) and not (g == f and l == 0) then
        if not solidF(a, y - 1, c) then return n end
        if n < (f == "lava" and 2 or 4) then best = math.min(best, slope(f, a, y, c, n + 1, i % 2 == 1 and i + 1 or i - 1)) end
      end
    end
  end
  return best
end
local LAKE = {} -- sources of the untouched world
for k, v in pairs(world) do if v == "water" or v == "lava" then LAKE[k] = true end end
local function flow(x, y, z, slow)
  local f, l = fluidAt(x, y, z)
  if not f or f == "robot" then return end
  local j = f == "lava" and 2 or 1
  if l > 0 then
    local low, near2 = -100, 0
    for _, d in ipairs(FD) do
      local g, m = fluidAt(x + d[1], y, z + d[2])
      if g == f then
        if m == 0 then near2 = near2 + 1 elseif m >= 8 then m = 0 end
        if low < 0 or m < low then low = m end
      end
    end
    local new = low + j
    if new >= 8 or low < 0 then new = -1 end
    local g, m = fluidAt(x, y + 1, z)
    if g == f then new = m >= 8 and m or m + 8 end
    if near2 >= 2 and f == "water" then
      local g2, m2 = fluidAt(x, y - 1, z)
      if solidF(x, y - 1, z) or g2 == f and m2 == 0 then new = 0 end
    end
    if f == "lava" and l < 8 and new < 8 and new > l and not slow and rnd() < 0.75 then return wake(x, y, z, 90, true) end -- it dries slowly
    if new ~= l then
      l = new
      if new < 0 then put(x, y, z, false) else
        put(x, y, z, new == 0 and f or f .. new); if new == 0 then
          S.reborn = (S.reborn or 0) + 1
          if not LAKE[key(x, y, z)] then S.duped = (S.duped or 0) + 1; LAKE[key(x, y, z)] = true end -- (a source where there was none)
        end
      end
    end
  end
  if l < 0 then return end
  if into(f, x, y - 1, z) then
    if f == "lava" and fluidAt(x, y - 1, z) == "water" then put(x, y - 1, z, "stone"); S.mixed = (S.mixed or 0) + 1; return end
    pour(f, x, y - 1, z, l >= 8 and l or l + 8)
  elseif l == 0 or solidF(x, y - 1, z) then
    local n = l >= 8 and 1 or l + j
    if n >= 8 then return end
    local best, to = 1000, {}
    for i, d in ipairs(FD) do
      local a, c = x + d[1], z + d[2]
      local g, m = fluidAt(a, y, c)
      if not solidF(a, y, c) and not (g == f and m == 0) then
        local w = not solidF(a, y - 1, c) and 0 or slope(f, a, y, c, 1, i % 2 == 1 and i + 1 or i - 1)
        if w < best then to = {} end
        if w <= best then to[#to + 1] = d; best = w end
      end
    end
    for _, d in ipairs(to) do pour(f, x + d[1], y, z + d[2], n) end
  end
end
local function flowAll() -- everything that is due by now
  while fqMin <= S.ticks do
    local due, now = FQ[fqMin], S.ticks
    FQ[fqMin] = nil
    S.ticks = fqMin -- (what follows is counted from the time it was due)
    local list = {}
    for k in pairs(due) do list[#list + 1] = k end
    table.sort(list)
    for _, k in ipairs(list) do local c = due[k]; S.flows = (S.flows or 0) + 1; flow(c[1], c[2], c[3], c[4]) end
    S.ticks, fqMin = now, math.huge
    for t in pairs(FQ) do if t < fqMin then fqMin = t end end
  end
end
if P.settle then -- let the water of a random world come to rest before the robot starts
  local all = {}
  for k, v in pairs(world) do if BLOCKS[v] and BLOCKS[v].fluid then all[#all + 1] = k end end
  table.sort(all)
  for _, k in ipairs(all) do wake(k % 1024 - 512, math.floor(k / 1048576) - 512, math.floor(k / 1024) % 1024 - 512) end
  for _ = 1, 400 do if fqMin == math.huge then break end; S.ticks = S.ticks + 5; flowAll() end
  S.ticks, S.reborn, S.duped, LAKE = 0, 0, 0, {}
  for k, v in pairs(world) do if v == "water" or v == "lava" then LAKE[k] = true end end
end
FLOW = flowAll

local late
local function call() S.calls = S.calls + 1; tick(1); if late then late() end end
-- Blocks the robot has walked past (1 block to the side, its own row +-1) and left standing when it is 6 steps away:
-- S.passed = how many, S.passedEnd = of these within 3 blocks of the border the lane ran against
local near, passed = {}, {}
local function watchPassed()
  if not P.watch then return end
  for k, c in pairs(near) do
    if not get(c[1], c[2], c[3]) then near[k] = nil
    elseif math.abs(c[1] - R.x) + math.abs(c[3] - R.z) > 6 or R.y < c[2] - 1 then
      near[k] = nil
      if not passed[k] then
        passed[k] = true; S.passed = (S.passed or 0) + 1
        if math.min(c[1] - b.minX, b.maxX - c[1], c[3] - b.minZ, b.maxZ - c[3]) < 3 then S.passedEnd = (S.passedEnd or 0) + 1 end
        if P.watch == 2 then SIMSAY("PASSED " .. c[1] .. "," .. c[2] .. "," .. c[3] .. "=" .. get(c[1], c[2], c[3])) end
      end
    end
  end
  for x = R.x - 1, R.x + 1 do for z = R.z - 1, R.z + 1 do for y = R.y - 1, R.y + 1 do
    if x >= b.minX and x <= b.maxX and z >= b.minZ and z <= b.maxZ and y >= P.yMin and y <= P.yMax then
      local k = get(x, y, z)
      if k and k ~= "bedrock" and k ~= "locked" and not BLOCKS[k].fluid and not BLOCKS[k].dock then near[key(x, y, z)] = { x, y, z } end
    end
  end end end
end
local function passable(k) return k == nil or BLOCKS[k].fluid ~= nil end
local function solidAt(x, y, z) return not passable(get(x, y, z)) end
local function offs(side)
  if side == 0 then return 0, -1, 0 elseif side == 1 then return 0, 1, 0 end
  local d = R.d
  if side == 2 then d = (d + 2) % 4 elseif side == 4 then d = (d + 1) % 4 elseif side == 5 then d = (d + 3) % 4 end
  return DX[d], 0, DZ[d]
end
local function adj(x, y, z)
  return solidAt(x + 1, y, z) or solidAt(x - 1, y, z) or solidAt(x, y + 1, z) or solidAt(x, y - 1, z) or solidAt(x, y, z + 1) or solidAt(x, y, z - 1)
end
local function near(x, y, z) for i = 1, P.hover and 64 or 8 do if get(x, y - i, z) then return true end end return false end

local comp = {}
function comp.move(side)
  local dx, dy, dz = offs(side)
  local nx, ny, nz = R.x + dx, R.y + dy, R.z + dz
  local k = get(nx, ny, nz)
  if P.mob and side == 3 then -- an animal stands in the way for a while
    S.tries = (S.tries or 0) + 1
    if S.tries % P.mob < 26 and S.tries > P.mob then tick(1); return nil, "entity" end
  end
  local function refuse() -- P.crashRefused = n: the power goes out during the n-th refused move
    S.refusals = (S.refusals or 0) + 1; S.refusing = true
    if S.refusals == P.crashRefused and not S.rebooted then P.crashAt = S.ticks end
    tick(10, 0.2); S.refusing = nil
  end
  if not passable(k) then S.blockedMoves = S.blockedMoves + 1; refuse(); return nil, "solid" end
  if dy >= 0 and not (adj(R.x, R.y, R.z) or adj(nx, ny, nz) or near(R.x, R.y, R.z)) then
    S.hoverFail = S.hoverFail + 1; refuse(); return nil, "impossible move"
  end
  local ox, oy, oz = R.x, R.y, R.z
  R.x, R.y, R.z = nx, ny, nz
  if k then set(nx, ny, nz, false); S.drunk = (S.drunk or 0) + 1 end -- (Robot.move: setBlockToAir, then the robot's block)
  touch(nx, ny, nz)
  use("eMove", 15 * (P.cost or 1)); S.moves = S.moves + 1; tick(8, 0.2); touch(ox, oy, oz); tick(2, 0.2); watchPassed(); late()
  return true
end
function comp.turn(cw) R.d = (R.d + (cw and 1 or 3)) % 4; use("eTurn", 2.5); S.turns = S.turns + 1; tick(10, 0.2); return true end
function comp.detect(side)
  call()
  local dx, dy, dz = offs(side)
  local k = get(R.x + dx, R.y + dy, R.z + dz)
  if k == nil then return false, "air" end
  if BLOCKS[k].fluid then return false, "liquid" end
  return true, "solid"
end
local function store(item)
  local start = R.sel
  for pass = 1, 2 do
    for i = 0, P.slots - 1 do
      local s = (start - 1 + i) % P.slots + 1
      local st = slots[s]
      if pass == 1 and st and st.item == item and st.n < 64 then st.n = st.n + 1; return end
      if pass == 2 and not st then slots[s] = { item = item, n = 1 }; return end
    end
  end
  S.lost = S.lost + 1
  if USEFUL[item] then S.lostUseful = (S.lostUseful or 0) + 1 end
end
-- Things lying around: { x, y, z (exact), item, n, born }. P.back = "merge": a new drop swallows what lies closer than
-- 0.75 blocks (up to P.stackMax per stack) and the robot picks up the new one. P.back = "all": everything within 2 blocks.
local ground = {}
local function throw(item, n, side)
  local dx, dy, dz = offs(side)
  ground[#ground + 1] = { x = R.x + 0.5 + dx * 0.9 + rnd() * 0.1, y = R.y + 0.5 + dy * 0.75, z = R.z + 0.5 + dz * 0.9 + rnd() * 0.1, item = item, n = n, born = S.ticks }
end
local function settle(g) -- it falls to the ground
  while g.y > -depth - 5 and passable(get(math.floor(g.x), math.floor(g.y) - 1, math.floor(g.z))) do g.y = g.y - 1 end
  g.y = math.floor(g.y) + 0.1
end
local function pick(item, x, y, z)
  if not P.back then return end
  local px, py, pz, room = x + 0.25 + rnd() * 0.5, y + 0.25 + rnd() * 0.5, z + 0.25 + rnd() * 0.5, (P.stackMax or 64) - 1
  for i = #ground, 1, -1 do
    local g = ground[i]
    if S.ticks - g.born > 6000 then table.remove(ground, i)
    elseif S.ticks - g.born >= 20 then
      settle(g)
      local n = 0
      if P.back == "all" then if math.abs(g.x - R.x - 0.5) < 2.6 and math.abs(g.y - R.y - 0.5) < 2.6 and math.abs(g.z - R.z - 0.5) < 2.6 then n = g.n end
      elseif g.item == item and g.n < (P.stackMax or 64) and room > 0 and math.abs(g.x - px) < 0.75 and math.abs(g.y - py) < 0.75 and math.abs(g.z - pz) < 0.75 then n = math.min(room, g.n); room = room - n end
      if n > 0 then
        for _ = 1, n do local l = S.lost; store(g.item); if S.lost > l then S.lost = l; n = n - 1 end end -- (a full robot leaves it there)
        S.cameBack = (S.cameBack or 0) + n
        g.n = g.n - n
        if g.n <= 0 then table.remove(ground, i) end
      end
    end
  end
end
local LATE = nil
function late() if LATE then local l = LATE; LATE = nil; for _, i in ipairs(l) do for _ = 1, i[2] do store(i[1]) end end end end
local function breakAt(x, y, z)
  local k = get(x, y, z)
  if BLOCKS[k].dock then S.dockBroken = (S.dockBroken or 0) + 1 end
  if x < b.minX or x > b.maxX or z < b.minZ or z > b.maxZ or y < P.yMin or y > P.yMax then
    local shaft = y < 0 and y > P.yMax and math.abs(x) <= 2 and math.abs(z) <= 2 and x >= b.minX and x <= b.maxX and z >= b.minZ and z <= b.maxZ -- 3x3 way down from the dock
    if not shaft and not (x == 0 and z == 0 and y < 0 and y > P.yMax) then
      S.outOfBounds = S.outOfBounds + 1
      for lv = 3, 14 do local i = debug.getinfo(lv, "n"); if i and i.name == "walkHome" then S.oobHome = (S.oobHome or 0) + 1; break end end
      if S.outOfBounds <= 3 then -- who did that?
        local w = {}
        for lv = 3, 12 do local i = debug.getinfo(lv, "Sl"); if i and i.currentline > 0 and not i.short_src:find("sim") then w[#w + 1] = i.short_src:gsub('[%[%]"]', ""):gsub("string ", "") .. ":" .. i.currentline end end
        S.oob = (S.oob or "") .. string.format(" %s at %d,%d,%d from %d,%d,%d dir %d (%s)", k, x, y, z, R.x, R.y, R.z, R.d, table.concat(w, " "))
      end
    end
  end
  put(x, y, z, false); S.dug = S.dug + 1; energy = energy - 0.05; S.eUsed = S.eUsed + 0.05
  if BLOCKS[k].drop ~= false then
    local d, n = BLOCKS[k].per, 1
    if d and P.one ~= true then n = ri(d[1], d[2]); if d[3] and P.fortune then n = n * (math.max(0, ri(0, P.fortune + 1) - 1) + 1) end end
    local it = BLOCKS[k].drop or BLOCKS[k].name
    if P.late and rnd() < P.late then LATE = LATE or {}; LATE[#LATE + 1] = { it, n } -- P.late: this part of the drops comes in only after the swing
    else for _ = 1, n do store(it) end end
    pick(BLOCKS[k].drop or BLOCKS[k].name, x, y, z)
  end
end
local function digSpeed(bl) return equipped and equipped.mats[bl.mat] and equipped.speed or 1 end
local function effective(bl) return equipped ~= nil and equipped.mats[bl.mat] == true and (bl.lvl or 0) <= 3 end
local function canHarvest(bl)
  if bl.mat ~= "rock" then return true end
  if equipped and bl.tool and equipped.dig[bl.tool] then return (bl.lvl or 0) <= 3 end
  return effective(bl)
end
function comp.swing(side, _, sneaky)
  late()
  local dx, dy, dz = offs(side)
  local x, y, z = R.x + dx, R.y + dy, R.z + dz
  local k = get(x, y, z)
  if passable(k) then S.airSwings = S.airSwings + 1; tick(1); return false, k and "liquid" or "air" end
  local bl = BLOCKS[k]
  local matches = effective(bl)
  if bl.h < 0 or not canHarvest(bl) then S.wrongTool = S.wrongTool + 1; tick(1); return false, "block" end
  if not matches then S.wrongTool = S.wrongTool + 1 end
  -- P.wetAt: for a few swings everything takes 5x longer, like next to water; P.wear: the excavator wears out
  local wet = P.wetAt and S.swings % 200 >= P.wetAt and S.swings % 200 < P.wetAt + 4
  local t = math.max(0.05, bl.h * 1.5 / digSpeed(bl) * (wet and 5 or 1))
  if bl.tool == "shovel" and bl.mat == "ground" then
    S.dirt = (S.dirt or 0) + 1
    if not matches then S.dirtWrong = (S.dirtWrong or 0) + 1 end
  end
  if P.wearAll and equipped then
    equipped.damage = (equipped.damage or 100) + P.wearAll
    if equipped.damage >= 3000 then S.toolBroke = true; equipped.damage = 3000 end
  end
  if P.wear and equipped == TOOLS.excavator then equipped.damage = math.min(3000, (equipped.damage or 100) + P.wear) end
  S.swings = S.swings + 1
  local turned = dy == 0 and digSpeed(bl) >= 30 * bl.h * (wet and 5 or 1) and (R.d + (P.yaw or 0)) % 2 == 0
  if side == 3 and matches and equipped.aoe and not sneaky and not turned then -- would standing one block over have hit more of this wall?
    local function plane(oy, oc)
      local n = 0
      for a = -1, 1 do for c = -1, 1 do
        local px, py, pz = x, y + oy + a, z
        if dx ~= 0 then pz = z + oc + c else px = x + oc + c end
        local k2 = get(px, py, pz)
        if k2 and effective(BLOCKS[k2]) and py >= P.yMin and py <= P.yMax and px >= b.minX and px <= b.maxX and pz >= b.minZ and pz <= b.maxZ then n = n + 1 end
      end end
      return n
    end
    local here = plane(0, 0)
    S.front = (S.front or 0) + 1
    if math.max(plane(0, 1), plane(0, -1)) >= here + 3 then S.offSide = (S.offSide or 0) + 1 end
    if here < 9 and plane(-1, 0) >= here + 3 then S.offLow = (S.offLow or 0) + 1 end
  end
  if sneaky then
    S.sneaky = (S.sneaky or 0) + 1
    if digSpeed(bl) < 30 * bl.h then sneaky = false end -- too slow to break at once: Shift is already released
  end
  tick(math.floor(t * 20) + 2, 0.4)
  if turned and matches and equipped.aoe and not sneaky then S.turned = (S.turned or 0) + 1 end
  if matches and equipped.aoe and not sneaky then
    local ref = digSpeed(bl) / bl.h
    for a = -1, 1 do for c = -1, 1 do
      local ox, oy, oz
      if dy ~= 0 then ox, oy, oz = a, 0, c elseif (dx ~= 0) ~= turned then ox, oy, oz = 0, a, c else ox, oy, oz = a, c, 0 end
      if a ~= 0 or c ~= 0 then
        local k2 = get(x + ox, y + oy, z + oz)
        if k2 and not passable(k2) then
          local b2 = BLOCKS[k2]
          if b2.h > 0 and (effective(b2) or (b2.tool and equipped.dig[b2.tool])) and canHarvest(b2) and ref / (digSpeed(b2) / b2.h) <= 8 then breakAt(x + ox, y + oy, z + oz) end
        end
      end
    end end
  end
  breakAt(x, y, z)
  if P.falling then
    for a = -1, 1 do for c = -1, 1 do
      local fy = y + 2
      if get(x + a, fy, z + c) == "gravel" and not get(x + a, fy - 1, z + c) then set(x + a, fy, z + c, false); set(x + a, fy - 1, z + c, "gravel") end
    end end
  end
  return true, "block"
end
function comp.place(side)
  local dx, dy, dz = offs(side)
  local x, y, z = R.x + dx, R.y + dy, R.z + dz
  local st = slots[R.sel]
  local there = get(x, y, z) -- (water and lava are replaceable: ItemBlock.onItemUse -> World.mayPlace)
  if not st or st.tool or there and not passable(there) or not adj(x, y, z) then tick(1); return false end
  local b = P.bounds
  if P.claim and (x < b.minX or x > b.maxX or z < b.minZ or z > b.maxZ) then S.refused = (S.refused or 0) + 1; tick(10); return false end -- (the claim of somebody else)
  local as = st.item == "minecraft:dirt" and "dirt" or st.item == "minecraft:netherrack" and "nether" or st.item == "minecraft:cobblestone" and "filler" or st.item == "granite" and "granite"
  if not as then for n, bl in pairs(BLOCKS) do if (bl.drop or bl.name) == st.item and not bl.fluid and not bl.per and (not as or n < as) and st.item ~= P.notBlock then as = n end end end -- (stone of a mod; P.notBlock = an item that only looks like a block)
  if not as then tick(1); return false end
  st.n = st.n - 1; if st.n == 0 then slots[R.sel] = nil end
  if there then S.plugged = (S.plugged or 0) + 1 end
  put(x, y, z, as); OWN = OWN or {}; OWN[x .. "," .. y .. "," .. z] = true; S.placed = (S.placed or 0) + 1; tick(10); return true
end
function comp.count(s) local st = slots[s or R.sel]; return st and st.n or 0 end
function comp.space(s) return 64 - comp.count(s) end
function comp.select(s) call(); if s then R.sel = s end; return R.sel end
function comp.inventorySize() call(); return P.slots end
function comp.durability() call(); if not equipped then return nil, "no tool equipped" end; return equipped.damage and 1 - equipped.damage / 3000 or 0.9 end
function comp.drop(side)
  local st = slots[R.sel]
  if st and P.chestMax and R.x == 0 and R.y == 0 and R.z == 0 and side == 3 and R.d == 2 then -- the chest holds only so many stacks
    if (S.chestItems or 0) >= P.chestMax * 64 then tick(1); return false end
    S.chestItems = (S.chestItems or 0) + st.n
  end
  if st and not st.tool then
    slots[R.sel] = nil
    local home, good = R.x == 0 and R.y == 0 and R.z == 0 and side == 3 and R.d == 2, USEFUL[st.item] -- (the chest is behind the dock)
    if P.saved then -- P.keep = the robot's keep list, P.saved = the items that have to go home because of it
      if P.saved[st.item] ~= nil then good = P.saved[st.item] end
      if home and P.saved[st.item] then S.savedHome = (S.savedHome or 0) + st.n end
    end
    local f = home and (good and "chestUseful" or st.item == "modgeo:oil_bed" and "chestUnknown" or "chestJunk") or (good and "thrownUseful" or "thrownJunk")
    if P.noThrow and not home then S.refused = (S.refused or 0) + 1; slots[R.sel] = st; tick(12); return true end -- a server that forbids it gives the items back
    S[f] = (S[f] or 0) + st.n
    if not home and S.throwAt ~= S.swings then -- how many swings since it last threw something?
      if S.throwAt then S.clears = (S.clears or 0) + 1; if S.swings - S.throwAt <= 4 then S.hasty = (S.hasty or 0) + 1 end end
      S.throwAt = S.swings
    end
    if not home then S.thrown = (S.thrown or 0) + 1; throw(st.item, st.n, side) end
    tick(12); return true
  end
  tick(1); return false
end
function comp.name() return "SIM" end

local robot = {
  name = comp.name, inventorySize = comp.inventorySize, select = comp.select, count = comp.count, space = comp.space, durability = comp.durability,
  detect = function() return comp.detect(3) end, detectUp = function() return comp.detect(1) end, detectDown = function() return comp.detect(0) end,
  swing = function(f, s) return comp.swing(3, f, s) end, swingUp = function(f, s) return comp.swing(1, f, s) end, swingDown = function(f, s) return comp.swing(0, f, s) end,
  forward = function() return comp.move(3) end, back = function() return comp.move(2) end, up = function() return comp.move(1) end, down = function() return comp.move(0) end,
  turnLeft = function() return comp.turn(false) end, turnRight = function() return comp.turn(true) end,
  drop = function() return comp.drop(3) end, dropUp = function() return comp.drop(1) end, dropDown = function() return comp.drop(0) end, placeDown = function() return comp.place(0) end, placeUp = function() return comp.place(1) end, place = function() return comp.place(3) end,
}

local yaw = P.yaw or 0
local function w2l(wx, wz)
  if yaw == 0 then return wx, wz elseif yaw == 1 then return wz, -wx elseif yaw == 2 then return -wx, -wz end
  return -wz, wx
end
local geo = {
  scan = function(x, z, y, w, d, h, ign)
    call(); S.scans = S.scans + 1; use("eScan", 10 * (P.cost or 1))
    y, w, d, h = y or -32, w or 1, d or 1, h or 64
    if w * d * h > 64 then error("volume too large") end
    if math.max(math.abs(x), math.abs(x + w - 1), math.abs(z), math.abs(z + d - 1), math.abs(y), math.abs(y + h - 1)) > 32 then error("location out of bounds") end
    local out = {}
    for iy = 0, h - 1 do for iz = 0, d - 1 do for ix = 0, w - 1 do
      local lx, lz = w2l(x + ix, z + iz)
      local k = get(R.x + lx, R.y + y + iy, R.z + lz)
      if P.loadR and math.max(math.abs(lx), math.abs(lz)) > P.loadR then k = nil end -- not loaded by the server: looks like air
      local v = 0
      if lx == 0 and lz == 0 and y + iy == 0 then v = 2 + 0 -- the robot itself is a block
      elseif k then
        local dist = math.sqrt((x + ix) ^ 2 + (z + iz) ^ 2 + (y + iy) ^ 2)
        v = BLOCKS[k].h + (rnd() * 2 - 1) / 33 * dist * 2
      end
      out[#out + 1] = v
    end end end
    return out
  end,
  analyze = function(side)
    call(); use("eAnalyze", 10 * (P.cost or 1)); S.analyzes = (S.analyzes or 0) + 1
    local dx, dy, dz = offs(side)
    local k = get(R.x + dx, R.y + dy, R.z + dz)
    if not k then return { name = "minecraft:air", hardness = 0 } end
    return { name = BLOCKS[k].name, hardness = BLOCKS[k].h, harvestTool = BLOCKS[k].tool, metadata = BLOCKS[k].level or 0 }
  end,
}
local ic = {
  equip = function()
    call(); S.equips = S.equips + 1
    local st = slots[R.sel]
    if st and not st.tool then return false end
    slots[R.sel] = equipped and { tool = equipped, n = 1 } or nil
    equipped = st and st.tool or nil
    return true
  end,
  getStackInInternalSlot = function(s)
    call()
    local st = slots[s or R.sel]
    if not st then return nil end
    if st.tool then
      local lvl = P.speed and not P.plain and math.floor(math.sqrt(math.max(0, P.speed - 9)) + 0.5) or 0 -- diamond 8 + level^2 + 1
      return { name = st.tool.name, label = st.tool.label, size = 1, damage = st.tool.damage or 100, maxDamage = 3000,
        enchantments = lvl > 0 and { { name = "enchantment.unbreaking", label = "Unbreaking III", level = 3 }, { name = "enchantment.digging", label = "Efficiency", level = lvl } } or nil }
    end
    return { name = st.item, label = st.item, size = st.n, damage = 0, maxDamage = 0 }
  end,
  getInventorySize = function(side)
    call()
    local dx, dy, dz = offs(side)
    local k = get(R.x + dx, R.y + dy, R.z + dz)
    if k == "chest" or k == "steelchest" or P.chest == false and side == 3 and R.d == 2 then return 54 end
    return nil, "no inventory"
  end,
}

-- Navigation Upgrade: the dock is at world 1000,64,-200, +X looks to world direction P.yaw
local function l2w(x, z)
  if yaw == 0 then return x, z elseif yaw == 1 then return -z, x elseif yaw == 2 then return -x, -z end
  return z, -x
end
local WP = { 5, 3, -9 } -- P.nav = "waypoint": outside the map, a Waypoint block stands here (local coordinates)
local navUp = {
  findWaypoints = function()
    tick(10)
    if P.nav ~= "waypoint" then return {} end
    local wx, wz = l2w(WP[1] - R.x, WP[3] - R.z)
    return { { position = { wx, WP[2] - R.y, wz }, redstone = 0, label = "", address = "aaaa-bbbb" } }
  end,
  getPosition = function() call(); if P.nav == "waypoint" then return nil, "out of range" end; local x, z = l2w(R.x, R.z); return 1000.5 + x, 64.5 + R.y, -199.5 + z end,
  getFacing = function() call(); return ({ [0] = 5, [1] = 3, [2] = 4, [3] = 2 })[(R.d + yaw) % 4] end,
}

-------------------------------------------------------------------------------
-- OpenOS shims
local comps = { robot = comp, inventory_controller = ic }
if P.geo then comps.geolyzer = geo end
if P.nav then comps.navigation = navUp end
local component = setmetatable({ isAvailable = function(n) return comps[n] ~= nil end }, { __index = comps })
local computer = {
  shutdown = function() S.off = (S.off or 0) + 1; S.offAt = R.x .. "," .. R.y .. "," .. R.z .. " with " .. math.floor(energy); S.crashed = true; error("SIM: switched off", 0) end,
  uptime = function() return S.ticks / 20 end, energy = function() return energy end, maxEnergy = function() return maxE end,
  freeMemory = function() return P.mem or 200000 end, address = function() return "sim" end, beep = function(f, d) assert(f >= 20 and f <= 2000, "beep frequency"); S.beeps = (S.beeps or 0) + 1; tick(1 + math.ceil(d * 20)) end,
}
local ui = { size = function() return 50, 16 end, header = function() tick(2) end, batteryPct = function() return math.floor(energy / maxE * 100) end }
for _, n in ipairs({ "init", "text", "dimText", "box", "hline", "menuRow", "progressBar", "footer", "setBuildLabel", "setMessageHandler", "cleanup", "clear", "badge" }) do
  ui[n] = function() return true end
end
function ui.light(red, dark)
  if dark ~= S.dark then S.dark = dark; tick(3); if dark then S.blinks = (S.blinks or 0) + 1 end end
  red = red and true or false; if S.red ~= red then S.red, S.redAt, S.redBlinks = red, S.ticks, S.blinks or 0; tick(3); S.log[#S.log + 1] = red and "[RED]" or "[YELLOW]" end
end
local phase, phaseAt, blinksAt = "INIT", 0, 0
S.phases = {}
function ui.text(_, _, str) -- telemetry line "Tool : ... St:<STATE>" tells which phase the time belongs to
  local st = tostring(str):match("St:(.+)$")
  if st and st ~= phase then
    if S.red == false and energy < maxE * 0.17 then S.err = "LOW CHARGE WITHOUT RED LIGHT in " .. st end
    if st == "TO CHARGER" then S.flights = (S.flights or "") .. string.format("%d%s ", math.floor(energy / maxE * 100), (S.why or "?"):sub(1, 1)) end -- "43L" = with 43 %, after "Low battery"
    if st == "TO CHARGER" then S.trips = (S.trips or 0) + 1; tripAt = tripAt or S.ticks; S.lowest = math.min(S.lowest or maxE, energy)
    elseif phase == "TO CHARGER" then S.arrive = math.min(S.arrive or maxE, math.floor(energy)) end
    if st == "CLEANUP" then -- what the lanes of this layer left standing
      for x = b.minX, b.maxX do for z = b.minZ, b.maxZ do for y = R.y - 1, R.y + 1 do
        local k = get(x, y, z)
        if k and k ~= "bedrock" and k ~= "locked" and not passable(k) and y <= P.yMax and y > P.yMin + 5 then S.behind = (S.behind or 0) + 1 end
      end end end
    end
    if (phase == "TO CHARGER" or phase == "TO HOME") and S.red then
      local t, n = S.ticks - math.max(phaseAt, S.redAt), (S.blinks or 0) - math.max(blinksAt, S.redBlinks)
      if t > 120 and n < t / 60 then S.err = "LOW CHARGE WITHOUT BLINKING in " .. phase .. ": " .. n .. " in " .. t end
    end
    S.phases[phase] = (S.phases[phase] or 0) + S.ticks - phaseAt
    phase, phaseAt, blinksAt = st, S.ticks, S.blinks or 0
  end
end
local seenLog = {}
function ui.dimText(_, _, str) -- robot's own log lines
  str = tostring(str)
  if str:sub(1, 2) == "> " and not seenLog[str] then seenLog[str] = true; S.why = str:match("Home: (.+)") or S.why; S.log[#S.log + 1] = str:sub(3) .. " @" .. R.x .. "," .. R.y .. "," .. R.z end
end
local finished, resumed = false, false
local awayDone = false
local function newTools() if P.wearAll then for _, t in pairs(TOOLS) do t.damage = nil end end end
local ASKS = { ["RETURN BLOCKED"] = true, ["CHEST MISSING"] = true, ["TOOL ALERT"] = true, ["NO ROUTE TO CHARGER"] = true, ["CHEST FULL"] = true, ["NOT ENOUGH ENERGY"] = true, ["JOB ABORTED"] = true }
local function comeBack()
  awayDone = true; energy = math.max(energy, P.recharge or 0)
  for _, w in ipairs(P.walls or {}) do for x = w[1], w[4] do for y = w[2], w[5] do for z = w[3], w[6] do set(x, y, z, false) end end end end
  P.chestMax = nil; P.chargerDead = nil; if P.squatFrom then set(CH[1], CH[2], CH[3], false); P.squatFrom = nil end; for _, t in pairs(TOOLS) do t.damage = nil end end
function ui.modal(title, lines, buttons, countdown, opts)
  if #S.log < 400 then S.log[#S.log + 1] = "[modal] " .. title .. " " .. table.concat(lines or {}, " / ") end
  if P.away and ASKS[title] and not awayDone then -- P.away = the player sleeps until this tick, then he puts everything right
    local till = countdown and S.ticks + countdown * 20 or math.huge
    S.waits = (S.waits or 0) + 1
    if title == "JOB ABORTED" then S.gaveUp = true end
    while S.ticks < P.away and S.ticks < till do
      tick(100, 0.2)
      if opts and opts.stop and opts.stop() then return 0 end
    end
    if S.ticks >= P.away then comeBack() end
    if title ~= "JOB ABORTED" then return 1 end
  end
  if title == "JOB ABORTED" or title == "TASKS COMPLETE" then finished = true end
  if title == "RESUME TASK" and P.lateTools and not equipped then giveTools() end
  if title == "WALLED IN" then S.walledIn = true; return P.startOut and 3 or 1 end
  if title:find("PICKAXE") or title:find("TOOL") and P.lateTools then S.asked = true; return P.wider and 2 or 1 end
  if title == "TOOL ALERT" and P.wearAll then newTools(); S.newTools = (S.newTools or 0) + 1; return 1 end
  if title == "TOOL ALERT" and P.wear then TOOLS.excavator.damage = nil; S.newTools = (S.newTools or 0) + 1; return 1 end
  if title == "RETURN BLOCKED" or title == "CHEST MISSING" or title == "TOOL ALERT" or title == "NO ROUTE TO CHARGER" or title == "CHEST FULL" then return 2 end
  return 1
end
local pulls = 0
function ui.waitKey(t)
  tick(math.max(1, math.floor((t or 0) * 20)), 0.1)
  if finished then return "q" end
  pulls = pulls + 1
  if P.keyAt and pulls == P.keyAt then S.keySent = S.ticks; return P.key end
  if S.keySent and P.key ~= "h" and pulls > P.keyAt and t and t >= 0.5 and not S.keyDone then S.keyDone = true; return "enter" end
  return nil
end
SIMSAY = function(t) S.say = (S.say or "") .. "\n   " .. t .. " at " .. R.x .. "," .. R.y .. "," .. R.z .. " dir " .. R.d .. " t " .. math.floor(S.ticks / 20) end
local env = setmetatable({}, { __index = _G })
env.os = setmetatable({ sleep = function(t) tick(math.max(1, math.floor((t or 0) * 20)), 0.1) end }, { __index = os })
-- Mock disk (open/write/close are direct = free, remove/rename cost a tick)
local disk = {}
local function ser(v)
  if type(v) ~= "table" then return type(v) == "string" and string.format("%q", v) or tostring(v) end
  local o = {}
  for k, x in pairs(v) do o[#o + 1] = "[" .. ser(k) .. "]=" .. ser(x) end
  return "{" .. table.concat(o, ",") .. "}"
end
local fsys = {
  exists = function(p) return disk[p] ~= nil or (p:match("^/maxim/(%a+)%.lua$") and P.files[p:match("(%a+)%.lua$")] ~= nil) end, path = function() return nil end, makeDirectory = function() end,
  size = function(p) return disk[p] and #disk[p] or 0 end,
  remove = function(p) tick(1); disk[p] = nil; return true end,
  rename = function(a, c) tick(1); disk[c] = disk[a]; disk[a] = nil; return true end,
}
local function open(p, mode)
  if mode == "rb" then -- the start check reads the last bytes of every program file
    local n = p:match("^/maxim/(%a+)%.lua$")
    local src = P.files[n == "digger" and "main" or n] or n and "return M\n"
    return src and { seek = function() return true end, read = function() return src:sub(-9) end, close = function() end } or nil
  end
  if mode == "r" then if not disk[p] then return nil end local at = 1; return { close = function() end, read = function(_, how)
    if how ~= "*l" then return disk[p] end
    local a, z = disk[p]:find("[^\n]*", at)
    if at > #disk[p] then return nil end
    at = z + 2; return disk[p]:sub(a, z)
  end } end
  disk[p] = ""; if p:find("%.tmp$") then S.saves = (S.saves or 0) + 1 end
  return { write = function(_, s) disk[p] = disk[p] .. s end, flush = function() end, close = function() end }
end
if CH then
  local x, z = l2w(CH[1], CH[3])
  disk["/maxim/places.txt"] = string.format("P charger %d %d %d %d\n", 1000 + x, 64 + CH[2], -200 + z, P.nav and 0 or 1)
  if P.nav == "waypoint" then
    x, z = l2w(CH[1] - WP[1], CH[3] - WP[3])
    disk["/maxim/places.txt"] = string.format("P charger %d %d %d aaaa-bbbb\n", x, CH[2] - WP[2], z)
  end
  if P.onBlock then set(CH[1], CH[2], CH[3], "stone") end -- the saved spot is the charger block itself
  if not P.nav then P.job.world = { x = 1000, y = 64, z = -200, dir = yaw } end
end
if P.keep then disk["/maxim/digger_keep.lua"] = "return " .. ser(P.keep) end
if P.job then disk["/maxim/digger_state.lua"] = "return " .. ser(P.job) end
local loaded = {
  robot = robot, component = component, computer = computer, sides = { down = 0, up = 1, back = 2, front = 3, right = 4, left = 5 }, os = env.os,
  filesystem = fsys, serialization = { serialize = ser }, ui = ui,
  updater = { promptIfAvailable = function() return false end, localVersion = function() return { label = "SIM" } end },
}
env.package = { path = "", loaded = loaded }
function env.require(n)
  if loaded[n] ~= nil then return loaded[n] end
  local src = P.files[n]
  if not src then error("module '" .. n .. "' not found") end
  local fn = assert(load(src, "@" .. n, "t", env))
  local m = fn(); loaded[n] = m or true
  return loaded[n]
end
env.dofile = function() return { label = "SIM" } end
env.loadfile = function(p) return load(P.files[p:match("(%a+)%.lua$")] or "return 1", "=" .. p) end
env.io = { open = open, stderr = { write = function(_, s) S.err = s end } }
local cfgMod = env.require("config"); cfgMod.hasHoverUpgrade = P.hover and true or false
local nv = env.require("nav")
local dump = nv.dumpToChest
nv.dumpToChest = function(...) if R.x ~= 0 or R.y ~= 0 or R.z ~= 0 then S.err = (S.err or "") .. " DUMP AWAY FROM HOME " .. R.x .. "," .. R.y .. "," .. R.z end; S.homeTrips = S.homeTrips + 1; return dump(...) end

-- Track true position vs. what nav believes
local mainFn = assert(load(P.files.main, "@main", "t", env))
local ok, err = pcall(mainFn)
if S.crashed then -- reboot: fresh modules, same world and disk, auto-resume
  S.crashed, S.rebooted, S.err = false, true, nil
  if S.off and P.away then S.ticks = math.max(S.ticks, P.away); comeBack(); energy = math.max(energy, P.recharge or 0) end -- the player finds it switched off
  if not disk["/maxim/digger_state.lua"] and not disk["/maxim/digger_state.lua.tmp"] then finished = true end -- the job was already done: it waits in the menu
  S.crashPose = R.x .. "," .. R.y .. "," .. R.z
  S.believed = nv.pos.x .. "," .. nv.pos.y .. "," .. nv.pos.z; S.log[#S.log + 1] = "[POWER CUT] at " .. S.crashPose
  for _, n in ipairs({ "tools", "tasks", "nav", "radar", "state", "config", "loot", "charger", "autopilot", "miner", "fluid" }) do loaded[n] = nil end
  env.require("config").hasHoverUpgrade = P.hover and true or false
  nv = env.require("nav")
  ok, err = pcall(assert(load(P.files.main, "@main", "t", env)))
end
if not ok then S.err = tostring(err) end

S.phases[phase] = (S.phases[phase] or 0) + S.ticks - phaseAt
local ps = {}
for k, v in pairs(S.phases) do ps[#ps + 1] = string.format("%s %.1f", k, v / 1200) end
table.sort(ps); S.phase = table.concat(ps, " | ")
MAX_TICKS = math.huge
S.wetNow = 0
local function wet() -- fluid inside the area: blocks, and how many of them are sources
  local n, src, first = 0, 0, nil
  for x = b.minX, b.maxX do for z = b.minZ, b.maxZ do for y = P.checkLo or P.yMin, P.yMax do
    local bl = BLOCKS[get(x, y, z) or ""]
    if bl and bl.fluid then n = n + 1; if bl.level == 0 then src = src + 1; first = first or x .. "," .. y .. "," .. z .. "=" .. bl.fluid end end
  end end end
  return n, src, first
end
S.wetNow = wet()
do local t = S.ticks; for _ = 1, 400 do if fqMin == math.huge then break end; S.ticks = S.ticks + 5; flowAll() end; S.ticks = t end
S.wet, S.springs, S.wetAt = wet()
local left, leftOre, total = 0, 0, 0; local hist = {}
local yLo = P.yMin
for x = b.minX, b.maxX do for z = b.minZ, b.maxZ do for y = P.checkLo or yLo, P.yMax do
  local k = get(x, y, z)
  if k and not passable(k) and k ~= "bedrock" and k ~= "locked" and k ~= "filler" and not BLOCKS[k].dock and not (OWN and OWN[x .. "," .. y .. "," .. z]) then
    left = left + 1; local hk = k .. "@" .. y; hist[hk] = (hist[hk] or 0) + 1; if y == P.checkLo then S.floor = (S.floor or 0) + 1 end
    if S.sample == nil then S.sample = x .. "," .. y .. "," .. z .. "=" .. k end
    if k == "iron" or k == "coal" or k == "copper" then leftOre = leftOre + 1 end
  end
end end end
local hs = {}; for k, n in pairs(hist) do hs[#hs + 1] = k .. "x" .. n end; table.sort(hs); S.hist = table.concat(hs, " ")
S.left, S.leftOre = left, leftOre
S.missed = env.package.loaded.miner and env.package.loaded.miner.missed
S.noStone = true -- nothing on board that could be put into the middle of a stone 3x3
for i = 1, P.slots do
  local st = slots[i]
  if st and (st.item == "minecraft:cobblestone" or st.item == "minecraft:netherrack" or st.item == "granite") then S.noStone = false end
end
if P.profile then
  local function top(t, m) local o = {}; for k2, n in pairs(t) do o[#o + 1] = { k2, n } end; table.sort(o, function(a, c) return a[2] > c[2] end)
    local s = {}; for i = 1, math.min(m, #o) do s[i] = string.format("%5.1f%% %s", o[i][2] / S.ticks * 100, o[i][1]) end return table.concat(s, "\n") end
  S.prof, S.pcat = top(PROF, 45), top(PCAT, 20)
end
S.poseOk = (nv.pos.x == R.x and nv.pos.y == R.y and nv.pos.z == R.z and nv.dir == R.d)
S.home = (R.x == 0 and R.y == 0 and R.z == 0)
S.bat, S.at = math.floor(energy), R.x .. "," .. R.y .. "," .. R.z
return S
