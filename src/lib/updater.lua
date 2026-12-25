-- MAXIM-ELECTRONICS // Universal Online (GitHub) & Media Auto-Updater v2.0
-- Supports both Internet Card online updates AND floppy media updates/writing.

local filesystem = require("filesystem")
local component = require("component")
local computer = require("computer")

local M = {}

M.DEFAULT_URL = "https://raw.githubusercontent.com/Lighwingston/maxim-os/main/src"

local ALL_FILES = {
  { src = "lib/maxim_ui.lua",   dst = "/maxim/ui.lua",             roles = { digger = true, complex = true } },
  { src = "lib/sound.lua",      dst = "/maxim/sound.lua",          roles = { digger = true, complex = true } },
  { src = "lib/net.lua",        dst = "/maxim/net.lua",            roles = { digger = true, complex = true } },
  { src = "lib/updater.lua",    dst = "/maxim/updater.lua",        roles = { digger = true, complex = true } },
  { src = "lib/boot.lua",       dst = "/maxim/boot.lua",           roles = { digger = true, complex = true } },
  { src = "digger/tasks.lua",   dst = "/maxim/tasks.lua",          roles = { digger = true, complex = true } },
  { src = "digger/config.lua",  dst = "/maxim/config.lua",         roles = { digger = true }, keep = true },
  { src = "digger/state.lua",   dst = "/maxim/state.lua",          roles = { digger = true } },
  { src = "digger/tools.lua",   dst = "/maxim/tools.lua",          roles = { digger = true } },
  { src = "lib/autopilot.lua",  dst = "/maxim/autopilot.lua",      roles = { digger = true } },
  { src = "digger/loot.lua",    dst = "/maxim/loot.lua",           roles = { digger = true } },
  { src = "digger/keep.lua",    dst = "/maxim/keep.lua",           roles = { digger = true } },
  { src = "digger/charger.lua", dst = "/maxim/charger.lua",        roles = { digger = true } },
  { src = "digger/radar.lua",   dst = "/maxim/radar.lua",          roles = { digger = true } },
  { src = "digger/nav.lua",     dst = "/maxim/nav.lua",            roles = { digger = true } },
  { src = "digger/miner.lua",   dst = "/maxim/miner.lua",          roles = { digger = true } },
  { src = "digger/fluid.lua",   dst = "/maxim/fluid.lua",          roles = { digger = true } },
  { src = "digger/remote.lua",  dst = "/maxim/remote.lua",         roles = { digger = true } },
  { src = "digger/main.lua",    dst = "/maxim/digger.lua",         roles = { digger = true } },
  { src = "complex/config.lua", dst = "/maxim/complex_config.lua", roles = { complex = true }, keep = true },
  { src = "complex/robots.lua", dst = "/maxim/complex_robots.lua", roles = { complex = true } },
  { src = "complex/main.lua",   dst = "/maxim/complex.lua",        roles = { complex = true } },
  { src = "tools/deploy.lua",   dst = "/deploy.lua",               roles = {} }, -- on floppies only
  { src = "lib/version.lua",    dst = "/maxim/version.lua",        roles = { digger = true, complex = true } }, -- last: everything before it has arrived
}

function M.detectRole()
  if filesystem.exists("/maxim/role.lua") then
    local ok, r = pcall(dofile, "/maxim/role.lua")
    if ok and type(r) == "string" then return r end
  end
  if component.isAvailable("robot") then return "digger" end
  if filesystem.exists("/maxim/complex.lua") then return "complex" end
  return "digger"
end

local function getRoleFiles(role)
  local out = {}
  for i = 1, #ALL_FILES do
    if (not role) or ALL_FILES[i].roles[role] then
      table.insert(out, ALL_FILES[i])
    end
  end
  return out
end

