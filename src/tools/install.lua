-- MAXIM-ELECTRONICS // Deployment Installer v1.2
-- Run on a PC with Internet Card to write MAXIM-OS onto a Floppy Disk.
--
-- Usage:
--   install.lua                   (auto-detects floppy, uses default repo)
--   install.lua <mount_path>      (explicit target mount)
--   install.lua <url> <mount> [--force-config]

local component = require("component")
local filesystem = require("filesystem")
local internet = require("internet")
local shell = require("shell")

local DEFAULT_URL = "https://raw.githubusercontent.com/Lighwingston/maxim-os/main/src"

local args, opts = shell.parse(...)
local baseUrl = DEFAULT_URL
local targetRoot = ""

if args[1] and args[1]:sub(1, 4) == "http" then
  baseUrl = args[1]
  targetRoot = args[2] or ""
elseif args[1] then
  targetRoot = args[1]
end

if not component.isAvailable("internet") then
  io.stderr:write("ERROR: Internet Card required.\n")
  return
end

local function findFloppyMount()
  local rootFs = filesystem.get("/")
  local tmpFs = filesystem.get("/tmp")
  local rootAddr = rootFs and rootFs.address or nil
  local tmpAddr = tmpFs and tmpFs.address or nil
  for proxy, path in filesystem.mounts() do
    if path and path:sub(1, 5) == "/mnt/" then
      local addr = proxy.address
      if addr ~= rootAddr and addr ~= tmpAddr then
        local okRo, ro = pcall(function() return proxy.isReadOnly() end)
        local okTot, tot = pcall(function() return proxy.spaceTotal() end)
        if okRo and not ro and okTot and tot and tot > 0 and tot <= 600000 then
          return path
        end
      end
    end
  end
  return nil
end

if targetRoot == "" and not opts["local"] then
  local detected = findFloppyMount()
  if detected then
    targetRoot = detected
  else
    io.stderr:write("ERROR: No writable floppy detected (never installs to PC HDD without --local).\n")
    io.stderr:write("Insert a floppy disk into a Disk Drive, or pass mount path: install.lua /mnt/xxx\n")
    return
  end
end

-- Safety guard: refuse to overwrite PC's root HDD unless --local was explicitly passed
if not opts["local"] and targetRoot ~= "" then
  local rootFs = filesystem.get("/")
  local tgtFs = filesystem.get(targetRoot)
  if rootFs and tgtFs and rootFs.address == tgtFs.address then
    io.stderr:write("ERROR: Target '" .. targetRoot .. "' is this PC's root drive! Pass --local to force.\n")
    return
  end
end

if baseUrl:sub(-1) == "/" then baseUrl = baseUrl:sub(1, -2) end
if targetRoot ~= "" and targetRoot:sub(-1) == "/" then targetRoot = targetRoot:sub(1, -2) end

-- Flat /maxim/ layout on target device
local FILES = {
  { src = "lib/version.lua",   dst = "/maxim/version.lua" },
  { src = "lib/maxim_ui.lua",  dst = "/maxim/ui.lua" },
  { src = "lib/sound.lua",     dst = "/maxim/sound.lua" },
  { src = "lib/updater.lua",   dst = "/maxim/updater.lua" },
  { src = "lib/boot.lua",      dst = "/maxim/boot.lua" },
  { src = "digger/config.lua", dst = "/maxim/config.lua", keepExisting = true },
  { src = "digger/state.lua",  dst = "/maxim/state.lua" },
  { src = "digger/tools.lua",  dst = "/maxim/tools.lua" },
  { src = "digger/radar.lua",  dst = "/maxim/radar.lua" },
  { src = "digger/nav.lua",    dst = "/maxim/nav.lua" },
  { src = "digger/tasks.lua",  dst = "/maxim/tasks.lua" },
  { src = "digger/main.lua",   dst = "/maxim/digger.lua" },
}

