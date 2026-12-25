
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
- **Robot Light Color:** every robot (current and future) glows in the COMPLEX yellow `0xF5B800`. `ui.init()` sets it (`ui.BRAND_YELLOW`), so robots only need to use the shared UI library. `ui.light(true)` = red for an error, blinking red (red > dark > red, `ui.light(true, dark)`) on low charge until the robot stands at the charger, `ui.light(false)` = back to yellow.
- **Sound:** wrist-watch style only: 0.05 s blips at 1760-1976 Hz from `sound.lua`, events differ by rhythm; low charge = two blips every 2 s on the way to the charger, errors repeat until answered (every 30 s after two minutes). No long or low tones (OpenComputers has no volume control).
- **Interaction & Layout Standard:**
  - Always keyboard-first (`↑/↓` or `W/S` navigate, `←/→` or `A/D` edit values/buttons, `Enter/Space` confirm, `Q/Esc/Backspace` back).
  - Consistent 4-zone layout: **Top inverted brand/status bar**, **Main framed panel**, **Status/telemetry hint line**, **Bottom inverted hotkey + BUILD corner bar**.
  - Reuse shared libraries (`maxim_ui.lua`, `sound.lua`, `updater.lua`, `boot.lua`, `autopilot.lua`) in flat `/maxim/` layout across all robots, terminals, and base controllers.

## Latest change

