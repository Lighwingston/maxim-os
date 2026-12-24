-- MAXIM-ELECTRONICS // 90s BIOS Terminal UI Library
-- Lua 5.2 compatible | Designed for OpenComputers Tier 1 (50x16) and up.

local component = require("component")
local event = require("event")
local keyboard = require("keyboard")
local computer = require("computer")

local M = {}

local THEME_MONO = {
  bg = 0x000000,
  fg = 0xFFFFFF,
  invBg = 0xFFFFFF,
  invFg = 0x000000,
  dimFg = 0xFFFFFF,
  accentFg = 0xFFFFFF,
}

local THEME_COLOR = {
  bg = 0x000000,
  fg = 0xDCDCDC,
  invBg = 0xE8E8E8,
  invFg = 0x000000,
  dimFg = 0x808080,
  accentFg = 0xFFB000,
}

local theme = THEME_MONO

local function setColors(bg, fg)
  if not gpu then return end
  if gpu.getBackground() ~= bg then
    gpu.setBackground(bg)
  end
  if gpu.getForeground() ~= fg then
    gpu.setForeground(fg)
  end
end

M.BRAND = "MAXIM-ELECTRONICS"
M.BUILD_LABEL = ""

local gpu = nil
local screenW, screenH = 50, 16
local isColor = false
local msgHandler = nil

function M.getGpu() return gpu end
function M.isColor() return isColor end
function M.setMessageHandler(fn) msgHandler = fn end

function M.init(opts)
  if not component.isAvailable("gpu") then
    return false, "No GPU available"
  end
  opts = opts or {}
  gpu = component.gpu
  local maxW, maxH = gpu.maxResolution()
  -- Robots/BIOS default to 50x16 / 80x25; COMPLEX on T3 GPU can request wider desktop (e.g. 120x38 or full max)
  local capW = opts.maxW or 80
  local capH = opts.maxH or 25
  screenW = math.min(maxW, capW)
  screenH = math.min(maxH, capH)
  gpu.setResolution(screenW, screenH)
  isColor = (gpu.maxDepth() >= 4)
  theme = isColor and THEME_COLOR or THEME_MONO
  M.clear()
  return true
end

function M.size()
  return screenW, screenH
end

function M.clear()
  if not gpu then return end
  setColors(theme.bg, theme.fg)
  gpu.fill(1, 1, screenW, screenH, " ")
end

