-- MAXIM-ELECTRONICS // Wireless & Linked-Card Fleet Link v1.0
-- Compact (~4.5 KB) Bluetooth-like pairing, authenticated telemetry, and anti-replay RPC.
-- Supports BOTH Tier 1/2 Wireless Modems (`modem`, port 4810) and Linked Cards (`tunnel`)!

local component = require("component")
local computer = require("computer")
local filesystem = require("filesystem")
local serialization = require("serialization")
local bit32 = require("bit32")

local M = {}

M.PORT = 4810
M.PAIR_PATH = "/maxim/paired.lua"

local modems = {}
local tunnels = {}
local dataCard = nil
local txSeq = 0
local rxSeqMap = {}

local function toHex(s)
  return (tostring(s or ""):gsub(".", function(c)
    return string.format("%02x", string.byte(c))
  end))
end

-- Fast, zero-dependency 64-bit keyed MAC (uses hardware Data Card SHA-256 when installed,
-- or compact Lua 5.2 bit32 FNV/DJB2 dual-mix fallback so 512KB robots never need extra cards!)
function M.sign(secret, payloadStr)
  local raw = tostring(secret or "") .. "|" .. tostring(payloadStr or "")
  if dataCard and dataCard.sha256 then
    local ok, digest = pcall(dataCard.sha256, raw)
    if ok and digest then
      return toHex(digest):sub(1, 16)
    end
  end
  local h1, h2 = 0x811C9DC5, 0x01000193
  for i = 1, #raw do
    local b = string.byte(raw, i)
    h1 = bit32.bxor(h1, b)
    h1 = (h1 * 16777619) % 4294967296
    h2 = ((h2 * 33) + bit32.bxor(b, i)) % 4294967296
  end
  return string.format("%08x%08x", h1, h2)
end

function M.randomHex(bytes)
  local t = {}
  local seed = math.floor((computer.uptime() * 100000) % 2147483647)
  local addr = computer.address() or "0000"
  for i = 1, #addr do seed = (seed * 31 + string.byte(addr, i)) % 2147483647 end
  math.randomseed(seed + txSeq * 7919)
  for _ = 1, (bytes or 8) do
    table.insert(t, string.format("%02x", math.random(0, 255)))
  end
  return table.concat(t)
end