Shipped `BUILD 0.7.7`: the robot flies to the charger only when the battery is low. Before that: no more skipped blocks, never out of energy, whitelist in the main menu (0.7.6), nothing outside the area is ever dug and no more throwing after every swing (0.7.5), no more thin slices and the keep list (0.7.4), junk only when full and tools put in after the start (0.7.3), safe updates (0.7.2), digging and navigation of the DIGGER rewritten from scratch (0.7.0).
- **Fewer charger trips (0.7.7):** before, the robot also flew to a remote charger whenever it was at the dock with less than 60 % (mostly to empty its slots). Now only if less than 6 % of the battery would be left for digging (`TOP_UP` in `main.lua`, `nav.spare`); of 5 %, 15 %, 25 % and 35 % the smallest was the fastest. Power at the dock is still used on every visit. The reserve for the way to the charger is 1.8 times the way instead of 2.1, and a new job knows the length of a way flown before (`autopilot.known`), so with a 20k battery the first trip starts at 29-43 % instead of 36-55 % while the way is unknown. In 24 jobs: 95 flights instead of 131, at 24 % on average instead of 40 %, 5 % less time.
- **False CHEST FULL (0.7.7):** junk that stays on board for the pit no longer counts as a full chest (a mistake of 0.7.6, only with 16 slots).
- **Skipped blocks (0.7.6):** the robot counts items to know whether a 3x3 is empty, but redstone, lapis, gems, coal with Fortune or clay give several items for one block, so standing blocks were crossed off (mostly at the turns, where Shift takes one block only). Now `loot.lua` says which items come exactly one per block (`tools.oneEach`); a swing with others (`tools.vague`) or with more than 9 items proves nothing and is followed by a scan. `lookBack` in `miner.lua` scans the slices behind the robot at the end of every run and wherever the count was no proof (10 energy, about 6 % more per block). The simulator dropped exactly one item per block before and could not show this: `per`, `fortune`, `late` in `tests/digger_sim.lua`.
- **Never out of energy (0.7.6):** every place where the robot waits asks `guard()` in `main.lua`: at 5 % and not charging it saves, tells COMPLEX (`SWITCHED OFF`) and switches itself off; switched on again it resumes. Dialogs at the dock fly to the charger in time and ask again. `NO ROUTE` and `RETURN BLOCKED` try again less and less often and never without the energy for it. A charger taken by another robot is waited for, and the saved place only moves when power really comes in there.
- **Full chest (0.7.6):** the limit that sends the robot home and the one that asks `CHEST FULL` are the same now (`FULL`); before, with exactly two free slots it flew between dock and pit until it was empty.
- **Autopilot with little RAM (0.7.6):** in front of a big wall the search ended before the way around was found, and the robot gave up (9 of 35 test flights with 70 KB free). Now it forgets the dear directions, then goes to where the search got to. If it does not find the way home from the charger it goes back there, charges and tries again (3 times).
- **Worn hammer (0.7.6):** rock that only a worn-out hammer could break is no longer given up; the robot goes home and asks for a new one (`tools.worn = "stone"`).
- **Whitelist (0.7.6):** `[WHITELIST]` in the main menu, or Enter on the row "Keep Loot" (`keep.lua`).
- **Fence (0.7.5):** `tools.strike` asks `nav.reachesOut` (`M.fence`) before **every** swing which blocks the 3x3 would hit. If one lies outside the task, only the middle is taken, or nothing (`"edge"`). There is no way home through the wall any more. Only two answers of the player lift it: DIG WIDER (area less than 3 wide or high) and DIG ANYWAY (below). Every stop code that may end a layer is in the closed list `ENDS` in `miner.lua`: a new one has to go in there, or the layer loops.
- **Dock blocks (0.7.5):** chest, charger and OpenComputers blocks next to the dock are never touched, also where they stand inside the task (`nav.dockBlocks`, `nav.keep`, saved as `task.kept`).
- **WALLED IN (0.7.5):** in solid rock on all sides the first 3x3 always reaches out of the area. `nav.enter` tries every order of steps from the dock; if none works the robot asks and names the two blocks to dig free (`nav.wayIn`): ABORT / RETRY / DIG ANYWAY (breaks up to 5 blocks outside).
- **Position after a power cut (0.7.5):** the pose journal also says which move was under way (`moving`); `nav.settle` checks whether the robot got there, `nav.compareWalls` does it with the scanner over a ravine, where nothing is near. Robots without a scanner look before every move.
- **East without a compass (0.7.5):** three swings with exactly 9 items prove it (`tools.proveEast`); until then Shift is held near the border. Votes in `learnCut` are counted for each axis on its own.
- **Throwing (0.7.5):** with 16 slots and many kinds of blocks the robot threw the biggest stacks, the very kinds it was digging, and was full again after one swing. Now: full stacks, then stacks that have not grown for 40 swings, then the oldest (`loot.watch`). If small throws cost more time than the way home, it empties at the dock (`loot.waste`). Many kinds in 16 slots: 13-16 % less time.
- **No void (0.7.5):** over a world without bedrock the last layer stays as the floor (`miner.overVoid`): without one the robot has nothing to hold on to and never gets home.
- **Speed (0.7.5):** screen every 10 s, radio every 5 s, checkpoint every 32 steps (the position is still logged with every move), keys every 6th step: about 3 % less time in every kind of ground.
- **Fast tools never cut lengthwise (0.7.4):** a block that breaks at once (tool speed >= 30 x hardness, so soft ground from Efficiency III on, stone from VI on) is broken inside the click. CoFH then takes the 3x3 plane from the fake player's head, which always looks south (no script can turn it, so Shift is the only way in software; an excavator with Efficiency II or less never has the problem): swings to the world's **east and west** would cut 3 long, 3 high, 1 wide instead of across. So `tools.strike` holds **Shift on every front swing to the east or west**: what breaks at once is then exactly one block, and everything slower still a true 3x3, because OpenComputers lets go of Shift before the block breaks (checked in the bytecode of OpenComputers, CoFHCore and Thermal Innovation; Draconic Evolution tools not checked). North, south, up and down are right without it. `tools.thin(dir, kind, h, unsure)` says where a swing takes less than the 3x3, `miner.lua` books only the middle there (`axisOf` = `"one"`), `tidy()` takes the rest with up and down swings, and lanes run north-south in such ground (`tasks.variantCost`).
- **East and west** come from the compass only (`nav.lua`, `found`; a Navigation Upgrade tells it as well, also without a geolyzer). Every new start goes through `nav.startHere()`, which turns the compass along. Without both the robot finds out from the number of items, and until then a few thin slices are possible (up to 12).
- **Rules of the whitelist (0.7.4):** on the robot (`keep.lua`, loaded only while open): five item types (ore, stone, soil, plant, other) to KEEP or THROW, and item ids that always go into the chest: `mod:item`, `mod:item:1` (one damage value), `mod:*`, a bare item name or the displayed name. Saved in `/maxim/digger_keep.lua`, not touched by updates. `loot.classify` asks the ids first, then `config.lua`, then the types. `ui.prompt` is the shared text entry (typing and pasting).
- **Looks closer (0.7.4):** a block known only from far away that the tool in the hand did not suit is followed by a scan; before, whole stretches of dirt were dug one by one with the hammer. A scan reading that fits two kinds (`map.sure` = `"two"`) does not count as proof when items are counted.
- **Start check** also covers `digger.lua` itself: it must end with `return 0`.
- **Junk (0.7.3):** thrown only when few slots are free, until a third of them is free. If it comes back twice in a row (full again within 12 swings) it is thrown beside the dock (`loot.mode = "dock"`); if the server gives it back at once, it goes into the chest (`"chest"`). Why it came back in-game is not proven (OpenComputers only collects new drops; a stacking mod may merge them).
- **Tools** are looked at again at every START or RESUME. `NO 1x1 PICKAXE` only appears when the area really is less than 3 wide or high, or the AoE is set to 1x1; without any tool the question is `NO TOOL`.
- **Speed (0.7.3):** durability is read only when it can matter (`tools.checkDue`), a tool change takes 2 calls instead of 6. With Efficiency III-V about 23 % less time than 0.7.2 over 96 jobs; ordinary tools about 3 %. What is left is moves (0.4 s each), swings and throwing.
- **Structure:** `src/digger/miner.lua` (new) decides what to dig, `nav.lua` only moves (position, way home, flight limit), `tools.lua` does one swing and says what it brought in, `radar.lua` holds the map of the layer, `loot.lua` knows the filler blocks, `main.lua` only does service, screens and the task queue. Nothing is remembered as a plan: after every run the cheapest next one is chosen from the map (`nextRun`), so charging, power cuts and caves need no special treatment. In solid ground this gives the plain snake (lanes 1-2-3-4-5-6). Tried and dropped, because the ways got longer or stayed the same: a strict lane order on the bedrock floor, a price for crossing ravines.
- **No endless loops:** every decision must dig something or show something new; after 24 in a row that did not (`STALL`), the layer is ended and logged as `No progress`. After 6 places in a row that cannot be reached (`LOST`) the rest of that spot is left.
- **Always 3x3:** Shift does not make a hammer dig 1x1 (OpenComputers lets go of it before the block breaks, unless it breaks at once). Blocks of the other kind are collected over three slices and taken with the cheapest 3x3 swing (`takeAll`). If the middle is already gone, a filler block (one stack of cobblestone and one of dirt stay on board) goes there and is hit (`patch`): placing costs no energy. Single blocks only with a 1x1 tool or, on soft ground, the hammer. Areas less than 3 wide or high ask `NO 1x1 PICKAXE` (`task.wider`).
- **Energy** (server costs: move 15, turn 2.5, geolyzer scan or analyze 10, swing 0, filler 0): swings are the sensor. 9 items came in = the slice is empty; the robot scans only when fewer come in or the ground is not known to be solid (`assumeSolid`). Simulated: 16x16 pit 4.55 -> 2.64 energy per block, 32x32x20 4.46 -> 2.58, wild surface 6.92 -> 4.32, bedrock floors 5.56 -> 3.40. The time is about the same (swings and moves take what they take).
- **Borders:** the middle of a 3x3 always lies inside the task; the way there and home keeps to the same rule.
- **Autopilot** (`src/lib/autopilot.lua`, shared): every bump makes that direction dearer (`trip.bumps`); before, a robot could fly away from home for ever, looking for a way under the ground.
- **Update (0.7.2):** 0.7.1 crashed with `miner.lua:668 ... near <eof>`: half a file, left by a full disk or a floppy taken out while copying. Now every program file goes to `path.tmp`, its size is checked, and only then it replaces the old one (`store` in `updater.lua`); `version.lua` comes last, so an interrupted update is offered again; `updater.install` checks the free space first and changes nothing if it does not fit. `digger/main.lua` checks all modules at start (compiles, ends with `return M`) and repairs damaged ones from the floppy or GitHub (`updater.repair`). Every new module must end with `return M`. New shared or digger files go into `updater.lua` (the only list; `install.lua` and `tools/deploy.lua` use it), `make_bundle.py`, the start check in `digger/main.lua` and the file list in `tests/digger_sim.py`.
- **Kept from earlier builds:** ground height (`miner.survey` sets `task.shift`), learned tools (`/maxim/digger_blocks.txt`, `#2`), charger trips and battery margins (`charger.lua`, `nav.returnEnergyNeeded`, `nav.thrift`), radio power by distance, sight map on COMPLEX (`radar.picture` -> `sq`/`sm`/`eye`), state light and sounds.
- **Update test:** `python tests/update_sim.py` (about 20 s) runs installer, updater and repair on OpenOS's own file libraries from the OpenComputers jar, with a full disk, a floppy taken out and a power cut at every single step. Run it before changing anything that writes files.
- **Tests:** `python tests/digger_sim.py` (benchmark) and `--stress` (575 scenarios, also with `--lua 52`; needs `pip install lupa`), about 30 s each: run all before changing the digger. `night:` = nobody there for 7 hours. Any thin slice with a compass, energy below 150, any block out of the area and any broken chest or charger is a failure.
- **Known limits:** without a geolyzer fast tools leave some dirt; without a geolyzer leaves and logs stay (they cannot be told apart from air); a corner block needs a filler block on board, so give the robot a few cobblestones and dirt at the start; very hard blocks (obsidian) in the corner of the area stay without a 1x1 tool; without a geolyzer a power cut exactly during a refused move over a ravine shifts the saved position by one block (a Hover or Navigation Upgrade avoids it). Simulated only; not yet verified in-game.