local function padRight(str, len)
  str = tostring(str or "")
  if #str > len then
    return str:sub(1, len)
  end
  return str .. string.rep(" ", len - #str)
end

function M.text(x, y, str, inverted, maxW)
  if not gpu then return end
  str = tostring(str or "")
  if maxW and #str > maxW then
    str = str:sub(1, maxW)
  end
  if inverted then
    setColors(theme.invBg, theme.invFg)
  else
    setColors(theme.bg, theme.fg)
  end
  gpu.set(x, y, str)
end

function M.dimText(x, y, str, maxW)
  if not gpu then return end
  str = tostring(str or "")
  if maxW and #str > maxW then
    str = str:sub(1, maxW)
  end
  setColors(theme.bg, theme.dimFg)
  gpu.set(x, y, str)
end

function M.header(title, rightText)
  if not gpu then return end
  local left = " " .. M.BRAND .. " // " .. tostring(title or "")
  local right = rightText and (tostring(rightText) .. " ") or ""
  local gap = screenW - #left - #right
  local line
  if gap >= 1 then
    line = left .. string.rep(" ", gap) .. right
  else
    local avail = math.max(1, screenW - #right - 1)
    line = left:sub(1, avail) .. " " .. right
  end
  setColors(theme.invBg, theme.invFg)
  gpu.set(1, 1, padRight(line, screenW))
end

function M.setBuildLabel(label)
  M.BUILD_LABEL = tostring(label or "")
end

function M.footer(statusText, keysText)
  if not gpu then return end
  local statusY = screenH - 1
  local keysY = screenH
  setColors(theme.bg, theme.dimFg)
  gpu.set(1, statusY, padRight(" " .. tostring(statusText or ""), screenW))

  local left = " " .. tostring(keysText or "")
  local right = (M.BUILD_LABEL and #M.BUILD_LABEL > 0) and (M.BUILD_LABEL .. " ") or ""
  local line
  local gap = screenW - #left - #right
  if gap >= 1 then
    line = left .. string.rep(" ", gap) .. right
  elseif #right > 0 then
    local avail = math.max(1, screenW - #right - 1)
    line = left:sub(1, avail) .. " " .. right
  else
    line = padRight(left, screenW)
  end
  setColors(theme.invBg, theme.invFg)
  gpu.set(1, keysY, padRight(line, screenW))
end

function M.box(x, y, w, h, title)
  if not gpu or w < 2 or h < 2 then return end
  setColors(theme.bg, theme.fg)
  local innerW = w - 2
  local top
  if title and #title > 0 then
    local tag = "-[ " .. title .. " ]-"
    if #tag > innerW then
      tag = tag:sub(1, innerW)
    end
    top = "+" .. tag .. string.rep("-", innerW - #tag) .. "+"
  else
    top = "+" .. string.rep("-", innerW) .. "+"
  end
  local bottom = "+" .. string.rep("-", innerW) .. "+"
  gpu.set(x, y, top)
  gpu.set(x, y + h - 1, bottom)
  if h > 2 then
    gpu.fill(x, y + 1, 1, h - 2, "|")
    gpu.fill(x + w - 1, y + 1, 1, h - 2, "|")
    gpu.fill(x + 1, y + 1, innerW, h - 2, " ")
  end
end

function M.hline(x, y, w, title)
  if not gpu or w < 2 then return end
  setColors(theme.bg, theme.fg)
  local innerW = w - 2
  if title and #title > 0 then
    local tag = "-[ " .. title .. " ]-"
    if #tag > innerW then tag = tag:sub(1, innerW) end
    gpu.set(x, y, "+" .. tag .. string.rep("-", innerW - #tag) .. "+")
  else
    gpu.set(x, y, "+" .. string.rep("-", innerW) .. "+")
  end
end

function M.menuRow(x, y, w, label, value, selected, labelW)
  if not gpu then return end
  labelW = labelW or 13
  local prefix = selected and "> " or "  "
  local lbl = padRight(label, labelW)
  local val = value and tostring(value) or ""
  local line
  if val ~= "" then
    line = prefix .. lbl .. ": " .. val
  else
    line = prefix .. label
  end
  line = padRight(line, w)
  if selected then
    setColors(theme.invBg, theme.invFg)
  else
    setColors(theme.bg, theme.fg)
  end
  gpu.set(x, y, line)
end

function M.progressBar(x, y, barW, ratio)
  if not gpu then return end
  ratio = math.max(0, math.min(1, ratio or 0))
  local filled = math.floor(barW * ratio + 0.5)
  local bar = "[" .. string.rep("#", filled) .. string.rep(".", barW - filled) .. "]"
  local pct = string.format(" %3d%%", math.floor(ratio * 100 + 0.5))
  setColors(theme.bg, theme.fg)
  gpu.set(x, y, bar .. pct)
end

function M.batteryPct()
  local maxE = computer.maxEnergy()
  if not maxE or maxE <= 0 then return 0 end
  return math.floor((computer.energy() / maxE) * 100 + 0.5)
end

-- Normalize OpenComputers key_down event (also handles floppy insert & optional background modem messages)
local function keyOrMediaFilter(ev, _, arg1)
  if ev == "key_down" then return true end
  if ev == "component_added" and arg1 == "filesystem" then return true end
  if msgHandler and ev == "modem_message" then return true end
  return false
end

function M.waitKey(timeout)
  local deadline = (timeout ~= nil) and (computer.uptime() + timeout) or nil
  while true do
    local waitT = nil
    if deadline ~= nil then
      waitT = math.max(0, deadline - computer.uptime())
    end
    local ev, p1, p2, p3, p4, p5
    if waitT ~= nil then
      ev, p1, p2, p3, p4, p5 = event.pullFiltered(waitT, keyOrMediaFilter)
    else
      ev, p1, p2, p3, p4, p5 = event.pullFiltered(keyOrMediaFilter)
    end
    if not ev then
      return nil
    end
    if ev == "modem_message" and msgHandler then
      local wake = msgHandler(ev, p1, p2, p3, p4, p5)
      if wake then return wake end
      if timeout == 0 then return nil end
    elseif ev == "component_added" then
      return "media_added"
    elseif ev == "key_down" then
      local char, code = p2, p3
      if code == keyboard.keys.up or code == keyboard.keys.w then return "up" end
      if code == keyboard.keys.down or code == keyboard.keys.s then return "down" end
      if code == keyboard.keys.left or code == keyboard.keys.a then return "left" end
      if code == keyboard.keys.right or code == keyboard.keys.d then return "right" end
      if code == keyboard.keys.enter or code == keyboard.keys.numpadenter then return "enter" end
      if code == keyboard.keys.back or code == keyboard.keys.escape then return "back" end
      if code == keyboard.keys.space then return "space" end
      if code == keyboard.keys.tab then return "tab" end
      if code == keyboard.keys.delete then return "delete" end
      if char and char >= 32 and char <= 126 then
        return string.lower(string.char(char))
      end
      return nil
    end
  end
end

-- Blocking modal dialog with optional countdown auto-confirm
function M.modal(title, lines, buttons, countdownSec)
  buttons = buttons or { "OK" }
  local boxW = math.min(screenW - 4, 44)
  local boxH = math.min(screenH - 2, #lines + 6)
  local bx = math.floor((screenW - boxW) / 2) + 1
  local by = math.floor((screenH - boxH) / 2) + 1
  local sel = 1
  local deadline = countdownSec and (computer.uptime() + countdownSec) or nil

  while true do
    M.box(bx, by, boxW, boxH, title)
    local maxLines = boxH - 5
    for i = 1, math.min(#lines, maxLines) do
      local txt = lines[i]
      if deadline and i == #lines then
        local rem = math.max(0, math.ceil(deadline - computer.uptime()))
        txt = txt .. " (" .. rem .. "s)"
      end
      M.text(bx + 2, by + i, txt, false, boxW - 4)
    end

    -- Render buttons centered on bottom inner row
    local totalBtnW = 0
    for i = 1, #buttons do
      totalBtnW = totalBtnW + #buttons[i] + 4
      if i < #buttons then totalBtnW = totalBtnW + 2 end
    end
    local curX = bx + math.max(2, math.floor((boxW - totalBtnW) / 2))
    local btnY = by + boxH - 2
    for i = 1, #buttons do
      local lbl = "[ " .. buttons[i] .. " ]"
      M.text(curX, btnY, lbl, i == sel, boxW - 4)
      curX = curX + #lbl + 2
    end

    local waitT = deadline and 0.25 or nil
    local key = M.waitKey(waitT)
    if key == "left" then
      deadline = nil
      sel = (sel - 2) % #buttons + 1
    elseif key == "right" or key == "tab" then
      deadline = nil
      sel = sel % #buttons + 1
    elseif key == "enter" or key == "space" then
      return sel
    elseif key == "back" or key == "q" then
      return #buttons
    elseif key ~= nil then
      deadline = nil
    end

    if deadline and computer.uptime() >= deadline then
      return 1
    end
  end
end

function M.cleanup()
  if gpu then
    setColors(0x000000, 0xFFFFFF)
    gpu.fill(1, 1, screenW, screenH, " ")
  end
end

return M