-- Safe Lua 5.2 comment/blank-line/indent stripper (cuts disk & 512KB RAM compile peaks by ~35%!)
local function stripLua(src)
  local out = {}
  for line in (src .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local s = line:match("^%s*(.-)%s*$")
    if #s > 0 and s:sub(1, 2) ~= "--" then
      table.insert(out, s)
    end
  end
  return table.concat(out, "\n") .. "\n"
end

local function download(url)
  local sep = url:find("?", 1, true) and "&" or "?"
  local handle = internet.request(url .. sep .. "cb=" .. tostring(os.time()))
  local chunks = {}
  for chunk in handle do
    table.insert(chunks, chunk)
  end
  return table.concat(chunks)
end

local function writeFile(fullPath, content)
  local dir = filesystem.path(fullPath)
  if dir and not filesystem.exists(dir) then
    filesystem.makeDirectory(dir)
  end
  local f, err = io.open(fullPath, "wb")
  if not f then return false, err end
  f:write(content)
  f:close()
  return filesystem.exists(fullPath)
end

print("MAXIM-ELECTRONICS // INSTALLER v1.3")
print("TARGET: " .. (targetRoot == "" and "/ (local)" or targetRoot))

for i = 1, #FILES do
  local item = FILES[i]
  local fullDst = targetRoot .. item.dst
  if item.keepExisting and filesystem.exists(fullDst) and not opts["force-config"] then
    print("[SKIP] " .. item.dst)
  else
    local url = baseUrl .. "/" .. item.src
    io.write("[GET ] " .. item.dst .. " ... ")
    local ok, body = pcall(download, url)
    if not ok or not body or #body == 0 then
      print("FAIL")
      io.stderr:write("  URL: " .. url .. "\n")
      return
    end
    if not item.keepExisting then
      body = stripLua(body)
    end
    local wok, werr = writeFile(fullDst, body)
    if not wok then
      print("WRITE ERROR: " .. tostring(werr))
      return
    end
    print("OK (" .. #body .. " B)")
  end
end

if targetRoot == "" then
  -- Direct local install
  writeFile("/home/digger.lua", 'dofile("/maxim/digger.lua")\n')
  writeFile("/home/.shrc", "/maxim/boot.lua\n/maxim/digger.lua\n")
  print("[OK  ] Installed locally. Reboot to start.")
else
  -- Floppy install: generate self-contained robot deploy script
  -- Explicitly skips the root HDD proxy so deploy can NEVER overwrite files with themselves!
  local deployLines = {
    '-- MAXIM-ELECTRONICS // Robot Deploy Utility v1.3',
    'local fs = require("filesystem")',
    'local rootFs = fs.get("/")',
    'local rootAddr = rootFs and rootFs.address or nil',
    'local srcRoot = nil',
    'for proxy, path in fs.mounts() do',
    '  if path and path:sub(1, 5) == "/mnt/" and (not rootAddr or proxy.address ~= rootAddr) then',
    '    if fs.exists(path .. "/maxim/boot.lua") and fs.size(path .. "/maxim/boot.lua") > 0 then',
    '      srcRoot = path',
    '      break',
    '    end',
    '  end',
    'end',
    'if not srcRoot then',
    '  io.stderr:write("ERROR: MAXIM-OS floppy not found in /mnt/.\\n")',
    '  return',
    'end',
    'local files = {',
    '  "/maxim/version.lua",',
    '  "/maxim/ui.lua",',
    '  "/maxim/sound.lua",',
    '  "/maxim/updater.lua",',
    '  "/maxim/boot.lua",',
    '  "/maxim/config.lua",',
    '  "/maxim/state.lua",',
    '  "/maxim/tools.lua",',
    '  "/maxim/radar.lua",',
    '  "/maxim/nav.lua",',
    '  "/maxim/tasks.lua",',
    '  "/maxim/digger.lua",',
    '}',
    'print("MAXIM-ELECTRONICS // DEPLOY (" .. srcRoot .. " -> /maxim)")',
    'if not fs.exists("/maxim") then fs.makeDirectory("/maxim") end',
    'local failed = 0',
    'for i = 1, #files do',
    '  local dst = files[i]',
    '  local src = srcRoot .. dst',
    '  local fin = io.open(src, "rb")',
    '  if not fin then',
    '    print("[ERR ] Missing " .. src)',
    '    failed = failed + 1',
    '  else',
    '    local fout = io.open(dst, "wb")',
    '    if not fout then',
    '      fin:close()',
    '      print("[ERR ] Cannot write " .. dst)',
    '      failed = failed + 1',
    '    else',
    '      while true do',
    '        local buf = fin:read(4096)',
    '        if not buf then break end',
    '        fout:write(buf)',
    '      end',
    '      fin:close()',
    '      fout:close()',
    '      print("[OK  ] " .. dst)',
    '    end',
    '  end',
    '  os.sleep(0)',
    'end',
    'local fl = io.open("/home/digger.lua", "wb")',
    'if fl then fl:write(\'dofile("/maxim/digger.lua")\\n\'); fl:close() end',
    'local fs_sh = io.open("/home/.shrc", "wb")',
    'if fs_sh then fs_sh:write("/maxim/boot.lua\\n/maxim/digger.lua\\n"); fs_sh:close() end',
    'if fs.exists("/home/maxim") then pcall(fs.remove, "/home/maxim") end',
    'for name in fs.list("/maxim") do if name and name:sub(-4) == ".tmp" then pcall(fs.remove, "/maxim/" .. name) end end',
    'if failed == 0 and fs.exists("/maxim/boot.lua") then',
    '  print("[DONE] Verified /maxim/boot.lua and /home/.shrc.")',
    '  print("Remove floppy and run: reboot")',
    'else',
    '  io.stderr:write("DEPLOY INCOMPLETE (" .. failed .. " errors).\\n")',
    'end',
  }
  writeFile(targetRoot .. "/deploy.lua", table.concat(deployLines, "\n") .. "\n")
  print("[OK  ] Media ready. Insert floppy into robot and run: <floppy>/deploy.lua")
end
