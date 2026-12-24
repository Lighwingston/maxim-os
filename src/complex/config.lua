-- MAXIM-ELECTRONICS // COMPLEX Configuration (Base Control Computer)
-- User-editable settings (preserved across updates).

return {
  -- Base station name displayed on paired robots and top bar
  baseName = "MAXIM-COMPLEX",

  -- Preferred screen resolution on Tier 3 GPU/Screen (clamped to hardware max)
  maxW = 120,
  maxH = 38,

  -- Built-in PC speaker beeps (boot, incoming pair request, alerts)
  soundEnabled = true,

  -- Seconds without telemetry before a paired robot is marked OFFLINE
  offlineTimeoutSec = 18,

  -- Require confirmation before dropping to OpenOS shell from main screen
  confirmShellExit = true,
}
