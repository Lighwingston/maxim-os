"""Run DIGGER against the offline simulator.  python tests/digger_sim.py [--src DIR] [--lua 52|53] [--stress]"""
import argparse, concurrent.futures as cf, importlib, pathlib, time

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent

def bounds(origin, w, l):
    x = (0, w - 1) if origin.startswith("bot") else (-(w - 1), 0)
    z = (0, l - 1) if origin.endswith("left") else (-(l - 1), 0)
    if origin == "center":
        x = (-((w - 1) // 2), -((w - 1) // 2) + w - 1); z = (-((l - 1) // 2), -((l - 1) // 2) + l - 1)
    return dict(minX=x[0], maxX=x[1], minZ=z[0], maxZ=z[1])

def totable(L, v):
    if isinstance(v, dict): return L.table_from({k: totable(L, x) for k, x in v.items()})
    if isinstance(v, (list, tuple)): return L.table_from([totable(L, x) for x in v])
    return v

def run(sc):
    sc = {k: v for k, v in sc.items() if v is not None}
    src, luav = pathlib.Path(sc.pop("src")), sc.pop("lua", "53")
    L = importlib.import_module("lupa.lua" + luav).LuaRuntime()
    w, l, d = sc.pop("w"), sc.pop("l"), sc.pop("depth")
    origin, mode = sc.pop("origin", "bot_left"), sc.pop("mode", "quarry")
    h, vert = sc.pop("h", 6), sc.pop("vert", "down")
    task = dict(mode=mode, width=w, length=l, height=h, startY=sc.pop("startY", 0), vertical=vert, origin=origin,
                aoeMode=sc.pop("aoe", "auto"), stepY=3, trashJunk=sc.pop("trash", True))
    job = dict(queue=[task], activeIdx=1, passIdx=1, laneIdx=0, stepIdx=0, trips=0, blocksDug=0, active=True, atHome=True)
    files = {n: (src / "digger" / f"{n}.lua").read_text(encoding="utf-8") for n in ("config", "tools", "tasks", "nav", "radar", "state", "main", "loot", "keep", "charger", "miner", "fluid") if (src / "digger" / f"{n}.lua").exists()}
    if (src / "lib/autopilot.lua").exists(): files["autopilot"] = (src / "lib/autopilot.lua").read_text(encoding="utf-8")
    files["sound"] = (src / "lib/sound.lua").read_text(encoding="utf-8")
    p = dict(seed=1, terrain="normal", geo=True, tools=["hammer", "excavator"], slots=32, bedrock=mode == "quarry", yaw=1)
    p.update(sc)
    sy = task["startY"]
    ylo, yhi = (-d, sy - 1) if mode == "quarry" else ((sy, sy + h - 1) if vert == "up" else (sy - h, sy - 1))
    p.update(bounds=bounds(origin, w, l), depth=d, yMin=ylo, yMax=yhi, job=job, files=files)
    if mode == "quarry": p["checkLo"] = -d + 5
    fn = L.eval("function(src, p) return assert(load(src, '@sim', 't'))(p) end")
    t = time.time()
    r = fn((HERE / "digger_sim.lua").read_text(encoding="utf-8"), totable(L, p))
    out = {k: v for k, v in r.items() if isinstance(v, (int, float, str, bool))}
    out["geo"] = p["geo"]
    out["log"] = list(r["log"].values()); out["wall"] = time.time() - t
    return out

BASE = dict(w=16, l=16, depth=40)
SUITE = [
    ("16x16 geo normal", {}),
    ("16x16 geo caves", dict(terrain="caves")),
    ("16x16 NO geo", dict(geo=False)),
    ("16x16 geo fluxbore", dict(tools=["fluxbore"])),
    ("16x16 mod blocks", dict(terrain="mods")),
    ("16x16 mod blocks, keep all", dict(terrain="mods", trash=False)),
    ("15x15 pure stone", dict(w=15, l=15, terrain="pure")),
    ("16x16 wild surface", dict(terrain="wild", depth=20)),
    ("16x16 wild, NO geo", dict(terrain="wild", depth=20, geo=False)),
    ("32x32x20 geo", dict(w=32, l=32, depth=20, slots=48)),
]

# Robustness matrix: every case must end at the dock, in bounds, with nothing left (geolyzer + matching tools).
def stress():
    out = []
    add = lambda n, **o: out.append((n, o))
    for i, (w, l) in enumerate([(1, 1), (1, 9), (2, 7), (3, 3), (3, 8), (4, 4), (4, 9), (9, 4), (5, 5), (6, 7), (7, 10), (10, 13), (21, 6)]):
        add(f"quarry {w}x{l}", wider=min(w, l) < 3, w=w, l=l, depth=22, yaw=i % 4, seed=i + 2, terrain="caves" if i % 2 else "normal")
    for i, (n, o) in enumerate([("quarry 1x9", dict(w=1, l=9, depth=22)), ("quarry 2x7", dict(w=2, l=7, depth=22)), ("quarry 1x1", dict(w=1, l=1, depth=22)), ("room h2 y-5", dict(w=8, l=8, depth=30, mode="room", h=2, startY=-5)),
                                ("room up h1", dict(w=9, l=7, depth=8, mode="room", h=1, vert="up", solidUp=16)), ("aoe forced 1x1", dict(w=8, l=8, depth=20, aoe="1x1"))]):
        add(n + " with 1x1 tools", tools=["hammer", "excavator", "pickaxe", "shovel"], seed=40 + i, yaw=i % 4, **o)
        add(n + " with a 1x1 pickaxe", tools=["excavator", "hammer", "pickaxe"], seed=45 + i, yaw=i % 4, **o)
        add(n + " refused", seed=48 + i, sealed=True, **o)
    for i, o in enumerate(["bot_left", "bot_right", "top_left", "top_right", "center"]):
        add(f"origin {o}", w=11, l=8, depth=26, origin=o, yaw=(i + 1) % 4, seed=20 + i, loose=o == "center")
        add(f"origin {o} startY-7", w=9, l=8, depth=30, origin=o, startY=-7, yaw=i % 4, seed=30 + i)
        add(f"origin {o} caves nogeo", w=10, l=9, depth=26, origin=o, geo=False, terrain="caves", seed=40 + i, loose=True)
    for h in range(1, 12):
        add(f"room down h{h}", w=9, l=7, depth=30, mode="room", h=h, seed=50 + h, yaw=h % 4)
        add(f"room down h{h} y-5", wider=h < 3, w=8, l=8, depth=30, mode="room", h=h, startY=-5, seed=60 + h, yaw=h % 4)
        add(f"room up h{h}", wider=h < 3, w=9, l=7, depth=8, mode="room", h=h, vert="up", solidUp=16, open=[[1, 0, 0], [1, 0, 1]] if h > 2 else [], seed=70 + h, yaw=h % 4)
    for sd in range(1, 13): add(f"caves seed{sd}", w=12, l=12, depth=36, terrain="caves", seed=100 + sd, yaw=sd % 4)
    for sd in range(1, 5): add(f"no chest seed{sd}", w=10, l=10, depth=24, chest=False, seed=120 + sd, yaw=sd % 4)
    add("pickaxe 1x1", w=8, l=8, depth=20, tools=["pickaxe"], loose=False)
    add("aoe forced 1x1", wider=True, w=8, l=8, depth=20, aoe="1x1")
    add("hammer only", w=9, l=9, depth=20, tools=["hammer"])
    add("16 slots 20k battery", w=16, l=16, depth=40, slots=16, energy=20000)
    add("hover upgrade", w=16, l=16, depth=40, hover=True)
    add("nether", w=12, l=12, depth=30, terrain="nether")
    add("falling gravel", w=12, l=12, depth=30, falling=True, seed=9)
    add("obstacles on top", w=12, l=12, depth=24, obstacles=True, seed=3)
    add("trash junk", w=12, l=12, depth=30, trash=True, slots=16)
    for k, n in (("p", "pause"), ("h", "abort"), ("space", "hold")):
        for at in (20, 77, 150): add(f"{n} @{at}", w=12, l=12, depth=24, key=k, keyAt=at, loose=(k == "h"))
    for i in range(12): add(f"power cut #{i}", w=12, l=11, depth=26, terrain="caves" if i % 2 else "normal", crashAt=700 + 1171 * i, yaw=i % 4, seed=200 + i, slots=16)
    for sd in range(12): add(f"mod blocks seed{sd}", w=9 + sd, l=20 - sd, depth=30, terrain="mods", seed=300 + sd, yaw=sd % 4, slots=16 if sd % 2 else 32, locked=sd % 3 == 0, crashAt=9000 if sd % 4 == 3 else None)
    for sd in range(1, 9): add(f"wild surface seed{sd}", w=9 + sd, l=19 - sd, depth=20, terrain="wild", seed=500 + sd, yaw=sd % 4, crashAt=5000 if sd % 4 == 3 else None, slots=16 if sd % 2 else 32)
    for i in range(8): add(f"ravine #{i}", w=10 + i, l=18 - i, depth=34, terrain="wild" if i % 2 else "normal", ravine=(12, 16, 22, 27)[i % 4], mode="room" if i > 4 else "quarry", h=8, seed=520 + i, yaw=i % 4, crashAt=6000 if i % 3 == 2 else None)
    for i in range(10): add(f"islands #{i}", w=(80, 30, 47, 64, 20)[i % 5], l=(24, 41, 33, 9, 70)[i % 5], depth=24, terrain="islands", ground=(9, 5, 14)[i % 3], mode="quarry" if i % 4 == 3 else "room", h=(9, 5, 14)[i % 3], per=(260, 900)[i % 2], origin=("bot_left", "bot_right", "top_left", "top_right", "center")[i % 5], seed=560 + i, yaw=i % 4, slots=48, crashAt=2500 if i % 3 == 1 else None, hover=i % 2 == 0)
    add("islands, half the area not loaded", w=70, l=30, depth=24, terrain="islands", mode="room", h=9, loadR=18, seed=7, slots=48)
    add("solid, half the area not loaded", w=60, l=12, depth=14, mode="room", h=6, loadR=18, seed=8, slots=48)
    add("islands remote charger", w=60, l=40, depth=24, terrain="islands", mode="room", h=9, energy=20000, nav=True, charger=[-20, 0, 2], seed=9, remote=True, slots=48)
    for i, t in enumerate(["wild", "mods", "normal", "wild"]): add(f"slow swings (water) {t} #{i}", w=14, l=12, depth=26, terrain=t, wetAt=5 + i * 9, seed=600 + i, yaw=i, geo=i < 3, loose=i == 3)
    for i, t in enumerate(["wild", "mods"]): add(f"excavator wears out {t}", w=16, l=16, depth=26, terrain=t, wear=9, seed=610 + i)
    # ground below the dock: the robot must stand in the middle of the wall; animals in the way; servers with other energy costs
    for i, (w, l) in enumerate([(14, 12), (24, 9), (50, 14), (9, 45)]):
        add(f"ground 1 lower {w}x{l}", w=w, l=l, depth=16, terrain="plain", low=1, mode="room", h=7, seed=620 + i, yaw=i, slots=48, centred=True)
        add(f"ground 2 lower {w}x{l}", w=w, l=l, depth=16, terrain="plain", low=2, mode="room", h=8, seed=630 + i, yaw=i, slots=48, centred=True, origin=("top_left", "bot_right")[i % 2])
        add(f"hills quarry {w}x{l}", w=w, l=l, depth=16, terrain="plain", low=i % 3, hill=i, seed=640 + i, yaw=i, slots=48, crashAt=(None, 900, 260, 3000)[i])
        add(f"animals {w}x{l}", w=w, l=l, depth=16, terrain="plain", hill=1, mode="room", h=6, mob=130 + i * 40, seed=650 + i, yaw=i, slots=48)
        add(f"energy costs x{i % 3 + 1} {w}x{l}", w=w, l=l, depth=16, terrain=("wild", "plain")[i % 2], mode="room", h=6, cost=i % 3 + 1, energy=30000, seed=660 + i, yaw=i, slots=48, nav=True, charger=[-14, 0, 3] if i % 2 else None)
    for i, lw in enumerate((3, 4, 5, 7)): add(f"ground {lw} lower", w=15, l=20, depth=18, terrain="plain", low=lw, mode=("quarry", "room")[i % 2], h=13, seed=680 + i, yaw=i, slots=48, centred=i % 2 == 1, crashAt=(None, 200, None, 1500)[i])
    for i, cut in enumerate((None, 60, 200, 311, 420)):
        add(f"deep pit, charger trip, cut {cut}", w=14, l=9, depth=34, seed=78599, yaw=3, lua="52", energy=30000, nav=False, onBlock=True, charger=[-15, 5, 23], geo=True, slots=16, crashTrip=cut, maxTicks=45000)
        add(f"deep pit, 45 down {i}", w=9 + i, l=8, depth=45, terrain=("caves", "normal")[i % 2], seed=690 + i, yaw=i % 4, slots=16, energy=30000, crashAt=(9000, 11000, 13000, 15000, 12000)[i])
    add("small battery, energy x3, far charger", w=44, l=28, depth=16, terrain='wild', ground=7, mode='room', h=3, energy=20000, slots=16, seed=4055, yaw=1, cost=3, nav=True, charger=[-28, 0, -15], maxTicks=250000)
    add("small battery, energy x3, big area", w=50, l=40, depth=16, terrain="caves", mode="room", h=6, energy=20000, cost=3, seed=699, slots=48, maxTicks=250000)
    add("stripe over a cave", w=53, l=10, depth=17, terrain="caves", mode="room", h=4, origin="bot_right", seed=65616, yaw=3, slots=48, lua="52")
    add("stripe over a cave, big", w=42, l=38, depth=26, terrain="caves", mode="room", h=4, origin="center", seed=74869, yaw=1, slots=16)
    add("room h3 on low ground", w=12, l=12, depth=16, terrain="plain", low=2, mode="room", h=3, seed=670, slots=48)
    add("ravine no geo", w=14, l=14, depth=34, ravine=20, geo=False, loose=True)
    add("wild surface fluxbore", w=12, l=12, depth=20, terrain="wild", tools=["fluxbore"], seed=5)
    add("wild surface no geo", w=12, l=12, depth=20, terrain="wild", geo=False, loose=True)
    add("wild room", w=11, l=10, depth=20, mode="room", h=8, terrain="wild", seed=6)
    add("mod blocks fluxbore", w=12, l=12, depth=30, terrain="mods", tools=["fluxbore"], seed=5)
    add("mod blocks no geo", w=12, l=12, depth=30, terrain="mods", geo=False, loose=True, locked=True)
    add("mod blocks room", w=12, l=9, depth=30, mode="room", h=7, terrain="mods", locked=True, seed=8)
    add("keep everything", w=12, l=12, depth=30, trash=False)
    # Remote charger behind walls, small battery: must fly there, charge, come back, never touch a wall
    wall = [[-6, 0, -12, -6, 6, 12]]
    house = [[-14, 0, -6, -14, 4, 6], [-24, 0, -6, -24, 4, 6], [-24, 0, -6, -14, 4, -6], [-23, 0, 6, -16, 4, 6], [-15, 2, 6, -15, 4, 6], [-24, 4, -6, -14, 4, 6]]
    box = house + [[-15, 0, 6, -15, 1, 6]]
    for i, (n, o) in enumerate([("open field", {}), ("wall", dict(walls=wall)), ("house with a door", dict(walls=house)), ("wall no geo", dict(walls=wall, geo=False, loose=True)),
        ("house no geo", dict(walls=house, geo=False, sealed=True)), ("F3 coordinates", dict(walls=wall, nav=False)), ("waypoint instead of map", dict(walls=wall, nav="waypoint")), ("waypoint across the pit", dict(charger=[34, -0, 6], nav="waypoint")),
        ("spot is the charger block", dict(walls=wall, onBlock=True)), ("spot is the block, F3", dict(nav=False, onBlock=True, walls=house)), ("across the pit", dict(charger=[34, 0, 6])), ("on a roof", dict(charger=[-20, 5, 0], walls=house)),
        ("hover", dict(walls=wall, hover=True)), ("walled in", dict(walls=box, sealed=True)), ("walled in no geo", dict(walls=box, sealed=True, geo=False)), ("far", dict(charger=[-70, 3, 25], walls=wall, energy=24000))]):
        for mem in (None, 70000): add(f"charger {n}" + (", little RAM" if mem else ""), **{**dict(w=18, l=16, depth=36, energy=20000, nav=True, charger=[-20, 0, 2], yaw=i % 4, seed=400 + i, remote=True, mem=mem), **o})
    for i in range(12): add(f"charger power cut #{i}", w=18, l=16, depth=36, energy=20000, nav=(True, False, "waypoint")[i % 3], charger=[-20, 0, 2], walls=house, yaw=i % 4, seed=420 + i, crashTrip=5 + i * 113, remote=True)
    add("lua 5.2", lua="52", w=10, l=10, depth=30, terrain="caves", seed=5)
    add("48x48 (beyond scan range)", w=48, l=48, depth=14, slots=48)
    # The robot stands in a corner between two walls, and gets its tools only after the program has started
    side = dict(bot_left=[-7, 0, -20, 20, 6, -1], bot_right=[-7, 0, 1, 20, 6, 7], top_left=[-20, 0, -20, 7, 6, -1], top_right=[-20, 0, 1, 7, 6, 7])
    for i, (o, wl) in enumerate(side.items()):
        for yaw in range(4): add(f"corner {o} yaw{yaw}", w=9 + yaw, l=12 - i, depth=14, origin=o, walls=[[-7, 0, -20, -1, 6, 20] if o[:3] == "bot" else [1, 0, -20, 7, 6, 20], wl], chest=False, yaw=yaw, lateTools=yaw % 2 == 0, speed=(8, 34)[i % 2], seed=700 + i * 4 + yaw)
    # What is thrown out comes back, or the server does not allow throwing
    for i, (n, o) in enumerate([("merges", dict(back="merge")), ("merges into 127", dict(back="merge", stackMax=127)), ("all of it", dict(back="all")), ("not allowed", dict(noThrow=True, junkHome=True))]):
        for sl in (16, 48): add(f"junk comes back: {n}, {sl} slots", w=14, l=13, depth=30, slots=sl, seed=720 + i, yaw=i, speed=(8, 34)[sl == 48], **o)
    # The keep list of the robot: an id, one variant of a block, a whole type, and nothing but the ids
    std, cob, dirt, grav = dict(ore=True, other=True), "minecraft:cobblestone", "minecraft:dirt", "minecraft:gravel"
    for i, (n, keep, saved) in enumerate([("one id", dict(types=std, ids=[cob]), {cob: True}), ("a name of any mod", dict(types=std, ids=["dirt"]), {dirt: True}), ("a whole mod", dict(types=std, ids=["minecraft:*"]), {cob: True, dirt: True, grav: True}),
            ("type stone", dict(types=dict(std, stone=True), ids=[]), {cob: True, "granite": True}), ("type soil", dict(types=dict(std, soil=True), ids=[]), {dirt: True, grav: True}),
            ("only the ids", dict(types={}, ids=["minecraft:iron_ore"]), {"minecraft:iron_ore": True, "minecraft:coal": False, "thermalfoundation:ore": False})]):
        add(f"keep list: {n}", w=14, l=11, depth=30, slots=(16, 32)[i % 2], keep=keep, saved=saved, yaw=i % 4, speed=(8, 34)[i % 2], seed=760 + i)
    # The dock stands in solid rock: with two blocks free the robot starts by itself, without any it asks. DIG ANYWAY may
    # break at most 5 blocks outside. Chest and charger stay, also where they stand inside the task
    for i, org in enumerate(("bot_left", "bot_right", "top_left", "top_right")):
        x, z = 1 if org[:3] == "bot" else -1, 1 if org[4:] == "left" else -1
        for v, vert in enumerate((dict(vert="up", solidUp=16), dict(sunk=True))):
            o = dict(w=9, l=7 + v, depth=16, mode="room", h=6, origin=org, seed=780 + i + v, yaw=(i + v) % 4, **vert)
            add(f"dock in rock, {org}, {'down' if v else 'up'}", open=[[0, 0, z], [x, 0, z]], **o)
            add(f"dock in rock, {org}, {'down' if v else 'up'}, no geo", open=[[0, 0, z], [x, 0, z]], geo=False, loose=True, **o)
            if not v:
                add(f"dock shut in, {org}", shut=True, **o)
                add(f"dock shut in, {org}, dig anyway", startOut=True, beside=2, **o)
                add(f"charger inside, {org}", open=[[a, b, c] for a in (0, x) for b in (0, 1) for c in (0, z)], dockCharger=([0, 0, z], [0, 1, 0])[i % 2], beside=2, **o)
            else: add(f"charger under the dock, {org}", dockCharger=[0, -1, 0], beside=2, **{**o, "sunk": False})
    for i in range(4): add(f"no bedrock, void below #{i}", w=9 + i, l=11, depth=14 + i, bedrock=False, void=True, seed=840 + i, yaw=i, speed=(8, 34)[i % 2], terrain=("normal", "caves")[i // 2], origin=("bot_left", "center")[i % 2])
    # Many kinds of stone and a dozen ores in a small inventory: throwing after every swing wastes a third of the time
    for i, sl in enumerate((16, 16, 32, 48)): add(f"many kinds, {sl} slots #{i}", w=14 + i, l=13, depth=30, terrain="many", slots=sl, seed=830 + i, yaw=i % 4, back="merge" if i == 1 else None, loose=i == 1) # (things that come back count as dug blocks)
    # The power goes out in the very moment in which a move is refused: is the position still right?
    for i in range(16): add(f"power cut, refused move #{i}", w=11 + i % 5, l=9 + i % 4, depth=26, terrain=("normal", "wild", "caves", "mods")[i % 4], crashRefused=1 + i // 2, geo=i % 2 == 0, loose=i % 2 == 1, speed=(8, 34)[i // 8], yaw=i % 4, seed=800 + i, slots=32)
    # Ores give several items for one block, more with Fortune, and some items come in late or fall down: nothing may be left
    for i, t in enumerate(["normal", "many", "wild", "caves", "mods"] * 2): add(f"Fortune III, {t} #{i}", w=11 + i, l=19 - i, depth=22, terrain=t, fortune=3, late=(None, 0.1)[i // 5], falling=i % 3 == 2, speed=(34, 45)[i % 2], slots=(48, 32)[i % 2], yaw=i % 4, seed=860 + i)
    # A night with nobody there: it may wait, fly to the charger or switch itself off, but never run out of energy
    night = dict(w=20, l=18, depth=30, slots=32, speed=34, fortune=3, nav=True, charger=[-22, 0, 4], energy=20000, away=7 * 72000, maxTicks=1200000, recharge=19000)
    for i, (n, o) in enumerate([("chest full", dict(chestMax=3, trash=False)), ("tools worn", dict(wearAll=4)), ("no power for 3 hours", dict(outFrom=6000, outTo=222000)), ("charger dead", dict(chargerDead=True)), ("charger taken", dict(squatFrom=2000, squatTo=150000)),
            ("no charger", dict(charger=None, nav=False)), ("no charger, no power, chest full", dict(charger=None, nav=False, chestMax=2, trash=False, chargerDead=True)), ("charger too far", dict(charger=[-400, 2, 40])), ("way blocked", dict(walls=box, charger=[-20, 0, 2]))]):
        add(f"night: {n}", **{**night, "seed": 870 + i, "yaw": i % 4, **o})
    # Water and lava, flowing like in the game: springs in the walls, lakes inside and across the border, a pit in the sea.
    # Nothing may be left, also after trips home, a power cut, without blocks on board, or with both kinds meeting
    fl = dict(w=16, l=14, depth=24, speed=34, slots=32)
    for i, (n, o) in enumerate([("spring in the wall", dict(springs=[[0, 16, -7, 6]])), ("springs", dict(springs=[[0, 16, -7, 6], [0, 9, -12, -1], [0, 5, -13, 11]])), ("pond", dict(lakes=[[0, 8, -9, 8, 4, 3, 3, 2]])),
            ("pool in the rock", dict(lakes=[[0, 7, -10, 6, 3, 2, 3]])), ("across the border", dict(lakes=[[0, 15, -8, 8, 4, 2, 4, 2]])), ("cave lake", dict(lakes=[[0, 8, -13, 7, 7, 3, 6, 3]], terrain="caves")), ("at the surface", dict(lakes=[[0, 9, -1, 8, 4, 2, 4]])),
            ("at the shore", dict(lakes=[[0, 20, -1, 8, 7, 5, 30]])), ("room under a lake", dict(mode="room", h=6, startY=-6, lakes=[[0, 8, -3, 7, 5, 3, 4, 1]], terrain="pure")), ("room upwards", dict(mode="room", h=6, vert="up", depth=8, solidUp=16, open=[[1, 0, 0], [1, 0, 1]], springs=[[0, 16, 4, 6], [0, 5, 6, 5]])),
            ("trips home", dict(slots=16, energy=22000, terrain="many", lakes=[[0, 8, -9, 8, 6, 5, 5, 2]])), ("power cut", dict(crashAt=5200, lakes=[[0, 8, -9, 8, 5, 3, 5, 2]])), ("power cut in the lake", dict(crashAt=6600, lakes=[[0, 8, -9, 8, 5, 3, 5, 2]])), ("ordinary tools", dict(speed=None, lakes=[[0, 5, -10, 5, 3, 2, 4, 2]]))]):
        for k in ("water", "lava"): add(f"{k}: {n}", **{**fl, "seed": 910 + i, "yaw": i % 4, "wets": True, **{a: [[k] + e[1:] for e in v] if a in ("lakes", "springs") else v for a, v in o.items()}})
    add("water: pit in the sea", **{**fl, "depth": 16, "seed": 930, "wets": True, "lakes": [["water", 12, -1, 8, 30, 4, 30]]})
    add("water: far charger", **{**fl, "seed": 931, "wets": True, "energy": 20000, "nav": True, "charger": [-20, 0, 2], "lakes": [["water", 8, -9, 8, 6, 5, 5, 2]]})
    add("water and lava meet", **{**fl, "seed": 932, "wets": True, "lakes": [["water", 4, -8, 5, 3, 1, 3, 2], ["lava", 11, -8, 10, 3, 1, 3, 2]]})
    # What it cannot do must not stop it: a server that lets nobody place blocks outside, no geolyzer, little RAM, too few stones
    lake = dict(springs=[["water", 16, -7, 6], ["lava", 16, -13, 3]], lakes=[["water", 14, -9, 8, 5, 3, 5, 2]])
    add("fluids: claim", **{**fl, "seed": 933, "claim": True, **lake})
    add("fluids: claim, sea", **{**fl, "depth": 14, "seed": 934, "claim": True, "lakes": [["water", 12, -1, 8, 30, 4, 30]]})
    add("fluids: no geolyzer", **{**fl, "seed": 935, "geo": False, "loose": True, **lake})
    add("fluids: little RAM", **{**fl, "seed": 936, "mem": 70000, "wets": True, **lake})
    shaft = dict(w=4, l=4, depth=17, speed=None, slots=16, seed=61, energy=60000, lakes=[["water", 0, -1, 0, 9, 5, 9]])
    for i, k in enumerate(("water", "lava")): # hardly any blocks on board and a lake across the border, right where the robot starts
        few = dict(fl, wets=True, speed=34, nav=True, charger=[-20, 0, 2], items=[["minecraft:cobblestone", 2]])
        add(f"fluids: 2 blocks, {k} at the start", **{**few, "seed": 940 + i, "lakes": [[k, 2, -2, 3, 5, 2, 4]]})
        add(f"fluids: 2 blocks, {k} in the way", **{**few, "seed": 942 + i, "yaw": 1, "lakes": [[k, 12, -6, 8, 6, 3, 5, 2]]})
    add("fluids: shaft in the sea", **shaft)
    add("fluids: shaft in the sea, 2 stacks on board", **{**shaft, "wets": True, "items": [["minecraft:cobblestone", 64]] * 2})
    # A remote charger: the robot flies there when the battery is low, not every time it empties its slots
    for i, (t, sl, e) in enumerate([("many", 16, 35000), ("many", 32, 50000), ("mods", 16, 50000), ("normal", 16, 35000), ("many", 16, 80000)]):
        add(f"charger trips, {t} {sl} slots {e // 1000}k", w=22 + i, l=20, depth=34, terrain=t, slots=sl, energy=e, fortune=3, speed=(34, 45)[i % 2], nav=True, charger=[-16 - i * 6, 0, 5], yaw=i % 4, seed=890 + i, maxTicks=300000, frugal=True)
    # Fast tools break soft blocks (Efficiency III = 18, V = 34) or stone too (VI = 45) at once: to the east and west they
    # would cut lengthwise without Shift. plain = the robot cannot see how fast the tool is and has to find out
    for i, (n, o) in enumerate(out[::2]): add(f"{n}, fast", **{**o, "speed": (34, 18, 45)[i % 3]})
    for i, t in enumerate(["normal", "wild", "plain", "nether"] * 2): add(f"unknown speed {t} #{i}", w=16 - i, l=11 + i, depth=22, terrain=t, yaw=i % 4, speed=(34, 45)[i // 4], plain=True, seed=740 + i)
    for i in range(4): add(f"no geo, Navigation Upgrade, fast, yaw{i}", w=12, l=15, depth=22, geo=False, nav=True, loose=True, yaw=i, speed=(34, 18)[i % 2], seed=750 + i)
    for c in range(2000, 10000, 500): add(f"power cut over a ravine, {c}", w=12, l=16, depth=34, ravine=22, seed=522 if c % 1000 else 520, yaw=2, speed=(None, 34)[c // 500 % 4 // 2], crashAt=c) # was the last move done or refused?
    # found with random jobs (0.7.9)
    add("room, lake at the shaft", w=9, l=23, depth=16, terrain="caves", seed=69298, yaw=2, slots=48, speed=34, energy=20000, origin="bot_right", lakes=[["water", 3, -8, -3, 4, 1, 6, 3]], springs=[["water", 7, -7, -3], ["water", 2, -3, -21]], mode="room", h=4, startY=-4, settle=True, wets=True)
    add("room, lava edge", w=9, l=18, depth=21, terrain="many", seed=75162, yaw=1, slots=32, speed=34, energy=20000, origin="bot_left", lakes=[["lava", 0, -7, 14, 1, 3, 3, 3], ["water", 9, -12, 11, 6, 5, 4, 2], ["lava", 3, -12, 19, 1, 5, 2, 0]], springs=[["lava", 5, -13, -1], ["water", 6, -11, 13], ["lava", 1, -4, -1]], mode="room", h=4, startY=-5, settle=True, wets=True)
    add("room, trip home in the water", w=25, l=23, depth=17, terrain="pure", seed=58940, yaw=0, slots=32, speed=18, energy=20000, origin="top_right", lakes=[["water", -17, -8, -20, 2, 1, 3, 2], ["water", -5, -7, -10, 3, 5, 3, 0], ["water", -23, -7, -9, 7, 1, 7, 0]], springs=[["water", -7, -6, -23], ["water", -4, -11, -12]], mode="room", h=8, startY=-2, settle=True, wets=True)
    add("room, shaft past a lake", w=11, l=19, depth=22, terrain="mods", seed=55928, yaw=1, slots=48, speed=34, energy=35000, origin="top_left", lakes=[["water", -7, -6, 7, 7, 2, 6, 3]], nav=True, charger=[-26, 0, 3], mode="room", h=3, startY=-3, settle=True, wets=True)
    add("lake below an open leak", w=20, l=11, depth=19, terrain="many", seed=39605, yaw=2, slots=32, speed=45, energy=60000, origin="bot_left", lakes=[["water", -1, -7, 5, 6, 3, 7, 3], ["water", 4, -7, 9, 5, 3, 6, 3], ["water", 8, -5, 7, 1, 2, 7, 0]], springs=[["water", 14, -10, 7], ["water", 17, -3, 11], ["water", -1, -5, 2]], settle=True, wets=True)
    add("room, corner of the shaft stays, lake", w=18, l=20, depth=25, terrain="caves", seed=57840, yaw=1, slots=32, speed=18, energy=35000, origin="bot_left", lakes=[["water", 19, -7, 9, 4, 4, 7, 3], ["water", 5, -7, 19, 1, 1, 3, 2], ["water", 13, -3, 0, 2, 4, 5, 0]], mode="room", h=6, startY=-4, settle=True)
    add("room, corner of the shaft stays #0", w=20, l=8, depth=30, terrain="many", seed=66075, yaw=3, slots=32, energy=50000, origin="top_right", mode="room", h=8, startY=-7)
    add("room, corner of the shaft stays #1", w=12, l=17, depth=30, terrain="caves", seed=63390, yaw=2, slots=48, speed=34, energy=50000, origin="bot_right", mode="room", h=7, startY=-7)
    add("room, corner of the shaft stays #2", w=15, l=8, depth=30, terrain="caves", seed=7097, yaw=3, slots=32, speed=45, energy=20000, origin="top_left", mode="room", h=5, startY=-7)
    add("room, corner of the shaft stays #3", w=12, l=16, depth=30, terrain="normal", seed=24958, yaw=1, slots=16, speed=18, energy=20000, origin="top_left", mode="room", h=8, startY=-5)
    return out

def r_tools(o): return o.get("tools", ["hammer", "excavator"])

def problems(o, r):
    bad = []
    if not r["poseOk"]: bad.append("POSE")
    if not r["home"]: bad.append("NOT HOME")
    # nothing outside the task, ever - unless the user said so (DIG WIDER, DIG ANYWAY)
    if r["outOfBounds"] > (5 if o.get("startOut") else 0) and not (o.get("wider") and r.get("asked")): bad.append(f"OUT OF BOUNDS {r['outOfBounds']}")
    if o.get("shut"):
        if not r.get("walledIn") or r["dug"] > 9: bad.append("DID NOT ASK")
        return bad
    if r.get("walledIn") and not o.get("startOut"): bad.append("SAID WALLED IN")
    if r.get("dockBroken"): bad.append("BROKE THE CHEST OR THE CHARGER")
    if r.get("asked") and min(o.get("w", 16), o.get("l", 16)) > 2 and not (o.get("mode") == "room" and o.get("h", 9) < 3) and not o.get("aoe") and not o.get("wear"): bad.append("ASKED FOR A PICKAXE")
    if r.get("thrown", 0) > 60 + r["dug"] / (15 if o.get("slots") == 16 else 25): bad.append(f"THREW {r['thrown']} STACKS FOR {r['dug']} BLOCKS")
    if r.get("hasty", 0) > 4 + r["swings"] * (0.08 if o.get("slots") == 16 else 0.01): bad.append(f"THREW RIGHT AFTER A SWING {r['hasty']} TIMES")
    if r.get("turned", 0) > (1 if o.get("startOut") else 0 if r["geo"] or o.get("nav") else 20 if o.get("crashRefused") else 12): bad.append(f"{r['turned']} THIN SLICES") # 3 long, 1 wide, instead of a 3x3
    if r["lost"] > (30 if o.get("back") else 10 if o.get("fortune") and o.get("slots") == 16 else 0): # (more new kinds in one swing than free slots)
        bad.append(f"ITEMS LOST {r['lost']}")
    if r.get("err"): bad.append(str(r["err"])[:300])
    if o.get("saved") and not r.get("savedHome"): bad.append("KEEP LIST: NOTHING CAME HOME")
    if r.get("thrownUseful"): bad.append(f"THREW AWAY {r['thrownUseful']} useful")
    if o.get("trash", True) and not o.get("junkHome") and r.get("chestJunk", 0) > 8: bad.append(f"JUNK IN CHEST {r['chestJunk']}")
    if o.get("sealed"): return bad
    if r.get("dirtWrong", 0) > 8 + r.get("dirt", 0) * 0.15 and len(r_tools(o)) > 1 and ("pickaxe" not in r_tools(o) or "shovel" in r_tools(o)) and r["geo"]: bad.append(f"HAMMER ON DIRT {r['dirtWrong']} of {r['dirt']}")
    if o.get("centred") and r.get("offLow", 0) > 3 + r.get("front", 0) * (0.12 if o.get("speed") else 0.05): bad.append(f"TOO HIGH IN FRONT OF THE WALL {r['offLow']} of {r['front']}")
    if o.get("frugal") and any(int(f[:-1]) >= 40 for f in (r.get("flights") or "").split()): bad.append("FLEW TO THE CHARGER WITH " + r["flights"])
    if "CHEST FULL" in str(r["log"]) and not o.get("chestMax") and not o.get("junkHome") and o.get("back") != "all": bad.append("SAID CHEST FULL")
    if o.get("wets") and (r.get("duped") or 0) > 14: bad.append(f"DUPED {r['duped']}")  # new sources where there was no water
    if o.get("wets") and r["wet"] and not ((o.get("startY") or 0) < 0 and not r["springs"]): bad.append(f"WET {r['wet']}, {r['springs']} sources, e.g. {r.get('wetAt')}")  # (a trickle down the shaft into a room is allowed, a source is not)
    if o.get("away") and r.get("lowestE", 0) < 150: bad.append(f"ONLY {r.get('lowestE')} ENERGY LEFT")
    if o.get("wear") and not r.get("newTools"): bad.append("NEVER ASKED FOR A NEW EXCAVATOR")
    if r.get("behind", 0) > 8 and not o.get("loose") and not o.get("ravine") and not o.get("crashAt"): bad.append(f"LEFT {r['behind']} BEHIND UNTIL THE CLEANUP")
    if o.get("remote") and not r.get("charged"): bad.append("NEVER CHARGED")
    if o.get("remote") and r.get("arrive", 99999) < 1000: bad.append(f"ARRIVED WITH {r['arrive']}")
    floor = r.get("floor", 0) if r.get("floor", 0) <= 6 else 0 # a few blocks between the bedrock bumps are not worth a trip
    if r.get("noStone"): floor += 4 # a stone corner without any stone block on board and without a 1x1 tool: impossible
    if o.get("locked"): floor += 2 # a corner right next to an unbreakable block
    floor += o.get("beside", 0) # right beside the chest or the charger only a 1x1 tool can work
    if o.get("void"): floor += o["w"] * o["l"] * 5 # the floor stays
    if r["dug"] > 2000: floor = max(floor, 1) # one block of thousands
    if r["left"] > floor and not o.get("loose"): bad.append(f"LEFT {r['left']}: {r.get('hist', '')[:120]} e.g. {r.get('sample')}")
    return bad

def fmt(name, r):
    s = r["ticks"] / 20
    flags = [] if r["poseOk"] and r["home"] else ["POSE/HOME!"]
    if r["outOfBounds"]: flags.append(f"OOB={r['outOfBounds']}")
    if r["lost"]: flags.append(f"LOST={r['lost']}")
    if r.get("err"): flags.append("ERR " + str(r["err"])[:400])
    return (f"{name:<28}{s/60:6.1f} min {r['dug']/max(1,s):4.1f} blk/s  {r['eUsed']/max(1,r['dug']):5.2f} E/blk ({r['eUsed']/1000:5.1f}k: move {r['eMove']/max(1,r['eUsed'])*100:2.0f}% look {(r['eScan']+r['eAnalyze'])/max(1,r['eUsed'])*100:2.0f}% turn {r['eTurn']/max(1,r['eUsed'])*100:2.0f}%) "
            f"mv {r['moves']:4} turn {r['turns']:4} scan {r['scans']:4}+{r.get('analyzes',0):<4} sw {r['swings']:4} b/sw {r['dug']/max(1,r['swings']):3.1f} 1x1 {r.get('sneaky',0):3} trips {r['homeTrips']:2} left {r['left']:3} {' '.join(flags)}")

if __name__ == "__main__":
    ap = argparse.ArgumentParser(); ap.add_argument("--src", default=str(ROOT / "src")); ap.add_argument("--lua", default="53")
    ap.add_argument("--stress", action="store_true"); ap.add_argument("--jobs", type=int, default=8); a = ap.parse_args()
    if a.stress:
        cases, fails = stress(), 0
        size = lambda o: -o.get("w", 16) * o.get("l", 16) * o.get("depth", 40) # big ones first: no core waits for them at the end
        with cf.ProcessPoolExecutor(a.jobs) as ex:
            sub = {n: ex.submit(run, {**BASE, "src": a.src, "lua": a.lua, "maxTicks": 160000, **{k: v for k, v in o.items() if k not in ("loose", "remote", "sealed", "wets")}}) for n, o in sorted(cases, key=lambda c: size(c[1]))}
            assert len(sub) == len(cases), "scenario names must be unique"
            futs = [(n, o, sub[n]) for n, o in cases]
            for n, o, f in futs:
                r = f.result(); bad = problems(o, r)
                if bad and r.get("cutWhileRefused") and not r["geo"]: print(f"known limit: {n}: power cut exactly during a refused move over a cave -> {bad[0]}"); continue
                if bad: fails += 1; print(fmt(n, r)[:150] + "\n    -> " + "; ".join(bad) + "\n       " + str(r["log"][1:4]))
        print(f"{len(cases) - fails}/{len(cases)} scenarios passed"); raise SystemExit(fails > 0)
    with cf.ProcessPoolExecutor(6) as ex:
        futs = [(n, ex.submit(run, {**BASE, **o, "src": a.src, "lua": a.lua})) for n, o in SUITE]
        for n, f in futs: print(fmt(n, f.result()), flush=True)
