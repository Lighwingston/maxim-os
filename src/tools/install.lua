-- MAXIM-ELECTRONICS // Universal Deployment Installer v2.0 (DIGGER + COMPLEX)
-- Run on a Base PC with Internet Card to:
--   1) Write universal MAXIM-OS media onto a Floppy Disk (installs DIGGER on robots, COMPLEX on PCs!):
--        install.lua
--   2) Install COMPLEX Base Control System directly onto this Base PC's HDD:
--        install.lua --local --complex
--   3) Install DIGGER directly onto local HDD:
--        install.lua --local --digger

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
    io.stderr:write("ERROR: No writable floppy detected.\n")
    io.stderr:write("  - To create a universal Robot/PC Floppy: insert floppy and run: install.lua\n")
    io.stderr:write("  - To install COMPLEX Base OS on this PC: run: install.lua --local --complex\n")
    return
  end
end

if not opts["local"] and targetRoot ~= "" then
  local rootFs = filesystem.get("/")
  local tgtFs = filesystem.get(targetRoot)
  if rootFs and tgtFs and rootFs.address == tgtFs.address then
    io.stderr:write("ERROR: Target '" .. targetRoot .. "' is this PC's root drive! Pass --local --complex (or --digger) to install locally.\n")
    return
  end
end

if baseUrl:sub(-1) == "/" then baseUrl = baseUrl:sub(1, -2) end
if targetRoot ~= "" and targetRoot:sub(-1) == "/" then targetRoot = targetRoot:sub(1, -2) end

local localRole = nil
if opts["local"] then
  if opts["complex"] then
    localRole = "complex"
  elseif opts["digger"] then
    localRole = "digger"
  else
    localRole = component.isAvailable("robot") and "digger" or "complex"
  end
end

local ALL_FILES = {
  { src = "lib/version.lua",    dst = "/maxim/version.lua",        roles = { digger = true, complex = true } },
  { src = "lib/maxim_ui.lua",   dst = "/maxim/ui.lua",             roles = { digger = true, complex = true } },
  { src = "lib/sound.lua",      dst = "/maxim/sound.lua",          roles = { digger = true, complex = true } },
  { src = "lib/net.lua",        dst = "/maxim/net.lua",            roles = { digger = true, complex = true } },
  { src = "lib/updater.lua",    dst = "/maxim/updater.lua",        roles = { digger = true, complex = true } },
  { src = "lib/boot.lua",       dst = "/maxim/boot.lua",           roles = { digger = true, complex = true } },
  { src = "digger/tasks.lua",   dst = "/maxim/tasks.lua",          roles = { digger = true, complex = true } },
  { src = "digger/config.lua",  dst = "/maxim/config.lua",         roles = { digger = true }, keepExisting = true },
  { src = "digger/state.lua",   dst = "/maxim/state.lua",          roles = { digger = true } },
  { src = "digger/tools.lua",   dst = "/maxim/tools.lua",          roles = { digger = true } },
  { src = "lib/autopilot.lua",  dst = "/maxim/autopilot.lua",      roles = { digger = true } },
  { src = "digger/loot.lua",    dst = "/maxim/loot.lua",           roles = { digger = true } },
  { src = "digger/charger.lua", dst = "/maxim/charger.lua",        roles = { digger = true } },
  { src = "digger/radar.lua",   dst = "/maxim/radar.lua",          roles = { digger = true } },
  { src = "digger/nav.lua",     dst = "/maxim/nav.lua",            roles = { digger = true } },
  { src = "digger/miner.lua",   dst = "/maxim/miner.lua",          roles = { digger = true } },
  { src = "digger/remote.lua",  dst = "/maxim/remote.lua",         roles = { digger = true } },
  { src = "digger/main.lua",    dst = "/maxim/digger.lua",         roles = { digger = true } },
  { src = "complex/config.lua", dst = "/maxim/complex_config.lua", roles = { complex = true }, keepExisting = true },
  { src = "complex/robots.lua", dst = "/maxim/complex_robots.lua", roles = { complex = true } },
  { src = "complex/main.lua",   dst = "/maxim/complex.lua",        roles = { complex = true } },
}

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

print("MAXIM-ELECTRONICS // INSTALLER v2.0")
if targetRoot == "" then
  print("TARGET: / (local HDD) — Role: " .. string.upper(localRole))
else
  print("TARGET: " .. targetRoot .. " (Universal DIGGER + COMPLEX Media)")
end

for i = 1, #ALL_FILES do
  local item = ALL_FILES[i]
  if (not localRole) or item.roles[localRole] then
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
end

if targetRoot == "" then
  writeFile("/maxim/role.lua", string.format('return "%s"\n', localRole))
  if localRole == "complex" then
    writeFile("/home/complex.lua", 'dofile("/maxim/complex.lua")\n')
    writeFile("/home/.shrc", "/maxim/boot.lua\n/maxim/complex.lua\n")
    print("[OK  ] COMPLEX Base Control System installed! Run: reboot (or 'complex')")
  else
    writeFile("/home/digger.lua", 'dofile("/maxim/digger.lua")\n')
    writeFile("/home/.shrc", "/maxim/boot.lua\n/maxim/digger.lua\n")
    print("[OK  ] DIGGER Robot System installed! Run: reboot (or 'digger')")
  end
