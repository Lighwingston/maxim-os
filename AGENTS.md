
# McSkill HiTech 1.12.2 (OpenComputers) — Project Rules and Engineering Standard

## Core Vision & Quality Bar

- Build reliable, modular, TPS-friendly, and resource-efficient **OpenComputers (OpenOS / Lua)** scripts for **McSkill HiTech 1.12.2**. McSkill's minecraft folder: C:\Users\toffi\McSkill\clients\Hitech1122jvm21, you can see the mods list, etc.
- **No fragile hacks or blind copy-pasting.** Every script must survive real multiplayer server conditions: chunk unloads/reloads, server restarts, limited RAM, strict OpenComputers per-tick CPU budgets ("too long without yielding"), temporarily missing components, and region/claim boundaries.
- **Verify mod APIs before coding against them.** Mod forks and custom server addons expose specific component names and methods. Never invent or guess Adapter APIs—inspect live components in-game first, or cross-check verified OpenComputers / McSkill HiTech 1.12.2 sources before writing integration code.
- **Verify and investigate** Use provided mods folder and obligatory web search tool to search and investigate about API, features, code.
- **Keep code compact, clean, and well-organized.** Separate configuration, hardware/mod adapters, core logic, and UI rendering. Favor lightweight, maintainable Lua modules over bloated frameworks unless complexity is justified. 
- **Keep programs and in-world base structure compact, clean, and well-organized.** Think about resources and crafts when providing instructions how to build mechanisms, what to optimize and so on. 

## Server & Mod Ecosystem (`McSkill HiTech 1.12.2`)

- **Base Platform:** Minecraft `1.12.2`, OpenComputers + OpenOS.
  - **Lua dialect rule:** OpenComputers defaults to **Lua 5.2** (with optional **Lua 5.3** mode toggled on the CPU). Write portable **Lua 5.2-compatible** code unless the user explicitly targets Lua 5.3 (avoid Lua 5.4 syntax, avoid Lua 5.3-only `//` or bitwise operators `& | ~ << >>` when targeting 5.2—use `bit32` or explicitly note 5.3 requirement).
  - Do not assume standard desktop Lua OS capabilities (`os.execute`, local sockets, arbitrary C libraries); stick to OpenOS libraries (`component`, `event`, `computer`, `filesystem`, `term`, `serialization`, `internet`, `thread`, `robot`, `sides`, `colors`, `shell`, `rc`).
- **OpenComputers & Peripheral Addons on Server:**
  - **OpenComputers:** Computers, Server Racks, Microcontrollers, Robots, Drones, Tablets, Holograms, 3D Printers, Adapters, Redstone I/O, Network/Tunnel/Linked Cards, Internet Cards.
  - **Computronics:** Chat Box, Radar, Sound/Noise cards, Camera, Tape Drives.
  - **OpenSecurity:** Mag/RFID Card Readers, Biometric Scanners, Keypads, Security/Keypad Doors, Alarms, Turrets, Entity/Player Detectors.
  - **OpenGlasses2** (AR HUD) and **OpenScreens** (flat screens).
