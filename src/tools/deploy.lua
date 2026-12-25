-- MAXIM-ELECTRONICS // installs from this floppy: DIGGER on a robot, COMPLEX on a PC.   deploy.lua [digger|complex]
local fs = require("filesystem")
local component = require("component")

local role = ...
if role ~= "digger" and role ~= "complex" then role = component.isAvailable("robot") and "digger" or "complex" end

local root = fs.get("/")
for drive, path in fs.mounts() do
  if path:sub(1, 5) == "/mnt/" and drive.address ~= root.address and fs.exists(path .. "/maxim/version.lua") then
    print("MAXIM-ELECTRONICS // DEPLOY [" .. role:upper() .. "] " .. path .. " -> /maxim")
    local ok, err = dofile(path .. "/maxim/updater.lua").install(path, role, false, function(i, total, file)
      print(string.format("[%2d/%d] %s", i, total, file))
    end)
    if ok then print("[DONE] Installed. Now run: reboot") else io.stderr:write("[FAIL] " .. tostring(err) .. "\n") end
    return
  end
end
io.stderr:write("[FAIL] No MAXIM-ELECTRONICS floppy found in /mnt\n")
