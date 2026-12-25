-- MAXIM-ELECTRONICS // Universal Online (GitHub) & Media Auto-Updater v2.0
-- Supports both Internet Card online updates AND floppy media updates/writing.

local filesystem = require("filesystem")
local component = require("component")
local computer = require("computer")

local M = {}

M.DEFAULT_URL = "https://raw.githubusercontent.com/Lighwingston/maxim-os/main/src"

local ALL_FILES = {
  { src = "lib/version.lua",    dst = "/maxim/version.lua",        roles = { digger = true, complex = true } },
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
  { src = "digger/charger.lua", dst = "/maxim/charger.lua",        roles = { digger = true } },
  { src = "digger/radar.lua",   dst = "/maxim/radar.lua",          roles = { digger = true } },
  { src = "digger/nav.lua",     dst = "/maxim/nav.lua",            roles = { digger = true } },
  { src = "digger/miner.lua",   dst = "/maxim/miner.lua",          roles = { digger = true } },
  { src = "digger/remote.lua",  dst = "/maxim/remote.lua",         roles = { digger = true } },
  { src = "digger/main.lua",    dst = "/maxim/digger.lua",         roles = { digger = true } },
  { src = "complex/config.lua", dst = "/maxim/complex_config.lua", roles = { complex = true }, keep = true },
  { src = "complex/robots.lua", dst = "/maxim/complex_robots.lua", roles = { complex = true } },
  { src = "complex/main.lua",   dst = "/maxim/complex.lua",        roles = { complex = true } },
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

local function writeFile(path, content)
  local dir = filesystem.path(path)
  if dir and not filesystem.exists(dir) then filesystem.makeDirectory(dir) end
  local f, err = io.open(path, "wb")
  if not f then return false, err end
  f:write(content)
  f:close()
  return true
end

local function copyFile(src, dst)
  local fin = io.open(src, "rb")
  if not fin then return false, "missing " .. src end
  local dir = filesystem.path(dst)
  if dir and not filesystem.exists(dir) then filesystem.makeDirectory(dir) end
  local fout = io.open(dst, "wb")
  if not fout then fin:close(); return false, "write error" end
  while true do
    local buf = fin:read(4096)
    if not buf then break end
    fout:write(buf)
  end
  fin:close(); fout:close()
  return true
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

-- After an update by an older updater, which did not know the new files yet: download what is missing
function M.fetchMissing()
  local files = getRoleFiles(M.detectRole())
  for i = 1, #files do
    if not filesystem.exists(files[i].dst) then
      local body = httpGet(M.DEFAULT_URL .. "/" .. files[i].src)
      if body then writeFile(files[i].dst, files[i].keep and body or stripLua(body)) end
    end
  end
end

function M.applyOnline(ui, sound, info, targetMount)
  local w, h = ui.size()
  local baseUrl = (info and info.baseUrl) or M.DEFAULT_URL
  local role = targetMount and nil or ((info and info.role) or M.detectRole())
  local files = getRoleFiles(role)
  local total = #files
  local failed = 0
  local label = (info and info.remote and info.remote.label) or "LATEST"
  local prefix = targetMount or ""
  if prefix ~= "" and prefix:sub(-1) == "/" then prefix = prefix:sub(1, -2) end

  for i = 1, total do
    local item = files[i]
    local dst = prefix .. item.dst
    local skip = (not targetMount) and item.keep and filesystem.exists(dst)

    ui.header("SYSTEM UPDATE", label)
    ui.box(1, 2, w, h - 3, targetMount and "WRITING UPDATE FLOPPY" or ("DOWNLOADING (" .. string.upper(role) .. ")"))
    ui.text(3, 4, "Target : " .. (targetMount or "/maxim (local)"), false, w - 4)
    ui.text(3, 5, "Build  : " .. label, false, w - 4)
    ui.text(3, 7, (skip and "Keep   : " or "Fetch  : ") .. item.dst, false, w - 4)
    ui.progressBar(3, 9, math.max(10, w - 14), i / total)
    ui.footer("Do not power off during update", "TRANSFERRING...")

    if not skip then
      local body = httpGet(baseUrl .. "/" .. item.src)
      if not body then
        failed = failed + 1
      else
        if not item.keep then body = stripLua(body) end
        if not writeFile(dst, body) then failed = failed + 1 end
      end
    end
    os.sleep(0)
  end

  if targetMount then
    if failed == 0 then
      if sound then sound.complete() end
      ui.modal("FLOPPY READY", { "Written " .. label .. " to " .. targetMount, "Insert into robot to auto-update." }, { "OK" })
      return true
    else
      if sound then sound.alert() end
      ui.modal("WRITE FAILED", { "Errors: " .. failed }, { "OK" })
      return false
    end
  end

  refreshLaunchers(role)
  if failed == 0 then
    if sound then sound.complete() end
    ui.modal("UPDATE COMPLETE", {
      "Installed " .. label,
      "Config & connections preserved.",
      "Rebooting system...",
    }, { "REBOOT" }, 3)
    computer.shutdown(true)
    return true
  else
    if sound then sound.alert() end
    ui.modal("UPDATE FAILED", { "Errors: " .. failed, "Verify internet connection." }, { "OK" })
    return false
  end
end

function M.applyFromMedia(ui, sound, info, forceConfig)
  local w, h = ui.size()
  local mount = info.mount
  local role = info.role or M.detectRole()
  local files = getRoleFiles(role)
  local total = #files
  local failed = 0

  for i = 1, total do
    local item = files[i]
    local rel = item.dst
    local src = mount .. rel
    local skip = (item.keep and filesystem.exists(rel) and not forceConfig)

    ui.header("SYSTEM UPDATE", info.remote.label)
    ui.box(1, 2, w, h - 3, "INSTALLING (" .. string.upper(role) .. ")")
    ui.text(3, 4, "From : " .. info.current.label, false, w - 4)
    ui.text(3, 5, "To   : " .. info.remote.label, false, w - 4)
    ui.text(3, 7, (skip and "Keep : " or "Copy : ") .. rel, false, w - 4)
    ui.progressBar(3, 9, math.max(10, w - 14), i / total)
    ui.footer("Do not remove media during update", "UPDATING...")

    if not skip then
      if filesystem.exists(src) then
        if not copyFile(src, rel) then failed = failed + 1 end
      else
        failed = failed + 1
      end
    end
    os.sleep(0)
  end

  refreshLaunchers(role)
  if failed == 0 then
    if sound then sound.complete() end
    ui.modal("UPDATE COMPLETE", {
      "Installed " .. info.remote.label,
      "Config & connections preserved.",
      "Rebooting system...",
    }, { "REBOOT" }, 3)
    computer.shutdown(true)
    return true
  else
    if sound then sound.alert() end
    ui.modal("UPDATE FAILED", { "Errors: " .. failed }, { "OK" })
    return false
  end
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
