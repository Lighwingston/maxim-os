-- MAXIM-ELECTRONICS // Digger Configuration
-- User-editable settings (kept separate from core code).

return {
  -- Dump chest side relative to Home (0,0,0) when facing initial direction (+X):
  -- Options: "back", "up", "left", "right", "front"
  chestSide = "back",

  -- Energy thresholds (%)
  lowEnergyPct = 18,
  fullEnergyPct = 95,

  -- Inventory management
  minFreeSlots = 2,

  -- Tool management
  minToolDurability = 0.04, -- 4% durability triggers spare swap or return home
  slowSwingSec = 1.25,      -- Swing slower than this triggers Hammer <-> Excavator check (avoids hard-ore false swaps)

  -- Set to true if you install a Hover Upgrade (Tier 1 or 2)
  hasHoverUpgrade = false,

  -- Built-in PC speaker beeps (boot, start, low battery, alerts, complete)
  soundEnabled = true,

  -- Auto-resume countdown (seconds) after chunk unload / server restart
  autoResumeSec = 5,

  -- Persistent state file path on robot HDD
  statePath = "/maxim/digger_state.lua",

  -- Blocks dropped when "Trash Junk" is enabled on a task
  trashItems = {
    ["minecraft:cobblestone"] = true,
    ["minecraft:dirt"] = true,
    ["minecraft:gravel"] = true,
    ["minecraft:sand"] = true,
    ["minecraft:netherrack"] = true,
    ["minecraft:stone"] = true, -- granite/diorite/andesite/stone
  },
}
