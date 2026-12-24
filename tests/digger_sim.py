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
    sc = dict(sc)
    src, luav = pathlib.Path(sc.pop("src")), sc.pop("lua", "53")
    L = importlib.import_module("lupa.lua" + luav).LuaRuntime()
    w, l, d = sc.pop("w"), sc.pop("l"), sc.pop("depth")
    origin, mode = sc.pop("origin", "bot_left"), sc.pop("mode", "quarry")
    h, vert = sc.pop("h", 6), sc.pop("vert", "down")
    task = dict(mode=mode, width=w, length=l, height=h, startY=sc.pop("startY", 0), vertical=vert, origin=origin,
                aoeMode=sc.pop("aoe", "auto"), stepY=3, trashJunk=sc.pop("trash", False))
    job = dict(queue=[task], activeIdx=1, passIdx=1, laneIdx=0, stepIdx=0, trips=0, blocksDug=0, active=True, atHome=True)
    files = {n: (src / "digger" / f"{n}.lua").read_text(encoding="utf-8") for n in ("config", "tools", "tasks", "nav", "radar", "state", "main")}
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
    out["log"] = list(r["log"].values()); out["wall"] = time.time() - t
    return out

BASE = dict(w=16, l=16, depth=40)
SUITE = [
    ("16x16 geo normal", {}),
    ("16x16 geo caves", dict(terrain="caves")),
    ("16x16 NO geo", dict(geo=False)),
    ("16x16 geo fluxbore", dict(tools=["fluxbore"])),
    ("15x15 pure stone", dict(w=15, l=15, terrain="pure")),
    ("32x32x20 geo", dict(w=32, l=32, depth=20, slots=48)),
]

# Robustness matrix: every case must end at the dock, in bounds, with nothing left (geolyzer + matching tools).
def stress():
    out = []
    add = lambda n, **o: out.append((n, o))
    for i, (w, l) in enumerate([(1, 1), (1, 9), (2, 7), (3, 3), (3, 8), (4, 4), (4, 9), (9, 4), (5, 5), (6, 7), (7, 10), (10, 13), (21, 6)]):
        add(f"quarry {w}x{l}", w=w, l=l, depth=22, yaw=i % 4, seed=i + 2, terrain="caves" if i % 2 else "normal")
    for i, o in enumerate(["bot_left", "bot_right", "top_left", "top_right", "center"]):
        add(f"origin {o}", w=11, l=8, depth=26, origin=o, yaw=(i + 1) % 4, seed=20 + i, loose=o == "center")
        add(f"origin {o} startY-7", w=9, l=8, depth=30, origin=o, startY=-7, yaw=i % 4, seed=30 + i)
        add(f"origin {o} caves nogeo", w=10, l=9, depth=26, origin=o, geo=False, terrain="caves", seed=40 + i, loose=True)
    for h in range(1, 12):
        add(f"room down h{h}", w=9, l=7, depth=30, mode="room", h=h, seed=50 + h, yaw=h % 4)
        add(f"room down h{h} y-5", w=8, l=8, depth=30, mode="room", h=h, startY=-5, seed=60 + h, yaw=h % 4)
        add(f"room up h{h}", w=9, l=7, depth=8, mode="room", h=h, vert="up", solidUp=16, seed=70 + h, yaw=h % 4)
    for sd in range(1, 13): add(f"caves seed{sd}", w=12, l=12, depth=36, terrain="caves", seed=100 + sd, yaw=sd % 4)
    for sd in range(1, 5): add(f"no chest seed{sd}", w=10, l=10, depth=24, chest=False, seed=120 + sd, yaw=sd % 4)
    add("pickaxe 1x1", w=8, l=8, depth=20, tools=["pickaxe"], loose=False)
    add("aoe forced 1x1", w=8, l=8, depth=20, aoe="1x1")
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
    add("lua 5.2", lua="52", w=10, l=10, depth=30, terrain="caves", seed=5)
    add("48x48 (beyond scan range)", w=48, l=48, depth=14, slots=48)
    return out

def problems(o, r):
    bad = []
    if not r["poseOk"]: bad.append("POSE")
    if not r["home"]: bad.append("NOT HOME")
    if r["outOfBounds"]: bad.append(f"OUT OF BOUNDS {r['outOfBounds']}")
    if r["lost"]: bad.append(f"ITEMS LOST {r['lost']}")
    if r.get("err"): bad.append(str(r["err"])[:300])
    if r["left"] and not o.get("loose"): bad.append(f"LEFT {r['left']}: {r.get('hist', '')[:120]} e.g. {r.get('sample')}")
    return bad

def fmt(name, r):
    s = r["ticks"] / 20
    flags = [] if r["poseOk"] and r["home"] else ["POSE/HOME!"]
    if r["outOfBounds"]: flags.append(f"OOB={r['outOfBounds']}")
    if r["lost"]: flags.append(f"LOST={r['lost']}")
    if r.get("err"): flags.append("ERR " + str(r["err"])[:400])
    return (f"{name:<28}{s/60:6.1f} min {r['dug']/s:5.1f} blk/s  mv {r['moves']:5} blkd {r['blockedMoves']:4} turn {r['turns']:4} "
            f"sw {r['swings']:5} calls {r['calls']:5} trips {r['homeTrips']:2} left {r['left']:4} (ore {r['leftOre']}) {' '.join(flags)}")

if __name__ == "__main__":
    ap = argparse.ArgumentParser(); ap.add_argument("--src", default=str(ROOT / "src")); ap.add_argument("--lua", default="53")
    ap.add_argument("--stress", action="store_true"); a = ap.parse_args()
    if a.stress:
        cases, fails = stress(), 0
        with cf.ProcessPoolExecutor(8) as ex:
            futs = [(n, o, ex.submit(run, {**BASE, "src": a.src, "lua": a.lua, **{k: v for k, v in o.items() if k != "loose"}})) for n, o in cases]
            for n, o, f in futs:
                r = f.result(); bad = problems(o, r)
                if bad: fails += 1; print(fmt(n, r)[:150] + "\n    -> " + "; ".join(bad) + "\n       " + str(r["log"][1:4]))
        print(f"{len(cases) - fails}/{len(cases)} scenarios passed"); raise SystemExit(fails > 0)
    with cf.ProcessPoolExecutor(6) as ex:
        futs = [(n, ex.submit(run, {**BASE, **o, "src": a.src, "lua": a.lua})) for n, o in SUITE]
        for n, f in futs: print(fmt(n, f.result()), flush=True)
