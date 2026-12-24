"""Build a single self-extracting OpenOS Lua installer (<= 64 KB) for clipboard paste."""
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[2]
SRC = ROOT / "src"
DIST = ROOT / "dist"
DIST.mkdir(exist_ok=True)

FILES = [
    ("lib/maxim_ui.lua", "/home/maxim/lib/maxim_ui.lua"),
    ("lib/boot.lua", "/home/maxim/boot.lua"),
    ("digger/config.lua", "/home/maxim/digger/config.lua"),
    ("digger/state.lua", "/home/maxim/digger/state.lua"),
    ("digger/tools.lua", "/home/maxim/digger/tools.lua"),
    ("digger/nav.lua", "/home/maxim/digger/nav.lua"),
    ("digger/tasks.lua", "/home/maxim/digger/tasks.lua"),
    ("digger/main.lua", "/home/maxim/digger/main.lua"),
]


def compact_lua(text: str) -> str:
    """Lightly strip full-line comments and blank lines without touching code or strings."""
    out = []
    for line in text.splitlines():
        s = line.strip()
        if not s or s.startswith("--"):
            continue
        out.append(line.rstrip())
    return "\n".join(out) + "\n"


def lua_long_string(content: str) -> str:
    """Wrap content in a Lua long bracket string [=*[...]=*] that never collides."""
    eq = 1
    while f"]{ '=' * eq }]" in content or f"[{ '=' * eq }[" in content:
        eq += 1
    bar = "=" * eq
    return f"[{bar}[\n{content}]{bar}]"


def main() -> None:
    lines = [
        '-- MAXIM-ELECTRONICS // DIGGER-OS v1.0 Single-Paste Setup',
        'local fs=require("filesystem")',
        'local function w(p,c)',
        '  local d=fs.path(p)',
        '  if d and not fs.exists(d) then fs.makeDirectory(d) end',
        '  local f=assert(io.open(p,"w"))',
        '  f:write(c)',
        '  f:close()',
        '  print("[OK] "..p)',
        'end',
    ]

    for rel, dst in FILES:
        raw = (SRC / rel).read_text(encoding="utf-8")
        body = compact_lua(raw)
        lines.append(f'w("{dst}",{lua_long_string(body)})')

    lines.append('w("/home/digger.lua",\'dofile("/home/maxim/digger/main.lua")\\n\')')
    lines.append('w("/home/.shrc","/home/maxim/boot.lua\\n")')
    lines.append('print("MAXIM-ELECTRONICS installed! Run: reboot")')

    bundle = "\n".join(lines) + "\n"
    out_path = DIST / "digger_setup.lua"
    out_path.write_text(bundle, encoding="utf-8")
    size = len(bundle.encode("utf-8"))
    print(f"Built {out_path} ({size} bytes, {len(lines)} lines) | Limit: 65536 B")
    assert size < 65000, f"Bundle too large for OC clipboard ({size} B)"


if __name__ == "__main__":
    main()
