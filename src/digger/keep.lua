-- MAXIM-ELECTRONICS // Item Whitelist v1.1
-- The screen WHITELIST: which types of items go into the chest, and item ids that always do. loot.lua applies it.
-- Loaded only while it is open (RAM).

local M = {}

local TYPES = { { "ore", "ORES, GEMS, DUSTS" }, { "stone", "STONE, COBBLESTONE" }, { "soil", "DIRT, SAND, GRAVEL, CLAY" }, { "plant", "WOOD, PLANTS" }, { "other", "EVERYTHING ELSE" } }

local function askId(ui, sound, ids)
  local text, note = "", "Paste: Insert key or middle mouse"
  while true do
    text = ui.prompt("WHITELIST", "ADD ITEM ID", {
      "minecraft:cobblestone = this item",
      "minecraft:stone:1 = only this kind (granite)",
      "chisel:* = everything from this mod", note }, "F3+H shows ids in the game", text, 80)
    if not text then return nil end
    local id, double = text:lower():match("^%s*(.-)%s*$"), false
    for i = 1, #ids do double = double or ids[i] == id end
    if #id > 0 and not id:find("[^%w_%-%.:/ *]") and not double then return id end
    note = double and "This one is in the list already." or "Letters, digits and _ - . : * only"
    sound.alert()
  end
end

-- save() writes the list to disk, idle() keeps the radio link alive. Returns "remote_cmd" when COMPLEX wants something.
function M.screen(ui, sound, loot, save, idle)
  local sel, top = 1, 1
  local ADD = #TYPES + 1
  while true do
    local ids, types = loot.ids, loot.types
    local w, h = ui.size()
    local n, rows = ADD + #ids, h - 5
    sel = math.min(sel, n)
    top = math.max(1, math.min(top, sel), sel - rows + 1)
    ui.header("ITEM WHITELIST", "IDS:" .. #ids)
    ui.box(1, 2, w, h - 3, "GOES INTO THE CHEST")
    for i = top, math.min(n, top + rows - 1) do
      local t = TYPES[i]
      ui.menuRow(3, 3 + i - top, w - 4, t and t[2] or i == ADD and "+ ADD ITEM ID" or ids[i - ADD], t and (types[t[1]] and "< KEEP >" or "< THROW >") or "", sel == i, t and 26 or w - 6)
    end
    ui.footer(n > rows and sel .. "/" .. n or "Ids win over types", sel > ADD and "[X]Remove [Q]Back" or "[Ent]Change [Q]Back")

    local k = ui.waitKey(1.5); idle()
    local changed = false
    if k == "remote_cmd" then return k
    elseif k == "up" then sel = (sel - 2) % n + 1
    elseif k == "down" then sel = sel % n + 1
    elseif k == "q" or k == "back" or k == "esc" then return
    elseif sel < ADD and (k == "enter" or k == "space" or k == "left" or k == "right") then
      local t = TYPES[sel][1]
      types[t], changed = not types[t] or nil, true
    elseif sel == ADD and (k == "enter" or k == "space") then
      local id = askId(ui, sound, ids)
      if id then ids[#ids + 1], sel, changed = id, n + 1, true end
    elseif sel > ADD and (k == "x" or k == "delete" or k == "enter") then
      if ui.modal("WHITELIST", { ids[sel - ADD], "Take it off the list?" }, { "REMOVE", "CANCEL" }) == 1 then table.remove(ids, sel - ADD); changed = true end
    end
    if changed then
      loot.setKeep({ types = types, ids = ids })
      local ok, err = save()
      if ok then sound.confirm() else sound.alert(); ui.modal("NOT SAVED", { tostring(err) .. ". The list is only used until the robot is switched off." }, { "OK" }) end
    end
  end
end

return M
