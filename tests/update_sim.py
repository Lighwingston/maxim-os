"""Installing, updating and repairing, on OpenOS's own file libraries (taken from the OpenComputers jar) with simulated drives.
python tests/update_sim.py [--jar FILE]     Tries a full disk, a floppy taken out and a power cut at every single moment."""
import argparse, concurrent.futures as cf, glob, pathlib, re, subprocess, sys, zipfile
import lupa.lua52 as L52, lupa.lua53 as L53

ROOT = pathlib.Path(__file__).resolve().parent.parent
JARS = "C:/Users/*/McSkill/clients/Hitech1122jvm21/mods/OpenComputers-*.jar"
OS_BASE = "assets/opencomputers/loot/openos/"
OPENOS = 386228 + 512 * 192  # what OpenOS itself takes on the drive

LUA = r'''
local P = ...  -- openos = { path -> source }, web(path) -> source | nil
local W = { ops = 0, cut = nil, pull = nil, out = {}, modal = {}, online = false }
local function op(d)
  W.ops = W.ops + 1
  if W.cut and W.ops >= W.cut then W.cut = nil; error({ power = true }) end
  if d.floppy and W.pull and W.ops >= W.pull then d.gone = true end
  if d.gone then error("no such component", 0) end
end
local function clean(p) return (tostring(p):gsub("^/+", ""):gsub("/+$", "")) end
function W.drive(addr, kb, floppy)
  local d = { address = addr, files = {}, dirs = {}, extra = 0, floppy = floppy, h = {} }
  local function used() local n = d.extra; for _, s in pairs(d.files) do n = n + #s + 512 end for _ in pairs(d.dirs) do n = n + 512 end return n end
  local cap = kb * 1024
  d.used = used
  function d.spaceUsed() op(d); return used() end
  function d.spaceTotal() op(d); return cap end
  function d.isReadOnly() op(d); return false end
  function d.getLabel() return addr end
  function d.exists(p) op(d); p = clean(p); return p == "" or d.files[p] ~= nil or d.dirs[p] ~= nil end
  function d.isDirectory(p) op(d); p = clean(p); return p == "" or d.dirs[p] ~= nil end
  function d.size(p) op(d); return #(d.files[clean(p)] or "") end
  function d.lastModified() return 0 end
  function d.makeDirectory(p) op(d); if cap - used() < 512 then return nil, "not enough space" end; d.dirs[clean(p)] = true; return true end
  function d.list(p) op(d); p = clean(p); local r = {}; for f in pairs(d.files) do local n = f:match("^" .. p .. "/([^/]+)$"); if n then r[#r + 1] = n end end return r end
  function d.remove(p) op(d); p = clean(p); local was = d.files[p] ~= nil or d.dirs[p] ~= nil; d.files[p] = nil; d.dirs[p] = nil; return was end
  function d.rename(a, b) op(d); a, b = clean(a), clean(b); if d.files[b] or not d.files[a] then return false end; d.files[b] = d.files[a]; d.files[a] = nil; return true end
  function d.open(p, mode)
    op(d); p = clean(p); mode = mode or "r"
    if mode:sub(1, 1) == "r" then if not d.files[p] then return nil, "file not found" end
    else if not d.files[p] and cap - used() < 512 then return nil, "not enough space" end; d.files[p] = "" end
    local h = #d.h + 1; d.h[h] = { p = p, at = 0 }; return h
  end
  function d.read(h, n) op(d); h = d.h[h]; local s = d.files[h.p]; if h.at >= #s then return nil end
    local r = s:sub(h.at + 1, h.at + math.min(n, 2048)); h.at = h.at + #r; return r end
  function d.write(h, s) op(d); h = d.h[h]; if cap - used() < #s then return nil, "not enough space" end; d.files[h.p] = d.files[h.p] .. s; return true end
  function d.seek(h, whence, o) op(d); h = d.h[h]; local s = #d.files[h.p]; local a = (whence == "end" and s or whence == "cur" and h.at or 0) + o; if a < 0 then return nil, "invalid position" end; h.at = a; return a end
  function d.close(h) op(d); return true end
  return d
end

-- Starts the computer: fresh libraries, drives { root, floppy or nil }. run(path, args...) executes a program file.
function W.boot(root, floppy, isRobot)
  local env, loaded = {}, {}
  for k, v in pairs(_G) do env[k] = v end
  env._G = env
  local list = { [root.address] = "filesystem" }
  if floppy and not floppy.gone then list[floppy.address] = "filesystem" end
  local component = {
    list = function() return list end, proxy = function(a) return a == root.address and root or floppy end,
    isAvailable = function(n) return n == "robot" and isRobot or n == "internet" and W.online end,
  }
  loaded.component = component
  loaded.unicode = { sub = string.sub, len = string.len }
  loaded.computer = { uptime = function() return W.ops / 20 end, freeMemory = function() return 65536 end, totalMemory = function() return 393216 end,
    shutdown = function() error({ reboot = true }) end }
  loaded.shell = { resolve = function(p) return p end, parse = function(...)
    local a, o = {}, {}; for _, v in ipairs({ ... }) do local n = v:match("^%-%-(.+)"); if n then o[n] = true else a[#a + 1] = v end end; return a, o end }
  loaded.internet = { request = function(url)
    local s = P.web(url); local i = 0; if not s then error("404", 0) end
    return function() op(root); i = i + 1; local c = s:sub(i * 4096 - 4095, i * 4096); return #c > 0 and c or nil end end }
  env.checkArg = function() end
  env.print = function(...) local t = table.pack(...); for i = 1, t.n do t[i] = tostring(t[i]) end; W.out[#W.out + 1] = table.concat(t, " ") end
  env.os = setmetatable({ sleep = function() end }, { __index = os }); loaded.os = env.os
  local lib = {}
  local function src(p) if P.openos[p] then return P.openos[p] end
    local f = env.io.open(p, "rb"); if not f then return nil, "file not found: " .. p end
    local t = {}; while true do local c = f:read(2048); if not c then break end; t[#t + 1] = c end; f:close(); return table.concat(t) end
  env.loadfile = function(p) local s, e = src(p); if not s then return nil, e end; return load(s, "=" .. p, "t", env) end
  env.dofile = function(p) local f, e = env.loadfile(p); if not f then error(e, 0) end; return f() end
  env.package = { path = "", loaded = loaded, delay = function(l, file)
    local mt = {}; function mt.__index(t, k) mt.__index = nil; env.dofile(file); return t[k] end
    if l.internal then setmetatable(l.internal, mt) end; setmetatable(l, mt) end }
  loaded.package = env.package
  function env.require(n)
    if loaded[n] ~= nil then return loaded[n] end
    local f, e = env.loadfile(P.openos["/lib/" .. n .. ".lua"] and "/lib/" .. n .. ".lua" or "/maxim/" .. n .. ".lua")
    if not f then error("error loading module '" .. n .. "': " .. tostring(e), 0) end
    loaded[n] = f(n) or true; return loaded[n]
  end
  env.io = { stderr = { write = function(_, ...) W.out[#W.out + 1] = table.concat({ ... }) end } }
  local fs = env.require("filesystem")
  env.package.delay(fs, "/lib/core/full_filesystem.lua") -- as OpenOS does while booting
  env.io.open = function(p, mode) local s, e = fs.open(p, mode); if not s then return nil, e end; return env.require("buffer").new(mode, s) end
  local cut, pull = W.cut, W.pull; W.cut, W.pull = nil, nil -- no mishap while OpenOS itself starts
  fs.mount(root, "/")
  if floppy and list[floppy.address] then fs.mount(floppy, "/mnt/" .. floppy.address) end
  W.cut, W.pull = cut, pull
  local ui = setmetatable({ size = function() return 50, 16 end, modal = function(t, l) W.modal[#W.modal + 1] = t .. ": " .. table.concat(l, " "); return 1 end },
    { __index = function() return function() end end })
  local sound = setmetatable({}, { __index = function() return function() end end })
  local M = { env = env, fs = fs, ui = ui, sound = sound }
  local function guard(f, ...)
    local r = table.pack(pcall(f, ...))
    if r[1] then return "ok", r[2] end
    if type(r[2]) == "table" then return r[2].power and "power cut" or "reboot" end
    return "crash", tostring(r[2])
  end
  function M.run(p, ...) local f, e = env.loadfile(p); if not f then return "crash", e end; return guard(f, ...) end
  function M.text(s, ...) local f, e = load(s, "=program", "t", env); if not f then return "crash", e end; return guard(f, ...) end
  -- boot.lua offers the update; then the digger starts (only up to the point where all its modules are loaded)
  function M.start()
    local st, e = guard(function() env.require("updater").promptIfAvailable(ui, sound) end)
    if st == "reboot" or st == "power cut" then return st, e end -- (after an error in boot.lua, .shrc goes on with digger.lua)
    loaded.updater = nil; loaded.ui = ui; loaded.sound = sound
    local s; st, s = guard(src, "/maxim/digger.lua"); if st ~= "ok" then return st, s end
    s = s:gsub("local ui = require%(\"ui\"%).*", "")
    local f; f, e = load(s .. " return 'started'", "=digger", "t", env); if not f then return "crash", e end
    st, e = guard(f); if st ~= "ok" then return st, e end
    if e ~= "started" then return "stopped", W.out[#W.out] end
    W.cut, W.pull = nil, nil
    if not (fs.exists("/maxim/boot.lua") and fs.exists("/maxim/version.lua")) then return "crash", "boot or version missing" end
    for _, n in ipairs({ "updater", "ui", "sound", "net", "state", "tools", "tasks", "nav", "loot", "miner", "fluid", "radar", "autopilot", "charger", "remote" }) do
      local c; st, c = guard(function() local g, e2 = env.loadfile("/maxim/" .. n .. ".lua"); if not g then error(e2, 0) end end)
      if st ~= "ok" then return st, c end
    end
    return "started"
  end
  return M
end
return W
'''

