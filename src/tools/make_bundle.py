"""Build single-paste OpenOS Lua installers (<= 64 KB) for DIGGER and COMPLEX."""
import pathlib

ROOT = pathlib.Path(__file__).resolve().parents[2]
SRC = ROOT / "src"
DIST = ROOT / "dist"
DIST.mkdir(exist_ok=True)

COMMON_FILES = [
    ("lib/version.lua", "/maxim/version.lua"),
    ("lib/maxim_ui.lua", "/maxim/ui.lua"),
    ("lib/sound.lua", "/maxim/sound.lua"),
    ("lib/net.lua", "/maxim/net.lua"),
    ("lib/updater.lua", "/maxim/updater.lua"),
    ("lib/boot.lua", "/maxim/boot.lua"),
    ("digger/tasks.lua", "/maxim/tasks.lua"),
]

DIGGER_FILES = COMMON_FILES + [
    ("digger/config.lua", "/maxim/config.lua"),
    ("digger/state.lua", "/maxim/state.lua"),
    ("digger/tools.lua", "/maxim/tools.lua"),
    ("lib/autopilot.lua", "/maxim/autopilot.lua"),
    ("digger/loot.lua", "/maxim/loot.lua"),
    ("digger/keep.lua", "/maxim/keep.lua"),
    ("digger/charger.lua", "/maxim/charger.lua"),
    ("digger/radar.lua", "/maxim/radar.lua"),
    ("digger/nav.lua", "/maxim/nav.lua"),
    ("digger/miner.lua", "/maxim/miner.lua"),
    ("digger/fluid.lua", "/maxim/fluid.lua"),
    ("digger/remote.lua", "/maxim/remote.lua"),
    ("digger/main.lua", "/maxim/digger.lua"),
]

COMPLEX_FILES = COMMON_FILES + [
    ("complex/config.lua", "/maxim/complex_config.lua"),
    ("complex/robots.lua", "/maxim/complex_robots.lua"),
    ("complex/main.lua", "/maxim/complex.lua"),
]


def compact_lua(text: str) -> str:
    """Strip full-line comments, leading indentation, and blank lines safely."""
    out = []
    for line in text.splitlines():
        s = line.strip()
        if not s or s.startswith("--"):
            continue
        out.append(s)
    return "\n".join(out) + "\n"


def lua_long_string(content: str) -> str:
    eq = 1
    while f"]{ '=' * eq }]" in content or f"[{ '=' * eq }[" in content:
        eq += 1
    bar = "=" * eq
    return f"[{bar}[\n{content}]{bar}]"


def build_bundle(role: str, files: list[tuple[str, str]], out_name: str) -> None:
    lines = [
        f'-- MAXIM-ELECTRONICS // {role.upper()} Single-Paste Setup',
        'local fs=require("filesystem")',
        'local function w(p,c)',
        '  local d=fs.path(p)',
        '  if d and not fs.exists(d) then fs.makeDirectory(d) end',
        '  local f=assert(io.open(p,"w"))',
        '  f:write(c)',
        '  f:close()',
        '  assert(fs.size(p)==#c,"DISK FULL: "..p)',
        '  print("[OK] "..p)',
        'end',
    ]

    for rel, dst in files:
        raw = (SRC / rel).read_text(encoding="utf-8")
        body = raw if rel.endswith("config.lua") else compact_lua(raw)
        lines.append(f'w("{dst}",{lua_long_string(body)})')

    lines.append(f'w("/maxim/role.lua",\'return "{role}"\\n\')')
    lines.append(f'w("/home/{role}.lua",\'dofile("/maxim/{role}.lua")\\n\')')
    lines.append(f'w("/home/.shrc","/maxim/boot.lua\\n/maxim/{role}.lua\\n")')
    lines.append(f'print("MAXIM-ELECTRONICS // {role.upper()} installed! Run: reboot")')

    bundle = "\n".join(lines) + "\n"
    out_path = DIST / out_name
    out_path.write_text(bundle, encoding="utf-8")
    size = len(bundle.encode("utf-8"))
    print(f"Built {out_path.name} ({size} bytes, {len(lines)} lines)")


def main() -> None:
    build_bundle("digger", DIGGER_FILES, "digger_setup.lua")
    build_bundle("complex", COMPLEX_FILES, "complex_setup.lua")


if __name__ == "__main__":
    main()