local function parseVersionStr(src)
  if not src or #src == 0 then return nil end
  local chunk = load(src, "version", "t", {})
  if not chunk then return nil end
  local ok, data = pcall(chunk)
  if ok and type(data) == "table" and type(data.build) == "number" then
    return data
  end
  return nil
end

local function loadVersionFile(path)
  if not filesystem.exists(path) then return nil end
  local f = io.open(path, "r")
  if not f then return nil end
  local src = f:read("*a")
  f:close()
  return parseVersionStr(src)
end

function M.localVersion()
  return loadVersionFile("/maxim/version.lua") or {
    version = "0.0.0", build = 0, label = "BUILD 0.0.0",
  }
end

function M.hasInternet()
  return component.isAvailable("internet")
end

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

local function httpGet(url)
  if not M.hasInternet() then return nil, "No Internet Card" end
  local internet = require("internet")
  local sep = url:find("?", 1, true) and "&" or "?"
  local ok, handle = pcall(internet.request, url .. sep .. "cb=" .. tostring(math.floor(computer.uptime() * 100)))
  if not ok or not handle then return nil, "Request failed" end
  local chunks = {}
  local okRead = pcall(function()
    for chunk in handle do table.insert(chunks, chunk) end
  end)
  if not okRead or #chunks == 0 then return nil, "Download error" end
  return table.concat(chunks)
end

local function kb(n) return math.ceil(n / 1024) .. " KB" end

local function freeSpace(path)
  local drive = filesystem.get(path)
  return drive.spaceTotal() - drive.spaceUsed()
end

local function diskFull(need, free) return "Disk full: " .. kb(need) .. " needed, " .. kb(math.max(0, free)) .. " free" end

-- The new file goes to path.tmp first and takes the place of the old one only when every byte has arrived:
-- a full disk, a floppy taken out too early or a power cut never leaves half a program.
local function store(path, size, nextChunk)
  local dir = filesystem.path(path)
  if dir and not filesystem.exists(dir) then filesystem.makeDirectory(dir) end
  local free, tmp, old = freeSpace(path), path .. ".tmp", filesystem.exists(path) and filesystem.size(path) or 0
  if free + old < size + 512 then return false, diskFull(size + 512, free + old) end
  if old > 0 and free < size + 512 then filesystem.remove(path) end -- no room for both
  local f, err = io.open(tmp, "wb")
  if not f then return false, err end
  local ok, why = pcall(function()
    for chunk in nextChunk do assert(f:write(chunk)) end
  end)
  pcall(f.close, f)
  if not ok or filesystem.size(tmp) ~= size then
    filesystem.remove(tmp)
    return false, "Not copied completely" .. (ok and "" or ": " .. tostring(why))
  end
  if filesystem.exists(path) then filesystem.remove(path) end
  return filesystem.rename(tmp, path)
end

local function writeFile(path, content)
  local sent = false
  return store(path, #content, function()
    if not sent then sent = true; return content end
  end)
end

local function copyFile(src, dst)
  local fin = io.open(src, "rb")
  if not fin then return false, "Missing " .. src end
  local ok, err = store(dst, filesystem.size(src), function() return fin:read(2048) end)
  pcall(fin.close, fin)
  return ok, err
end

function M.findWritableFloppy()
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

function M.checkOnline(baseUrl)
  if not M.hasInternet() then return nil, "No Internet Card" end
  baseUrl = baseUrl or M.DEFAULT_URL
  local body, err = httpGet(baseUrl .. "/lib/version.lua")
  if not body then return nil, err or "Network error" end
  local remote = parseVersionStr(body)
  if not remote then return nil, "Invalid version metadata" end
  local cur = M.localVersion()
  return {
    source = "online",
    baseUrl = baseUrl,
    remote = remote,
    current = cur,
    role = M.detectRole(),
    hasUpdate = (remote.build > cur.build),
  }
end