def openos(jar):
    z = zipfile.ZipFile(jar)
    return {"/" + n: z.read(OS_BASE + n).decode() for n in ("lib/filesystem.lua", "lib/core/full_filesystem.lua", "lib/buffer.lua", "lib/core/full_buffer.lua")}

def sources(rev=None):
    if not rev: return {str(p.relative_to(ROOT / "src")).replace("\\", "/"): p.read_text(encoding="utf-8") for p in (ROOT / "src").rglob("*.lua")}
    names = subprocess.run(["git", "ls-tree", "-r", "--name-only", rev, "src"], cwd=ROOT, capture_output=True, text=True, check=True).stdout.split()
    return {n[4:]: subprocess.run(["git", "show", f"{rev}:{n}"], cwd=ROOT, capture_output=True, encoding="utf-8", check=True).stdout for n in names if n.endswith(".lua")}

def strip(t): return "\n".join(s for s in (l.strip() for l in t.split("\n")) if s and not s.startswith("--")) + "\n"

def installed(src, role=None):
    out = {}
    for s, d, r, k in re.findall(r'src = "([^"]+)",\s*dst = "/([^"]+)",\s*roles = \{([^}]*)\}(, keep\w* = true)?', src["lib/updater.lua"]):
        if s in src and (not role or role + " = true" in r): out[d] = src[s] if k else strip(src[s])
    return out