- **Industrial & Tech Mods (integration targets via Adapter / Redstone / Robot):**
  - **AE2 Stack:** AE2 UEL (Void Edition), AE2FC (fluid crafting), NAE2, Lazy AE2, Nova ECO AE Extension, AE2 Stuff.
  - **Power, Reactors & Storage:** Industrial Craft 2 Experimental (+ Advanced Machines), **VoidStudio Hitech Reactors**, **Flux Networks**, Draconic Evolution, Ender IO (+ Endergy), Thermal Foundation / Cultivation / Innovation.
  - **Multiblocks & Processing:** Modular Machinery CE (+ VoidStudio Extended MMCE / Advanced Technologies), Forestry (+ Gendustry, Binnie's Mods, BeeBetterAtBees).
  - **World context:** `/warp world` (claimed base world), `/warp mining` (resource world, periodic resets, no claims).

## Hardware Tiers, Deployment & Runtime Constraints

- **Match hardware to stage & budget:** Do not demand Tier 3 Server Racks, multiple T3 GPUs, or maxed RAM when a Tier 1–2 case, single screen, or Microcontroller solves the task. Always state minimum required OC components and tier before/with each script.
- **Deployment workflow (Local Workspace -> GitHub -> In-Game OpenOS):**
  - Author, format, and organize scripts locally in this repository.
  - **Auto-push & Ready Commands:** After finishing and verifying any code change, always `git add`, `git commit`, and `git push` to `origin main` automatically without waiting to be asked, then finish the response with exact, ready-to-paste OpenOS commands (`wget -f ...`, `install.lua ...`, etc.) for updating the Base PC and Robots.
  - Deploy/update in-game cleanly via `wget -f <raw_url> <target>` (or a small project installer/updater script) rather than manual in-game `edit` pasting.
  - Keep user-editable `config.lua` (nicknames, thresholds, component UUIDs, webhooks) separate from core code so updates never overwrite local settings.
- **Runtime resilience rules:**
  - **Yielding & Memory:** Yield properly in every loop (`event.pull(...)`, `os.sleep(...)`). Keep memory footprint tight; avoid unbounded tables/logs in RAM and detach `event.listen` handlers cleanly on exit.
  - **Component resilience:** Resolve peripheral proxies safely (`component.list`, `component.proxy`). Handle missing, disconnected, or chunk-unloaded components gracefully without crashing the entire daemon.
  - **Fail-closed safety:** Automation controlling dangerous or sensitive blocks (reactors, power cutoffs, security doors) must default to a safe state on boot, error, or timeout, and support clean auto-start (`rc` daemon or `.shrc` / `autorun.lua`).
  - **Permissions & Claims:** Autonomous world-modifying scripts (Robots/Drones) inside claimed regions may require claim member permissions for the OpenComputers fake player or specific server settings; verify block-break/interact permissions on a single test block before running bulk operations.

## Inspection, Testing & Research Discipline

- **Live API discovery first:** Because server forks (such as *VoidStudio Hitech Reactors*, *AE2 UEL/AE2FC*, *Modular Machinery CE*, or *Flux Networks*) may expose non-standard methods, never guess method names. Use/provide a small component inspection snippet (`component.methods(addr)` / `component.doc(addr, method)`) to capture exact signatures from the live block in-game before building drivers.
- **Local static & logic checks before deploy:**
  - Check Lua syntax locally before pushing/deploying (`luac -p` or local Lua 5.2/5.3 interpreter if available).
  - Verify no accidental globals, clean `local` scoping, valid `require` paths, and proper error handling (`pcall`/`xpcall` around network/peripheral calls).
  - When testing pure algorithms offline on PC (state machines, grid/pathing math, formatting, parsing), isolate them from OpenOS APIs or use thin mock shims.
- **Verify against live behavior:** Clearly distinguish what has been checked offline (syntax, pure logic) from what requires live verification in-game on McSkill HiTech 1.12.2 (exact component API names, screen resolution/palette on target GPU tier, power draw, chunk reload recovery, claim permissions).

## Working Style & Communication

- **Co-design before writing big systems:** Discuss goals, available in-game resources/OC tiers, physical block layout (Adapters, cables, Redstone I/O), and architecture tradeoffs with the user before generating large multi-file systems.
- **Ask when context is missing:** Ask concise, targeted questions whenever component tier, installed peripherals, exact mod block types, or desired failure behavior are unclear.
- **Explain mod & hardware wiring plainly:** The user knows Lua well, while mod mechanics may be unfamiliar or handled together with a teammate. Whenever a script interacts with a specific mod block (e.g., AE2 Controller vs ME Interface, Flux Controller vs Storage, Reactor chambers, OpenSecurity readers), clearly explain:
  1. Which physical block the Adapter/cable must touch.
  2. What OpenComputers components/upgrades are required inside the PC/Robot.
  3. What the API reads/controls and how fail-safes behave.
- Keep only the latest project/script checkpoint below if tracking ongoing work.

## Security, Access Control & Code Protection

- **Realistic Threat Model:**
  - Treat player-side threats (screen hijacking, disk theft, wireless sniffing, packet replay, unauthorized terminal use) as **100% preventable**.
  - Treat server-side file inspection (admins/moderators browsing `world/opencomputers/<uuid>/` or inspecting `wget` URLs) with **practical deterrence and secret isolation**: keep human-readable source out of deployed HDDs when requested, never store plaintext passwords/tokens/keys in Lua files, and keep obfuscation/encryption lightweight enough not to trigger server anti-lag/anti-cheat alarms or OOM crashes.
  - **OpenComputers Bytecode Constraint:** Never rely on `string.dump()` or precompiled Lua bytecode for protection—OpenComputers restricts `load()` to text mode (`"t"`) by default for JVM safety. All runtime decryption must yield valid Lua 5.2/5.3 source text in memory.

- **Always-On Terminal & Kiosk Hardening:**
  - **Prevent Shell Escape (`Ctrl+Alt+C`):** On any always-on control terminal or exposed screen, block standard OS interrupts (`event.shouldInterrupt = function() return false end` or explicit interrupt trapping) so users cannot drop into the OpenOS shell. Provide an authenticated admin/maintenance exit path (e.g., password/keycard + dev mode) instead.
  - **Physical Isolation:** Design deployments so Computer Cases, Server Racks, HDDs, and Adapters sit inside protected rooms/claims; expose only Screens, Keyboards, or OpenSecurity readers where user interaction is needed.
  - **No Plaintext Credentials:** Never store user PINs, admin passwords, or override codes in plaintext. Store salted hashes (`SHA-256` via Data Card or pure-Lua fallback) and compare hashes cleanly.
  - **Fail-Closed Auth & Interlocks:** If a module disconnects, fails authentication, or throws a decryption error, deny access and keep critical safety/security locks engaged.

- **Inter-Module Network Security (Modular Base Bus):**
  - **Prefer Physical/Private Channels for Critical Modules:** Use wired cables or Linked Cards (`tunnel`) for safety-critical links (reactor cutoffs, main power, security doors) wherever practical, reserving wireless modems for mobile/remote modules.
  - **Authenticated Encryption:** Encrypt and authenticate all wireless (and untrusted wired) inter-module traffic.
    - *Standard tier:* Use OpenComputers **Data Card** (Tier 2/3) hardware primitives (`AES` encryption + `HMAC`/`SHA-256` or `ECDH`/`ECDSA`).
    - *Early-wipe fallback:* If Data Card is unavailable, clearly mark wireless links as unauthenticated/lightweight-obfuscated until upgraded, or use a compact pure-Lua stream cipher + MAC without blowing per-tick CPU budgets.
  - **Anti-Replay & Module Identity:** Every control/command packet must include a sender/module ID, an incrementing sequence counter or nonce (plus timestamp/uptime window where applicable), and message authentication. Silently drop unauthenticated, malformed, or replayed packets.

- **Code Protection & Build Pipeline (`src/` vs. `dist/`):**
  - **Strict Source / Build Separation:** Write clean, modular, documented Lua in `src/`. Never hand-edit obfuscated code. Generate deployable artifacts into `dist/` (git-ignored or separate release branch/output) via a repeatable local build script.
  - **Lua 5.2-Safe Minification & Encryption:**
    - When building protected `dist/` artifacts, strip comments/whitespace, shorten local identifiers safely, and optionally wrap modules in an encrypted container decrypted at boot in RAM (`load(plaintext, name, "t", env)`).
    - **Respect OC Boot Limits:** Keep encrypted/minified payloads compact and split large systems into lazy-loaded modules; never produce multi-megabyte single-line blobs that trigger OpenComputers OOM errors or `"too long without yielding"` during decryption/parsing.
  - **Key Separation (No Keys Next to Ciphertext):** If encrypting scripts on HDD, never store the decryption key on the same disk as the encrypted modules. Keep the key in a separate **EEPROM** bootloader, enter it interactively at boot, or fetch it over a secure internal channel from an isolated master key node.

- **Secret Hygiene:**
  - Never commit real keys, admin PIN hashes, private URLs, webhooks, or server-specific secrets into tracked repository files. Keep local secret configs (`secrets.lua` / `.env`) excluded via `.gitignore`, with `.example` templates tracked instead.

## Brand Identity & UI Standard (`MAXIM-ELECTRONICS`)

- **Brand Name:** `MAXIM-ELECTRONICS` — shared corporate system across all machines/robots; individual programs use plain unit names without `-OS` suffixes (header format: `MAXIM-ELECTRONICS // <UNIT>`, e.g. `MAXIM-ELECTRONICS // DIGGER`).
- **Build Stamp & Auto-Update:** Every screen displays the system build stamp (`BUILD <X.Y.Z>` from `src/lib/version.lua`) right-aligned in the bottom-right corner of the footer bar. All machines share `src/lib/updater.lua` to auto-detect newer builds on inserted media and prompt with a BIOS update dialog.
- **Visual Style (90s Industrial BIOS / Black Terminal):**
  - Pure black `#000000` background with crisp white/light-gray text (`#FFFFFF` on Tier 1 monochrome; `#DCDCDC` + `#808080` dim + `#FFB000` accent on Tier 2/3 color).
  - Inverted high-contrast highlight bars (`bg=#FFFFFF / #E8E8E8`, `fg=#000000`) for headers, active menu selections, action buttons, and bottom hotkey bars.
  - Clean corporate text without fluff; ASCII box-drawing frames (`+-[ TITLE ]----+`, `|`) that render identically across Tier 1 (`50×16`) and Tier 2/3 (`80×25`) screens.
- **Robot Light Color:** every robot (current and future) glows in the COMPLEX yellow `0xF5B800`. `ui.init()` sets it (`ui.BRAND_YELLOW`), so robots only need to use the shared UI library. `ui.light(true)` = red for low charge or an error, `ui.light(false)` = back to yellow.
- **Sound:** wrist-watch style only: 0.05 s blips at 1760-1976 Hz from `sound.lua`, events differ by rhythm; low charge repeats like an alarm clock, errors repeat until answered. No long or low tones (OpenComputers has no volume control).
- **Interaction & Layout Standard:**
  - Always keyboard-first (`↑/↓` or `W/S` navigate, `←/→` or `A/D` edit values/buttons, `Enter/Space` confirm, `Q/Esc/Backspace` back).
  - Consistent 4-zone layout: **Top inverted brand/status bar**, **Main framed panel**, **Status/telemetry hint line**, **Bottom inverted hotkey + BUILD corner bar**.
  - Reuse shared libraries (`maxim_ui.lua`, `sound.lua`, `updater.lua`, `boot.lua`, `autopilot.lua`) in flat `/maxim/` layout across all robots, terminals, and base controllers.

## Latest change

Shipped `BUILD 0.6.2` (ground height, skipped stripes, empty battery). Ground: the layer grid starts at the real top of the ground (`task.shift`, decided once in the first layer with ground, big areas are looked over completely first; `radar.emptyRows` / `map.high`), so the robot stands in the middle of the wall and not in front of the air above it; layers stay flat, following every bump was slower. Skipped blocks: an interrupted run gives up only the part up to the obstacle (`checkRun(..., stopAt)`), `nav.cross` stops at blocks anywhere in the 3x3 lane, runs in areas wider than 32 are checked when done, and a robot at the dock of a pit about 30 deep goes down to look instead of ticking the layers off unseen (`scout`). Energy: the cost of a move is measured (`nav.moveCost`), the battery is also checked during long looks and before every flight (way there + way home), the margin shrinks when a trip dug hardly anything (`nav.thrift`), climbing out of a pit without walls stops trying in time (`climb`), the saved charger is looked up again on low battery, a dock without power shows `NO POWER`. From 0.6.1 (tools and energy): Tools: vanilla blocks report the right tool and are never re-learned; mod blocks switch after a slow swing only for 5 min (`trial`) and are saved only after a fast swing proves it (`digger_blocks.txt` starts with `#2`, older files are ignored: one slow swing next to water used to save "dirt = hammer" for good). A worn excavator sends the robot home (`tools.worn`) instead of digging dirt with the hammer. Energy (server costs: move 15, geolyzer scan or analyze 10 whatever the size, radio 0.05 per block of strength and packet): one scan covers 7 slices and lasts 3 steps (1 in mixed ground), air pieces and cleanly walked runs are not scanned again; `remote.lua` sets the radio power from the distance (x2.5, because stone weakens the signal over the whole way) as long as COMPLEX answers with `HI` every 20 s, otherwise full power. The next lane is looked at before turning into it (`advance(..., look)`), so there are hardly any refused moves. From 0.6.0: (0) Route: with a geolyzer the digger no longer follows a fixed snake. `radar.lua` keeps a map of the layer (`newMap` / `look` / `nextRun`: bits per lane, false = not seen yet), scans everything within 32 blocks and always takes the cheapest next run of blocks, or flies just far enough to see more (`digMapped` in `digger/main.lua`); in solid ground this gives the usual snake. Before leaving for blocks more than 13 moves away it digs the pile below first (2 layers, 8 with `hasHoverUpgrade`); in mostly empty wide areas the next 3 layers are scouted on the same flight (`map.ahead`). Unloaded world parts read as air, so far views are only believed when a 64 high column there shows ground (`reach`). Failed runs come back once (`again`). Blind robots still walk the snake (`digRun` serves both). COMPLEX shows the map live (`radar.picture` -> telemetry `sq`/`sm`/`eye` -> `seenState` in `complex/robots.lua`). Shift = steps of 10 in both task editors (`ui.step`). (1) Digging: nothing is left behind the robot - what 3x3 cannot take (leaves, wood, mixed corners) goes block by block from inside the slice (`nav.sweepRing`), every lane is tidied before turning; lanes/layers that overlap finished ones (size not divisible by 3) always come last, so the robot stands in the centre of full walls; over deep caves it sinks, crosses and climbs back (`nav.cross`); without a geolyzer it works by drops and swing time (`workBlind`, warns at the start); `tools.lua` learns the right tool per mod block from the swing time (`/maxim/digger_blocks.txt`), because CoFH tools go by block material, which no component reports (moss_block says pickaxe but needs the excavator; leaves suit neither tool). An unbreakable block is no longer taken for bedrock. (2) `loot.lua`: only ores & co. are kept, unknown items are kept and logged (`keepItems` / `trashItems` in `config.lua`). (3) `src/lib/autopilot.lua` = shared autopilot for all robots: flies to world coordinates, never swings, learns obstacles, reuses the best route; `src/digger/charger.lua` uses it for the remote charger (SYSTEM > CHARGER). A Navigation Upgrade knows its position only inside its map, so places are saved per "frame": map, Waypoint block (no map needed, 400 blocks) or typed from F3; direction always comes from the upgrade. (4) State light and watch-style alarms (`mood()` in `digger/main.lua`). New shared or digger files must be added to `updater.lua`, `install.lua` (2 lists), `make_bundle.py` and the file list in `tests/digger_sim.py`. Offline simulator: `python tests/digger_sim.py` (benchmark) and `--stress` (231 scenarios; needs `pip install lupa`) - run both before changing the digger. Known limits: without a geolyzer about 1 % of the blocks stay; a power cut exactly during a refused move over a cave shifts the saved position by one block (a Hover Upgrade avoids it); the bumpy bedrock floor is best effort. `nav.step` looks before every travel move on purpose: a power cut during a bump would shift the saved position by one block. Simulated only; not yet verified in-game.
