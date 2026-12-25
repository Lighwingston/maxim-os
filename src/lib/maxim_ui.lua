-- MAXIM-ELECTRONICS // Industrial Terminal UI Library v2.1
-- Pure black canvas + Industrial Amber/Yellow (#F5B800) & Critical Red (#EF4444) accents.
-- Lua 5.2/5.3 compatible | Tier 1 (50x16 mono) & Tier 2/3 (color + touch).

local component = require("component")
local event = require("event")
local keyboard = require("keyboard")
local computer = require("computer")

local M = {}

M.BRAND = "MAXIM-ELECTRONICS"
M.BUILD_LABEL = ""

local gpu = nil
local screenW, screenH = 50, 16
local isColor = false
local msgHandler = nil

local THEME_MONO = {
  bg = 0x000000, fg = 0xFFFFFF,
  invBg = 0xFFFFFF, invFg = 0x000000,
  dimFg = 0xFFFFFF, accentFg = 0xFFFFFF,
  borderFg = 0xFFFFFF, dangerFg = 0xFFFFFF,
}

local THEME_COLOR = {
  bg = 0x000000, fg = 0xE6E6E6,
  invBg = 0xF5B800, invFg = 0x000000,
  dimFg = 0x7A7A7A, accentFg = 0xF5B800,
  borderFg = 0x4A432C, dangerFg = 0xEF4444,
}

M.BRAND_YELLOW = 0xF5B800 -- one corporate yellow for screens and robot lights
M.ALERT_RED = 0xFF0000    -- robot light: low charge or an error

-- Robot light: yellow = normal, red = alert, dark = the dark half of a blink. Costs 0.1 s, so only real changes are sent.
local lightNow = nil
function M.light(alert, dark)
  local color = dark and 0x000000 or alert and M.ALERT_RED or M.BRAND_YELLOW
  if lightNow == color or not component.isAvailable("robot") then return end
  lightNow = color
  pcall(component.robot.setLightColor, color)
end

M.keySound = nil -- function(): soft blip when moving through a menu

local theme = THEME_MONO

local function setColors(bg, fg)
  if not gpu then return end
  if gpu.getBackground() ~= bg then gpu.setBackground(bg) end
  if gpu.getForeground() ~= fg then gpu.setForeground(fg) end
end

function M.getGpu() return gpu end
function M.isColor() return isColor end
function M.setMessageHandler(fn) msgHandler = fn end

function M.setColor(bg, fg)
  setColors(bg or theme.bg, fg or theme.fg)
end

function M.init(opts)
  lightNow = nil
  M.light(false)
  if not component.isAvailable("gpu") then
    return false, "No GPU available"
  end
  opts = opts or {}
  gpu = component.gpu
  local maxW, maxH = gpu.maxResolution()
  screenW = math.min(maxW, opts.maxW or 80)
  screenH = math.min(maxH, opts.maxH or 25)
  gpu.setResolution(screenW, screenH)
  isColor = (gpu.maxDepth() >= 4)
  theme = isColor and THEME_COLOR or THEME_MONO
  M.clear()
  return true
end

function M.size() return screenW, screenH end

function M.clear()
  if not gpu then return end
  setColors(theme.bg, theme.fg)
  gpu.fill(1, 1, screenW, screenH, " ")
end

local function padRight(str, len)
  str = tostring(str or "")
  if #str > len then return str:sub(1, len) end
  return str .. string.rep(" ", len - #str)
end

function M.text(x, y, str, inverted, maxW)
  if not gpu then return end
  str = tostring(str or "")
  if maxW and #str > maxW then str = str:sub(1, maxW) end
  if inverted then setColors(theme.invBg, theme.invFg)
  else setColors(theme.bg, theme.fg) end
  gpu.set(x, y, str)
end

function M.colorText(x, y, str, fg, bg, maxW)
  if not gpu then return end
  str = tostring(str or "")
  if maxW and #str > maxW then str = str:sub(1, maxW) end
  if isColor then setColors(bg or theme.bg, fg or theme.fg)
  else setColors(theme.bg, theme.fg) end
  gpu.set(x, y, str)
end

function M.dimText(x, y, str, maxW)
  if not gpu then return end
  str = tostring(str or "")
  if maxW and #str > maxW then str = str:sub(1, maxW) end
  setColors(theme.bg, theme.dimFg)
  gpu.set(x, y, str)
end

-- Stylish badge helper: `[!]` red alert, `[!]` amber warn, `[+]` green ok
function M.badge(x, y, sym, fg, bg)
  if not gpu then return end
  if isColor then
    setColors(bg or 0xEF4444, fg or 0xFFFFFF)
  else
    setColors(theme.invBg, theme.invFg)
  end
  gpu.set(x, y, "[" .. tostring(sym or "!") .. "]")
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
    line = left:sub(1, math.max(1, screenW - #right - 1)) .. " " .. right
  end
  if isColor then
    setColors(0x16140D, 0xE6E6E6)
    gpu.set(1, 1, padRight(line, screenW))
    setColors(0x16140D, 0xF5B800)
    gpu.set(2, 1, M.BRAND)
  else
    setColors(theme.invBg, theme.invFg)
    gpu.set(1, 1, padRight(line, screenW))
  end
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
  local right = (M.BUILD_LABEL and #M.BUILD_LABEL > 0) and (" " .. M.BUILD_LABEL .. " ") or ""
  local line
  local gap = screenW - #left - #right
  if gap >= 1 then
    line = left .. string.rep(" ", gap) .. right
  elseif #right > 0 then
    line = left:sub(1, math.max(1, screenW - #right - 1)) .. " " .. right
  else
    line = padRight(left, screenW)
  end
  if isColor then
    setColors(0x16140D, 0xE6E6E6)
    gpu.set(1, keysY, padRight(line, screenW))
    if #right > 0 then
      setColors(0xF5B800, 0x000000)
      gpu.set(screenW - #right + 1, keysY, right)
    end
  else
    setColors(theme.invBg, theme.invFg)
    gpu.set(1, keysY, padRight(line, screenW))
  end
end

function M.box(x, y, w, h, title, borderOverride)
  if not gpu or w < 2 or h < 2 then return end
  local bCol = (isColor and borderOverride) or theme.borderFg
  setColors(theme.bg, bCol)
  local innerW = w - 2
  local top
  if title and #title > 0 then
    local tag = "-[ " .. title .. " ]-"
    if #tag > innerW then tag = tag:sub(1, innerW) end
    top = "+" .. tag .. string.rep("-", innerW - #tag) .. "+"
  else
    top = "+" .. string.rep("-", innerW) .. "+"
  end
  gpu.set(x, y, top)
  gpu.set(x, y + h - 1, "+" .. string.rep("-", innerW) .. "+")
  if isColor and title and #title > 0 then
    local tDisp = title:sub(1, math.max(0, innerW - 6))
    setColors(theme.bg, borderOverride or 0xF5B800)
    gpu.set(x + 4, y, tDisp)
    setColors(theme.bg, bCol)
  end
  if h > 2 then
    gpu.fill(x, y + 1, 1, h - 2, "|")
    gpu.fill(x + w - 1, y + 1, 1, h - 2, "|")
    setColors(theme.bg, theme.fg)
    gpu.fill(x + 1, y + 1, innerW, h - 2, " ")
  end
end

function M.hline(x, y, w, title)
  if not gpu or w < 2 then return end
  setColors(theme.bg, theme.borderFg)
  local innerW = w - 2
  if title and #title > 0 then
    local tag = "-[ " .. title .. " ]-"
    if #tag > innerW then tag = tag:sub(1, innerW) end
    gpu.set(x, y, "+" .. tag .. string.rep("-", innerW - #tag) .. "+")
    if isColor then
      setColors(theme.bg, 0xD4A017)
      gpu.set(x + 4, y, title:sub(1, math.max(0, innerW - 6)))
    end
  else
    gpu.set(x, y, "+" .. string.rep("-", innerW) .. "+")
  end
end

function M.menuRow(x, y, w, label, value, selected, labelW)
  if not gpu then return end
  labelW = labelW or 13
  local prefix = selected and "> " or "  "
  local val = value and tostring(value) or ""
  local line = (val ~= "") and (prefix .. padRight(label, labelW) .. ": " .. val) or (prefix .. label)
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
  local pct = string.format(" %3d%%", math.floor(ratio * 100 + 0.5))
  if isColor then
    setColors(theme.bg, theme.borderFg); gpu.set(x, y, "[")
    setColors(0xF5B800, 0x000000); gpu.set(x + 1, y, string.rep("=", filled))
    setColors(0x16140D, 0x4A432C); gpu.set(x + 1 + filled, y, string.rep("-", barW - filled))
    setColors(theme.bg, theme.borderFg); gpu.set(x + 1 + barW, y, "]")
    setColors(theme.bg, theme.fg); gpu.set(x + 2 + barW, y, pct)
  else
    setColors(theme.bg, theme.fg)
    gpu.set(x, y, "[" .. string.rep("#", filled) .. string.rep(".", barW - filled) .. "]" .. pct)
  end
end

function M.batteryPct()
  local maxE = computer.maxEnergy()
  if not maxE or maxE <= 0 then return 0 end
  return math.floor((computer.energy() / maxE) * 100 + 0.5)
end

local function inputFilter(ev, _, arg1)
  if ev == "key_down" or ev == "touch" or ev == "clipboard" then return true end
  if ev == "component_added" and arg1 == "filesystem" then return true end
  if msgHandler and ev == "modem_message" then return true end
  return false
end

local MENU_KEYS = {}
for _, n in ipairs({ "up", "down", "left", "right", "w", "a", "s", "d" }) do MENU_KEYS[keyboard.keys[n]] = true end

-- Step for number fields: 1, or 10 while Shift is held
function M.step() return keyboard.isShiftDown() and 10 or 1 end

function M.waitKey(timeout, textMode)
  local deadline = (timeout ~= nil) and (computer.uptime() + timeout) or nil
  while true do
    local waitT = deadline and math.max(0, deadline - computer.uptime()) or nil
    local ev, p1, p2, p3, p4, p5
    if waitT ~= nil then
      ev, p1, p2, p3, p4, p5 = event.pullFiltered(waitT, inputFilter)
    else
      ev, p1, p2, p3, p4, p5 = event.pullFiltered(inputFilter)
    end
    if not ev then return nil end
    if ev == "modem_message" and msgHandler then
      local wake = msgHandler(ev, p1, p2, p3, p4, p5)
      if wake then return wake end
      if timeout == 0 then return nil end
    elseif ev == "component_added" then
      return "media_added"
    elseif ev == "clipboard" then
      if textMode then return "paste", tostring(p2 or "") end
    elseif ev == "touch" then
      return "touch", math.floor(p2 or 0), math.floor(p3 or 0)
    elseif ev == "key_down" then
      local char, code = p2, p3
      if code == keyboard.keys.enter or code == keyboard.keys.numpadenter then return "enter" end
      if code == keyboard.keys.back then return "back" end
      if code == keyboard.keys.escape then return "esc" end
      if code == keyboard.keys.delete then return "delete" end
      if code == keyboard.keys.tab then return "tab" end
      if not textMode then
        if M.keySound and MENU_KEYS[code] then M.keySound() end
        if code == keyboard.keys.up or code == keyboard.keys.w then return "up" end
        if code == keyboard.keys.down or code == keyboard.keys.s then return "down" end
        if code == keyboard.keys.left or code == keyboard.keys.a then return "left" end
        if code == keyboard.keys.right or code == keyboard.keys.d then return "right" end
        if code == keyboard.keys.space then return "space" end
      else
        if code == keyboard.keys.up then return "up" end
        if code == keyboard.keys.down then return "down" end
        if code == keyboard.keys.left then return "left" end
        if code == keyboard.keys.right then return "right" end
      end
      if char and char >= 32 and char <= 126 then
        return textMode and string.char(char) or string.lower(string.char(char))
      end
      return nil
    end
  end
end

-- One line of text, typed or pasted. text = what is there already. Returns the text, or nil after Esc
function M.prompt(title, boxTitle, lines, hint, text, maxLen)
  while true do
    M.header(title, "")
    M.box(1, 2, screenW, screenH - 3, boxTitle)
    for i = 1, #lines do M.text(3, 3 + i, lines[i], false, screenW - 4) end
    M.text(3, 5 + #lines, "> " .. text:sub(-(screenW - 8)) .. "_", true, screenW - 4) -- (a long one: its end)
    M.footer(hint, "[Ent]OK [Esc]Cancel")
    local k, pasted = M.waitKey(nil, true)
    if k == "esc" then return nil
    elseif k == "enter" then return text
    elseif k == "back" then text = text:sub(1, -2)
    elseif k == "paste" then text = (text .. pasted:gsub("%c", "")):sub(1, maxLen)
    elseif k and #k == 1 and #text < maxLen then text = text .. k end
  end
end

-- Break long lines at spaces so nothing is cut off
local function wrap(lines, width)
  local out = {}
  for i = 1, #lines do
    local line, long = "", #tostring(lines[i]) > width
    if not long then line = tostring(lines[i]) end
    for word in (long and tostring(lines[i]) or ""):gmatch("%S+") do
      if #line > 0 and #line + 1 + #word > width then out[#out + 1] = line; line = word
      else line = (#line > 0) and (line .. " " .. word) or word end
    end
    out[#out + 1] = line
  end
  return out
end

-- `opts.every` = function called about every 3 s while the dialog waits (repeating alarm).
-- Modal dialog with optional countdown and danger style (`opts.danger = true` renders red border + `[!]` icon)
function M.modal(title, lines, buttons, countdownSec, opts)
  buttons = buttons or { "OK" }
  opts = opts or {}
  local isDanger = opts.danger == true
  local boxW = math.min(screenW - 4, 48)
  lines = wrap(lines, boxW - (isDanger and 8 or 4))
  if countdownSec and #lines > 0 and #lines[#lines] > boxW - 10 then lines[#lines + 1] = "" end -- room for "(10s)"
  local opened = computer.uptime()
  local nextCall = opened + 3
  local boxH = math.min(screenH - 2, #lines + 6)
  local bx = math.floor((screenW - boxW) / 2) + 1
  local by = math.floor((screenH - boxH) / 2) + 1
  local sel = 1
  local deadline = countdownSec and (computer.uptime() + countdownSec) or nil

  while true do
    M.box(bx, by, boxW, boxH, title, isDanger and 0xEF4444 or 0xF5B800)
    local maxLines = boxH - 5
    for i = 1, math.min(#lines, maxLines) do
      local txt = lines[i]
      if deadline and i == #lines then
        txt = txt .. " (" .. math.max(0, math.ceil(deadline - computer.uptime())) .. "s)"
      end
      if isDanger and i == 1 and isColor then
        M.badge(bx + 2, by + i, "!", 0xFFFFFF, 0xEF4444)
        M.colorText(bx + 6, by + i, txt, 0xFCA5A5, 0x000000, boxW - 8)
      else
        M.text(bx + 2, by + i, txt, false, boxW - 4)
      end
    end

    local totalBtnW = 0
    for i = 1, #buttons do
      totalBtnW = totalBtnW + #buttons[i] + 4
      if i < #buttons then totalBtnW = totalBtnW + 2 end
    end
    local curX = bx + math.max(2, math.floor((boxW - totalBtnW) / 2))
    local btnY = by + boxH - 2
    local btnRanges = {}
    for i = 1, #buttons do
      local lbl = "[ " .. buttons[i] .. " ]"
      btnRanges[i] = { x1 = curX, x2 = curX + #lbl - 1 }
      if isColor and i == sel then
        M.colorText(curX, btnY, lbl, 0x000000, isDanger and 0xEF4444 or 0xF5B800, boxW - 4)
      else
        M.text(curX, btnY, lbl, i == sel, boxW - 4)
      end
      curX = curX + #lbl + 2
    end

    local key, tx, ty = M.waitKey(deadline and 0.25 or opts.every and 1 or nil)
    if opts.every and computer.uptime() >= nextCall then opts.every(); nextCall = computer.uptime() + (computer.uptime() - opened < 120 and 3 or 30) end -- (nobody there: less often)
    if opts.stop and opts.stop() then return 0 end
    if key == "touch" and ty == btnY then
      for i = 1, #btnRanges do
        if tx >= btnRanges[i].x1 and tx <= btnRanges[i].x2 then return i end
      end
    elseif key == "left" then
      deadline = nil; sel = (sel - 2) % #buttons + 1
    elseif key == "right" or key == "tab" then
      deadline = nil; sel = sel % #buttons + 1
    elseif key == "enter" or key == "space" then
      return sel
    elseif key == "back" or key == "esc" or key == "q" then
      return #buttons
    elseif key ~= nil and key ~= "touch" and key ~= "pair_req" and key ~= "pair_done" then
      deadline = nil
    end

    if deadline and computer.uptime() >= deadline then return 1 end
  end
end

function M.cleanup()
  if gpu then
    setColors(0x000000, 0xFFFFFF)
    gpu.fill(1, 1, screenW, screenH, " ")
  end
end

return M