class Sim:
    def __init__(self, jar_files, web, lua="53"):
        self.L = (L52 if lua == "52" else L53).LuaRuntime(unpack_returned_tuples=True)
        self.broken = 0
        def serve(url):
            s = web.get(url.split("/src/")[1].split("?")[0])
            if s and self.broken: self.broken -= 1; s = s[:len(s) * 2 // 3]
            return s
        self.W = self.L.eval("function(s, p) return assert(load(s, '=harness', 't'))(p) end")(LUA, self.L.table_from({"openos": self.L.table_from(jar_files), "web": serve}))
    def drive(self, addr, kb, files, floppy=False, extra=0):
        d = self.W.drive(addr, kb, floppy); d.extra = extra
        for p, t in files.items():
            d.files[p] = t
            if "/" in p: d.dirs[p.rsplit("/", 1)[0]] = True
        return d
    def out(self): return " | ".join(self.W.out.values())
    def modal(self): return " | ".join(self.W.modal.values())

def content(d): return {k: v for k, v in d.files.items()}
def pair(r): return r if isinstance(r, tuple) else (r, None)

JOB = {"maxim/digger_state.lua": "return {active=true}", "maxim/role.lua": 'return "digger"\n', "maxim/config.lua": "return { mine = 1 }\n"}

def fault(args):
    """One update with one mishap, then the robot is started again with the floppy in. Returns what went wrong, or None."""
    jar_files, now, old, kind, at, lua = args
    s = Sim(jar_files, now, lua); new = installed(now, "digger")
    robot = s.drive("aaa", 1024, {**installed(old, "digger"), **JOB}, extra=OPENOS)
    flop = s.drive("fff", 512, installed(now), True)
    if kind == "pull": s.W.pull = at
    else: s.W.cut = at
    seen = []
    for n in range(8):
        st, why = pair(s.W.boot(robot, flop, True).start()); seen.append((st, why))
        if s.W.pull and flop.gone: flop.gone = None; s.W.pull = None  # the player puts it back in
        elif st == "started": break
    else: return kind, at, "never starts: " + str(seen[-1])
    bad = [k for k, v in new.items() if k != "maxim/config.lua" and robot.files[k] != v]
    if bad and seen[-1][0] == "started" and robot.files["maxim/version.lua"] == new["maxim/version.lua"]: return kind, at, "mixed files " + str(bad)
    if robot.files["maxim/config.lua"] != JOB["maxim/config.lua"] or robot.files["maxim/digger_state.lua"] != JOB["maxim/digger_state.lua"]: return kind, at, "lost the settings or the job"
    if any(st == "crash" and "/maxim/digger.lua" not in str(e) for st, e in seen) and kind == "cut": return kind, at, "crash " + str(seen)
    return None

def main():
    ap = argparse.ArgumentParser(); ap.add_argument("--jar"); ap.add_argument("--jobs", type=int, default=8); a = ap.parse_args()
    jar = a.jar or (glob.glob(JARS) or sys.exit("OpenComputers jar not found, use --jar"))[0]
    J, now = openos(jar), sources(); prev, first = sources("66ab7ba"), sources("09a0fce")
    new, fails = installed(now, "digger"), 0
    def check(name, ok, info=""):
        nonlocal fails; fails += not ok; print(("ok    " if ok else "FAIL  ") + name + (": " + str(info) if info else ""))
    def same(d, want): return all(d.files[k] == v for k, v in want.items() if "config" not in k)

    # The crash of BUILD 0.7.1: updated by 0.6.2, the floppy is taken out while miner.lua is copied / the disk is full
    p71 = installed(prev, "digger"); half = {**p71, "maxim/miner.lua": p71["maxim/miner.lua"][:28672]}
    s = Sim(J, prev); r = s.drive("aaa", 1024, {**{k: v for k, v in p71.items() if "miner" not in k}, **JOB}, extra=OPENOS)
    left = 1024 * 1024 - r.used(); r.extra = r.extra + left - 512 - 28672 - 100
    f = s.drive("fff", 512, installed(prev), True); st = pair(s.W.boot(r, f, True).start())
    check("0.7.1 with a full disk gives the crash from the screenshot", len(r.files["maxim/miner.lua"]) == 28672 and "miner.lua:668: <name> or '...' expected near <eof>" in str(st[1]), st)

    for lua in ("53", "52"):
        # That robot, with a floppy written by the new installer
        s = Sim(J, now, lua); s.W.online = True; f = s.drive("fff", 512, {}, True); pc = s.drive("ccc", 2048, {}, extra=OPENOS)
        st = pair(s.W.boot(pc, f, False).text(now["tools/install.lua"])); check(f"Lua {lua}: installer writes the floppy", st[0] == "ok" and same(f, installed(now)), s.out()[-60:])
        st = pair(s.W.boot(pc, f, False).text(now["tools/install.lua"], "--local", "--complex")); check("installer sets up COMPLEX", st[0] == "ok" and same(pc, installed(now, "complex")), s.out()[-60:])
        s.W.online = False
        r = s.drive("aaa", 1024, {**half, **JOB}, extra=OPENOS); a1 = pair(s.W.boot(r, f, True).start()); a2 = pair(s.W.boot(r, f, True).start())
        check("damaged 0.7.1 robot: update at boot", (a1[0], a2[0]) == ("reboot", "started") and same(r, new) and r.files["maxim/config.lua"] == JOB["maxim/config.lua"], (a1, a2))
        r = s.drive("aaa", 1024, {**installed(first, "digger"), **JOB}, extra=OPENOS); a1 = pair(s.W.boot(r, f, True).start()); a2 = pair(s.W.boot(r, f, True).start())
        check("0.6.2 robot: update at boot, missing file added", (a1[0], a2[0]) == ("reboot", "started") and same(r, new), (a1, a2))
        r = s.drive("aaa", 1024, {}, extra=OPENOS); st = pair(s.W.boot(r, f, True).run("/mnt/fff/deploy.lua")); a2 = pair(s.W.boot(r, None, True).start())
        check("deploy.lua on an empty robot", a2[0] == "started" and same(r, new), s.out()[-50:])
        # Full disk
        r = s.drive("aaa", 1024, {**half, **JOB}, extra=OPENOS); r.extra = r.extra + 1024 * 1024 - r.used() - 3000
        a1 = pair(s.W.boot(r, f, True).start()); a2 = pair(s.W.boot(r, f, True).start()); check("damaged robot with a full disk says so", a2[0] == "stopped" and "Disk full" in a2[1], a2[1])
        before = content(r); st = pair(s.W.boot(r, f, True).run("/mnt/fff/deploy.lua")); check("deploy.lua on a full disk changes nothing", content(r) == before and "Disk full" in s.out().split("DEPLOY")[-1], s.out()[-60:])
        r.extra = OPENOS; a1 = pair(s.W.boot(r, f, True).start())
        if a1[0] == "reboot": a1 = pair(s.W.boot(r, f, True).start()) # (the main program itself was cut off)
        check("after making room it repairs itself", a1[0] == "started" and same(r, new), a1)
        # Bad line
        s.W.online = True; s.broken = 2; f2 = s.drive("fff", 512, {}, True); f2.files["maxim/version.lua"] = None
        st = pair(s.W.boot(pc, f2, False).text("local u = dofile('/maxim/updater.lua'); print(u.download(nil, nil, '/mnt/fff', false, function() end))")); check("cut off downloads are repeated", same(f2, installed(now)), st)
    # A mishap at every single moment of an update from 0.7.2 on
    older = dict(now); older["lib/version.lua"] = re.sub(r"build = \d+", "build = 1", now["lib/version.lua"]); older["digger/miner.lua"] = prev["digger/miner.lua"]; older["digger/nav.lua"] = first["digger/nav.lua"]
    s = Sim(J, now); r = s.drive("aaa", 1024, {**installed(older, "digger"), **JOB}, extra=OPENOS); f = s.drive("fff", 512, installed(now), True)
    for _ in range(2): s.W.boot(r, f, True).start()
    jobs = [(J, now, older, k, i, "53") for k in ("pull", "cut") for i in range(1, s.W.ops + 1)]
    with cf.ProcessPoolExecutor(a.jobs) as ex: bad = [x for x in ex.map(fault, jobs, chunksize=40) if x]
    check(f"{len(jobs)} updates with the floppy taken out or a power cut", not bad, bad[:3] and f"{len(bad)} bad, e.g. {bad[:3]}")
    print("ALL OK" if not fails else f"{fails} FAILED"); return fails

if __name__ == "__main__": sys.exit(1 if main() else 0)
