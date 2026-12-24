-- MAXIM-ELECTRONICS // COMPLEX Configuration (Base Control Computer)
-- User-editable settings (preserved across updates; also editable in 3: SETTINGS tab).

return {
  -- Visible host name advertised to nearby robots during discovery
  baseName = "MAXIM-COMPLEX",

  -- Allow robots to see this PC in their Available Hosts list
  discoverable = true,

  -- Preferred screen resolution on Tier 3 GPU/Screen (clamped to hardware max)
  maxW = 120,
  maxH = 38,

  -- Built-in PC speaker beeps
  soundEnabled = true,

  -- Seconds without telemetry before a paired unit is marked OFFLINE
  offlineTimeoutSec = 18,

  -- Require confirmation before dropping to OpenOS shell
  confirmShellExit = true,
}