else
  -- Generate smart deploy.lua on floppy: auto-detects Robot (-> DIGGER) vs Computer (-> COMPLEX),
  -- or accepts `deploy.lua complex` / `deploy.lua digger`!
  local deployLines = {
    '-- MAXIM-ELECTRONICS // Universal Deploy Utility v2.0',
    'local fs = require("filesystem")',
    'local component = require("component")',
    'local args = { ... }',
    'local role = args[1]',
    'if role ~= "digger" and role ~= "complex" then',
    '  role = component.isAvailable("robot") and "digger" or "complex"',
    'end',
    'local rootFs = fs.get("/")',
    'local rootAddr = rootFs and rootFs.address or nil',
    'local srcRoot = nil',
    'for proxy, path in fs.mounts() do',
    '  if path and path:sub(1, 5) == "/mnt/" and (not rootAddr or proxy.address ~= rootAddr) then',
    '    if fs.exists(path .. "/maxim/boot.lua") and fs.size(path .. "/maxim/boot.lua") > 0 then',
    '      srcRoot = path; break',
    '    end',
    '  end',
    'end',
    'if not srcRoot then',
    '  io.stderr:write("ERROR: MAXIM-OS floppy not found in /mnt/.\\n")',
    '  return',
    'end',
    'local common = {',
    '  { "/maxim/version.lua" }, { "/maxim/ui.lua" }, { "/maxim/sound.lua" },',
    '  { "/maxim/net.lua" }, { "/maxim/updater.lua" }, { "/maxim/boot.lua" }, { "/maxim/tasks.lua" },',
    '}',
    'local extra = (role == "complex") and {',
    '  { "/maxim/complex_config.lua", true }, { "/maxim/complex_robots.lua" }, { "/maxim/complex.lua" },',
    '} or {',
    '  { "/maxim/config.lua", true }, { "/maxim/state.lua" }, { "/maxim/tools.lua" },',
    '  { "/maxim/autopilot.lua" }, { "/maxim/loot.lua" }, { "/maxim/charger.lua" },',
    '  { "/maxim/radar.lua" }, { "/maxim/nav.lua" }, { "/maxim/miner.lua" }, { "/maxim/remote.lua" }, { "/maxim/digger.lua" },',
    '}',
    'local files = {}',
    'for i = 1, #common do files[#files + 1] = common[i] end',
    'for i = 1, #extra do files[#files + 1] = extra[i] end',
    'print("MAXIM-ELECTRONICS // DEPLOY [" .. string.upper(role) .. "] (" .. srcRoot .. " -> /maxim)")',
    'if not fs.exists("/maxim") then fs.makeDirectory("/maxim") end',
    'local failed = 0',
    'for i = 1, #files do',
    '  local dst, keep = files[i][1], files[i][2]',
    '  if keep and fs.exists(dst) then',
    '    print("[KEEP] " .. dst)',
    '  else',
    '    local src = srcRoot .. dst',
    '    local fin = io.open(src, "rb")',
    '    if not fin then',
    '      print("[ERR ] Missing " .. src); failed = failed + 1',
    '    else',
    '      local fout = io.open(dst, "wb")',
    '      if not fout then',
    '        fin:close(); print("[ERR ] Cannot write " .. dst); failed = failed + 1',
    '      else',
    '        while true do local b = fin:read(4096); if not b then break end; fout:write(b) end',
    '        fin:close(); fout:close(); print("[OK  ] " .. dst)',
    '      end',
    '    end',
    '  end',
    '  os.sleep(0)',
    'end',
    'local fr = io.open("/maxim/role.lua", "wb")',
    'if fr then fr:write(string.format(\'return "%s"\\n\', role)); fr:close() end',
    'if role == "complex" then',
    '  local fl = io.open("/home/complex.lua", "wb")',
    '  if fl then fl:write(\'dofile("/maxim/complex.lua")\\n\'); fl:close() end',
    '  local sh = io.open("/home/.shrc", "wb")',
    '  if sh then sh:write("/maxim/boot.lua\\n/maxim/complex.lua\\n"); sh:close() end',
    'else',
    '  local fl = io.open("/home/digger.lua", "wb")',
    '  if fl then fl:write(\'dofile("/maxim/digger.lua")\\n\'); fl:close() end',
    '  local sh = io.open("/home/.shrc", "wb")',
    '  if sh then sh:write("/maxim/boot.lua\\n/maxim/digger.lua\\n"); sh:close() end',
    'end',
    'if failed == 0 then',
    '  print("[DONE] Installed " .. string.upper(role) .. ". Remove floppy and run: reboot")',
    'else',
    '  io.stderr:write("DEPLOY INCOMPLETE (" .. failed .. " errors).\\n")',
    'end',
  }
  writeFile(targetRoot .. "/deploy.lua", table.concat(deployLines, "\n") .. "\n")
  print("[OK  ] Universal Floppy ready! Run <floppy>/deploy.lua on any Robot (-> DIGGER) or PC (-> COMPLEX)!")
end