function M.init()
  modems = {}
  tunnels = {}
  for addr in component.list("modem") do
    local p = component.proxy(addr)
    if p then
      pcall(p.open, M.PORT)
      if p.isWireless and p.isWireless() and p.setStrength then
        pcall(p.setStrength, 400)
      end
      table.insert(modems, p)
    end
  end
  for addr in component.list("tunnel") do
    local p = component.proxy(addr)
    if p then table.insert(tunnels, p) end
  end
  dataCard = component.isAvailable("data") and component.data or nil
  txSeq = math.floor((computer.uptime() * 10) % 100000)
  return (#modems + #tunnels) > 0
end

function M.hasRadio()
  return (#modems + #tunnels) > 0
end

function M.radioSummary()
  local parts = {}
  if #modems > 0 then table.insert(parts, "MODEM:" .. #modems) end
  if #tunnels > 0 then table.insert(parts, "LINK:" .. #tunnels) end
  return (#parts > 0) and table.concat(parts, "+") or "NO RADIO"
end

function M.loadStore(defaultTbl)
  if not filesystem.exists(M.PAIR_PATH) then return defaultTbl or {} end
  local f = io.open(M.PAIR_PATH, "r")
  if not f then return defaultTbl or {} end
  local src = f:read("*a")
  f:close()
  if not src or #src == 0 then return defaultTbl or {} end
  local fn = load(src, "paired", "t", {})
  if not fn then return defaultTbl or {} end
  local ok, tbl = pcall(fn)
  return (ok and type(tbl) == "table") and tbl or (defaultTbl or {})
end

function M.saveStore(tbl)
  local dir = filesystem.path(M.PAIR_PATH)
  if dir and not filesystem.exists(dir) then filesystem.makeDirectory(dir) end
  local ok, s = pcall(serialization.serialize, tbl)
  if not ok or not s then return false end
  local tmp = M.PAIR_PATH .. ".tmp"
  local f = io.open(tmp, "w")
  if not f then return false end
  f:write("return " .. s)
  f:close()
  if filesystem.exists(M.PAIR_PATH) then filesystem.remove(M.PAIR_PATH) end
  return filesystem.rename(tmp, M.PAIR_PATH)
end

local function rawTransmit(targetAddr, viaTunnel, rawStr)
  local sent = false
  if viaTunnel and #tunnels > 0 then
    for i = 1, #tunnels do
      if pcall(tunnels[i].send, rawStr) then sent = true end
    end
  end
  if targetAddr and not viaTunnel then
    for i = 1, #modems do
      if pcall(modems[i].send, targetAddr, M.PORT, rawStr) then sent = true end
    end
    if not sent and #tunnels > 0 then
      for i = 1, #tunnels do
        if pcall(tunnels[i].send, rawStr) then sent = true end
      end
    end
  elseif not targetAddr then
    for i = 1, #modems do
      if pcall(modems[i].broadcast, M.PORT, rawStr) then sent = true end
    end
    for i = 1, #tunnels do
      if pcall(tunnels[i].send, rawStr) then sent = true end
    end
  end
  return sent
end

function M.sendPacket(targetAddr, viaTunnel, pktType, body, secret, sessionId)
  txSeq = txSeq + 1
  local inner = {
    v = 1,
    t = pktType,
    src = computer.address(),
    sid = sessionId or 0,
    seq = txSeq,
    b = body or {},
  }
  local ok, innerStr = pcall(serialization.serialize, inner)
  if not ok or not innerStr then return false end
  local mac = secret and M.sign(secret, innerStr) or ""
  local envOk, envStr = pcall(serialization.serialize, { p = innerStr, m = mac })
  if not envOk or not envStr then return false end
  return rawTransmit(targetAddr, viaTunnel, envStr)
end

-- Parse a raw `modem_message` event into `{ type, src, senderAddr, viaTunnel, sid, seq, body, verify(secret) }`
function M.parseModemEvent(ev, localAddr, senderAddr, port, dist, payload)
  if ev ~= "modem_message" or type(payload) ~= "string" then return nil end
  local viaTunnel = (port == 0)
  if (not viaTunnel) and port ~= M.PORT then return nil end

  local fn = load("return " .. payload, "pkt", "t", {})
  if not fn then return nil end
  local okE, env = pcall(fn)
  if not okE or type(env) ~= "table" or type(env.p) ~= "string" then return nil end

  local fnP = load("return " .. env.p, "inner", "t", {})
  if not fnP then return nil end
  local okI, inner = pcall(fnP)
  if not okI or type(inner) ~= "table" or not inner.t then return nil end

  return {
    type = inner.t,
    src = inner.src or senderAddr,
    senderAddr = senderAddr,
    localAddr = localAddr,
    viaTunnel = viaTunnel,
    dist = dist or 0,
    sid = inner.sid or 0,
    seq = inner.seq or 0,
    body = inner.b or {},
    mac = env.m or "",
    rawInner = env.p,
    verify = function(secret, checkReplay)
      if not secret or secret == "" then return false end
      if M.sign(secret, env.p) ~= (env.m or "") then return false end
      if checkReplay then
        local key = tostring(inner.src or senderAddr) .. ":" .. tostring(inner.sid or 0)
        local last = rxSeqMap[key] or -1
        if (inner.seq or 0) <= last and ((last - (inner.seq or 0)) < 50000) then
          return false
        end
        rxSeqMap[key] = inner.seq or 0
      end
      return true
    end,
  }
end

return M