function M.checkMedia()
  local cur = M.localVersion()
  local role = M.detectRole()
  local reqFile = (role == "complex") and "/maxim/complex.lua" or "/maxim/digger.lua"
  local rootFs = filesystem.get("/")
  local rootAddr = rootFs and rootFs.address or nil
  for proxy, path in filesystem.mounts() do
    if path and path:sub(1, 5) == "/mnt/" and (not rootAddr or proxy.address ~= rootAddr) then
      local ver = loadVersionFile(path .. "/maxim/version.lua")
      if ver and ver.build > cur.build and filesystem.exists(path .. reqFile) then
        return {
          source = "media",
          mount = path,
          remote = ver,
          current = cur,
          role = role,
          hasUpdate = true,
        }
      end
    end
  end
  return nil
end

function M.cleanupDrive()
  local junk = { "/home/maxim", "/maxim/digger_state.lua.tmp", "/maxim/paired.lua.tmp" }
  for i = 1, #junk do
    if filesystem.exists(junk[i]) then pcall(filesystem.remove, junk[i]) end
  end
  if filesystem.exists("/maxim") then
    for name in filesystem.list("/maxim") do
      if name and name:sub(-4) == ".tmp" then pcall(filesystem.remove, "/maxim/" .. name) end
    end
  end
end

local function refreshLaunchers(role)
  writeFile("/maxim/role.lua", string.format('return "%s"\n', role))
  if role == "complex" then
    writeFile("/home/complex.lua", 'dofile("/maxim/complex.lua")\n')
    writeFile("/home/.shrc", "/maxim/boot.lua\n/maxim/complex.lua\n")
  else
    writeFile("/home/digger.lua", 'dofile("/maxim/digger.lua")\n')
    writeFile("/home/.shrc", "/maxim/boot.lua\n/maxim/digger.lua\n")
  end
  M.cleanupDrive()
end

-- Download one file. A program that does not compile did not arrive completely: try again.
local function fetch(baseUrl, item)
  local err
  for _ = 1, 3 do
    local body, why = httpGet(baseUrl .. "/" .. item.src)
    if body then
      if not item.keep then body = stripLua(body) end
      if load(body, "=" .. item.dst, "t", {}) then return body end
      why = "Download incomplete"
    end
    err = why
    os.sleep(1)
  end
  return nil, err
end

-- All files of a role (nil = everything, for a floppy) from the internet to prefix .. "/maxim".
-- report(i, total, file) is called before each file. Returns true | false, reason
function M.download(baseUrl, role, prefix, force, report)
  local files = getRoleFiles(role)
  for i = 1, #files do
    local item = files[i]
    local dst = prefix .. item.dst
    if force or prefix ~= "" or not (item.keep and filesystem.exists(dst)) then
      report(i, #files, item.dst)
      local body, err = fetch(baseUrl or M.DEFAULT_URL, item)
      if not body then return false, item.dst .. ": " .. tostring(err) end
      local ok, why = writeFile(dst, body)
      if not ok then return false, item.dst .. ": " .. tostring(why) end
    end
    os.sleep(0)
  end
  if prefix == "" then refreshLaunchers(role) end
  return true
end

-- All files of a role from a floppy. Looks first whether everything is there and fits: if not, nothing is changed.
function M.install(mount, role, force, report)
  local files, todo, need = getRoleFiles(role), {}, 1024
  for i = 1, #files do
    local dst = files[i].dst
    local there = filesystem.exists(dst)
    if force or not (files[i].keep and there) then
      local size = filesystem.exists(mount .. dst) and filesystem.size(mount .. dst) or 0
      if size == 0 then return false, "Floppy incomplete: " .. dst end
      need = need + size + (there and -filesystem.size(dst) or 512)
      todo[#todo + 1] = dst
    end
  end
  local free = freeSpace("/maxim")
  if need > free then return false, diskFull(need, free) end
  for i = 1, #todo do
    report(i, #todo, todo[i])
    local ok, err = copyFile(mount .. todo[i], todo[i])
    if not ok then return false, todo[i] .. ": " .. tostring(err) end
    os.sleep(0)
  end
  refreshLaunchers(role)
  return true
end

-- Fetch one missing or damaged file again, always of the installed build: from the update floppy, else from the internet
function M.repair(dst)
  local build, why = M.localVersion().build, "insert the update floppy"
  for _, path in filesystem.mounts() do
    local ver = path:sub(1, 5) == "/mnt/" and loadVersionFile(path .. "/maxim/version.lua")
    if ver and ver.build == build and filesystem.exists(path .. dst) and filesystem.size(path .. dst) > 0 then
      local ok, err = copyFile(path .. dst, dst)
      if ok then return true end
      why = err
    end
  end
  local online = M.checkOnline()
  if online and online.remote.build == build then
    for i = 1, #ALL_FILES do
      if ALL_FILES[i].dst == dst then
        local body, err = fetch(M.DEFAULT_URL, ALL_FILES[i])
        if body then body, err = writeFile(dst, body) end
        if body then return true end
        why = err
      end
    end
  end
  return false, why
end

local function progress(ui, title, label, line)
  local w, h = ui.size()
  return function(i, total, file)
    ui.header("SYSTEM UPDATE", label)
    ui.box(1, 2, w, h - 3, title)
    ui.text(3, 4, line, false, w - 4)
    ui.text(3, 5, "Build  : " .. label, false, w - 4)
    ui.text(3, 7, "File   : " .. file, false, w - 4)
    ui.progressBar(3, 9, math.max(10, w - 14), i / total)
    ui.footer("Do not power off, leave the floppy in", "UPDATING...")
  end
end

local function finish(ui, sound, ok, err, label)
  if ok then
    if sound then sound.complete() end
    ui.modal("UPDATE COMPLETE", { "Installed " .. label, "Config & connections preserved.", "Rebooting system..." }, { "REBOOT" }, 3)
    computer.shutdown(true)
    return true
  end
  if sound then sound.alert() end
  local w = ui.size()
  err = tostring(err)
  ui.modal("UPDATE FAILED", { err:sub(1, w - 10), err:sub(w - 9, 2 * w - 20), "Solve this, then update again." }, { "OK" })
  return false
end

function M.applyOnline(ui, sound, info, targetMount)
  local label = (info and info.remote and info.remote.label) or "LATEST"
  local role = not targetMount and ((info and info.role) or M.detectRole()) or nil
  local ok, err = M.download(info and info.baseUrl, role, ((targetMount or ""):gsub("/$", "")), false,
    progress(ui, targetMount and "WRITING UPDATE FLOPPY" or ("DOWNLOADING (" .. role:upper() .. ")"), label, "Target : " .. (targetMount or "/maxim (local)")))
  if not targetMount or not ok then return finish(ui, sound, ok, err, label) end
  if sound then sound.complete() end
  ui.modal("FLOPPY READY", { "Written " .. label .. " to " .. targetMount, "Insert into robot to auto-update." }, { "OK" })
  return true
end

function M.applyFromMedia(ui, sound, info, forceConfig)
  local role = info.role or M.detectRole()
  local ok, err = M.install(info.mount, role, forceConfig, progress(ui, "INSTALLING (" .. role:upper() .. ")", info.remote.label, "From   : " .. info.mount))
  return finish(ui, sound, ok, err, info.remote.label)
end

function M.promptIfAvailable(ui, sound)
  local info = M.checkMedia()
  if not info then return false end
  if sound then sound.homeTrip() end
  local choice = ui.modal("UPDATE DETECTED", {
    "Role      : " .. string.upper(info.role),
    "Installed : " .. info.current.label,
    "Available : " .. info.remote.label,
    "Install update from media?",
  }, { "UPDATE", "LATER" })
  if choice == 1 then
    return M.applyFromMedia(ui, sound, info, false)
  end
  return false
end

return M
