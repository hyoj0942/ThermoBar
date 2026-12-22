# ThermoBar Architecture

A macOS 13+ menu bar temperature monitor and fan controller. Universal binary for Apple Silicon and Intel.
Values marked "measured" in this document were read directly on the development machine (Mac16,8, M4 Pro, macOS 26.3).

## References and scope

- SMC key and sensor information comes from open-source projects (exelban/stats, macos-smc-fan, smcFanControl,
  VirtualSMC SDK, Linux macsmc-hwmon) and from measurements on the development machine.
- Design principles:
  - Fan writes are done by a separate root daemon (the helper). Without the helper, the app is monitoring-only.
  - Fan speed is only ever raised. ThermoBar never sets a speed below what macOS chose.
  - The helper returns the fans to macOS on its own, not only on a normal quit but also on force quit, crash and sleep.

## Module layout

```
ThermoBar/
├─ Sources/CThermalBridge   C: the 80-byte SMC parameter struct (_Static_assert), private IOHID declarations
├─ Sources/ThermalKit       Swift library shared by the app, CLI and helper
│   ├─ SMCTypes.swift        FourCC, SMCKeyInfo, SMCValue, SMCCodec (decoding by data type)
│   ├─ SMCConnection.swift   Read-only AppleSMC client (keyInfo cache, key enumeration)
│   ├─ HIDThermalSensors     IOHIDEventSystemClient temperature sensors
│   ├─ SensorCatalog.swift   Platform detection, key/name → category, placeholder-value filter
│   ├─ ThermalSampler.swift  One temperature + fan snapshot (ThermalSnapshot)
│   ├─ ThermalHistory.swift  Ring buffer of samples, EMA, downsampling for the charts
│   ├─ FanPolicy.swift       FanPolicy (mode, rules), RuleEngine, SafetyGovernor, Smoother — pure logic
│   ├─ ModeSelection.swift   Decides what choosing a mode does (install, wait, apply) — pure function
│   ├─ DisplayFormat.swift   Formats helper status text for display (°F, fan numbering, Korean)
│   └─ HelperProtocol.swift  XPC protocol, path constants, HelperStatus
├─ Sources/FanControlKit    FanController (acquire, hold, release), ControlLoop (1 s decision loop) — helper and CLI only
├─ Sources/ThermoBarHelper  Root launchd daemon (XPC server, owns every release path)
├─ Sources/tbctl            CLI: read commands + sudo `fan-test` / `fan-release`
├─ Sources/ThermoBarApp     SwiftUI app in an NSStatusItem menu (talks to the helper through HelperClient)
└─ Resources/helper-tool.sh Helper install and removal (run through the macOS administrator dialog)
```

Privilege boundary: SMC writes are exposed only through `@_spi(Privileged)`, and only `FanControlKit`, the helper and the CLI import it.
The real boundary is the kernel: writes from an unprivileged process are rejected with `kIOReturnNotPrivileged` (verified by a test on this Mac).

## SMC module

- `IOServiceMatching("AppleSMC")` → `IOServiceOpen(type 0)` → `IOConnectCallStructMethod(selector 2)`.
  The command goes in the struct's `data8`: 5 read, 6 write, 8 key by index, 9 key info.
- The struct layout lives in the C target, and `sizeof == 80` is checked at compile time (defining it in Swift invites padding mistakes).
- Results are checked at two levels: `kern_return_t` and `output.result` (0x84 key not found, 0x82 bad command, 0x86 not writable).
- Decoding follows the key's dataType, not the CPU architecture, because T2 Intel Macs also use `flt `.
  - `flt ` little-endian float32, `ioft` LE 48.16, `ui*`/`si*`/`fpXY`/`spXY` big-endian.
- Reads do not need root (measured). Writes do (an unprivileged write gets `kIOReturnNotPrivileged`).

Measured fan keys (M4 Pro): `FNum=2`, `F0Ac/Mn/Mx/Tg` flt, `F0Md` ui8, `Ftst` ui8.
F keys with the writable bit (0x40): `F%dTg`, `F%dMd`, `Ftst`, `FBAD`, `FOFC`. Fan control writes only `F%dTg`, `F%dMd` and `Ftst` (plus `FS! ` on Intel models without `F%dMd`). This is a convention of `FanController`; `SMCConnection.write` itself does not enforce an allow-list.
**`F%dMn` is not writable**, so overriding the minimum RPM does not work on M4.
`F%dMd` values: 0 auto, 1 forced, 3 system (managed by thermalmonitord). The UI shows both 0 and 3 as automatic.

M5 spelling: on an M5 Max (Mac17,6) the mode keys are `F0md`/`F1md` (lowercase, writable, value 0) and `F0Md` returns key-not-found (0x84); `Ftst` does not exist. SMC keys are case-sensitive, so `FanModeKey.detect` probes fan 0 for `F0Md` first, then `F0md`, once at startup. The sampler, `FanController` and crash recovery all build keys through the detected `FanModeKey`. Everything written here as `F%dMd` means "the detected spelling"; the 0/1/3 value table above is measured on M4 Pro only (M5: 0 observed, 1 per public reports). If detection fails, crash detection (`isDirty`) still checks both spellings. Without `Ftst` the acquire is the direct `md=1` write only; if it does not latch within 1.5 s, the controller reports a timeout and backs off as on other Macs. `tbctl status`/`fans` and `tbctl fan-test` print the detected pattern (e.g. `mode key F%dmd`), and `HelperStatus.controlStyle` carries it.

## Temperature sensor module

Apple Silicon uses two sources together.

| Source | Measured (M4 Pro, macOS 26.3) |
|---|---|
| HID (`PrimaryUsagePage 0xff00 / PrimaryUsage 5`, event type 15) | `PMU tdie1…14`, `NAND CH0 temp`, `gas gauge battery`. Each name appears three times (one per PMU) → max per name. `PMU tdev*` reads about −9200 °C (invalid). The M1/M2 names `pACC/eACC/GPU MTR` are absent |
| SMC `T***` keys (318, mostly flt) | Classified with a 20 s per-core load test: `Tp*` P-cores (+47 °C), `Te*` E-cores (+6 °C), `Tg*` GPU (+2 °C, conduction only), `Ts*` SoC |

- Powered-down core sensors report placeholder values such as −4.0 / 0 / 1.5 / 2.2 / 5.2 / exactly 40.0, in groups of three → removed by `SensorCatalog.isValid`.
  The 40.0 rule applies only to core-family (`Tp`/`Te`/`Tf`) `flt ` keys, because battery (0.1 °C steps), NAND (1 °C) and `ioft` (0.5 °C) sensors can genuinely read 40.0.
- M3 has no `Tp` keys and reports cores as `Tf` (per the exelban/stats tables; not verified on hardware). Only on machines without `Tp`, `Tf1x/Tf2x` → GPU and the remaining `Tf` → CPU.
- Representative values: CPU = max of valid P/E-core sensors (SoC die max if all are off), GPU = max of `Tg*`.
- Intel: `TC*` (CPU), `TG*` (GPU), sp78 and so on. Not verified (no Intel machine) — see "Verification" below.

## Fan control

### Processes

```
ThermoBar.app (user)                   ThermoBarHelper (root, launchd daemon)
  Status item menu UI                    NSXPCListener("io.thermobar.helper")
  ThermalMonitor (reads)   ── XPC ──▶      ControlLoop: SafetyGovernor → RuleEngine → FanController
  Stores and sends FanPolicy               Lease watch; releases on disconnect, SIGTERM and sleep
```

- Install: there is no signing certificate, so a legacy LaunchDaemon is used instead of `SMAppService.daemon`.
  Choosing Manual or Temp Rules (or Reinstall Fan Helper… in Settings) → macOS administrator dialog → `helper-tool.sh install`
  installs `/Library/PrivilegedHelperTools/io.thermobar.helper` and `/Library/LaunchDaemons/io.thermobar.helper.plist`
  (`RunAtLoad`, `KeepAlive`, `MachServices`) and starts it with `launchctl bootstrap system`.
- Client check: at install time the app's cdhash (each of the arm64 and x86_64 slices) is read, and a
  `cdhash H"…" or cdhash H"…"` requirement is written to a root-owned file. The helper applies it with
  `NSXPCListener.setConnectionCodeSigningRequirement`, so only that exact build of the app can connect.
  Rebuilding the app therefore requires reinstalling the helper (Settings → Reinstall Fan Helper…).
- XPC: `setPolicy(JSON)`, `renewLease()` (every 5 s), `status()`, `releaseFans()`.
- **Rule evaluation and emergency protection run inside the helper.** Protection keeps working if the app hangs or dies.
- Modes: System Auto / Manual (fixed %) / Temp Rules. 0% = fan minimum RPM, 100% = maximum RPM.
  Temp Rules is a stepped form of a custom fan curve.
- Speed is only raised: ThermoBar never writes a target below the one macOS was using just before control was taken.

### Apple Silicon write sequence (M3/M4, based on public research; measured on M4 Pro)

1. Acquire: first record each fan's system `Tg` (never below `Mn`). Try writing `F%dMd=1` directly; if that fails (0x82 etc.), write `Ftst=1` → wait about 3 s → retry `F%dMd=1` (up to ~10 s). If it does not succeed in time, give up and run the release sequence.
2. Hold: **ThermoBar itself clamps** `F%dTg` to [Mn, Mx] (the SMC does no range check; a 0 RPM report has been seen on M4 Max).
   Every 1–2 s, read `Md` and `Ftst` first. Rewrite `Tg` only if `Md == 1` and `Ftst` is unchanged.
   If `Md` is not 1 or `Ftst` has been cleared, **treat control as lost and stop writing.** Notify the app; re-acquire only by repeating step 1 with backoff (30 s → 2 min → 5 min). This avoids taking turns writing against thermalmonitord.
3. Release: for each fan, first write `F%dTg` back to the recorded system value (or `Mn`), then `F%dMd=0`. Do not touch `Tg` after `Md=0` (writing 0 risks overwriting the system target with 0).
   Write `Ftst=0` **only after the last fan is released.** `F0Md=0` alone is not enough: while `Ftst=1` remains, thermalmonitord cannot take control back (per public research).
   After writing the release, read `F%dMd` back until it shows automatic (shared 1.5 s budget). Fans not confirmed by then stay pending: they are re-checked every tick and the release is rewritten at most every 10 s.
4. After wake, start again from step 1.

Measured on M4 Pro: `Md=1` latches directly, so `Ftst` is not needed there. See "Verification".

### Intel write sequence (not verified; needs Intel hardware)

- If `F%dMd` exists (T2 and others), use the same mode-key method as Apple Silicon, without `Ftst`.
- If `F%dMd` does not exist, use `FS! ` (ui16 bitmask, bit n = force fan n). Acquire sets the bit and then writes `F%dTg`; release clears the bit.
  If `F%dMn` was changed, restore its original value.
- Crash recovery also checks `FS! != 0`. The read path already shows the mode from `FS! ` when `F%dMd` is absent.

### Recovery matrix

| Situation | Handled by | Action |
|---|---|---|
| App quits normally | App → helper | Calls `releaseFans()` (waits up to 1.5 s for the reply), then exits |
| App crashes | Helper | XPC connection invalidated (primary signal) → release all. Connections are registered before `resume()`, so a late call from a dead connection cannot keep the helper thinking the app is present |
| App hangs | Helper | 30 s lease expires → release all. While in Manual or Temp Rules, the app uses `ProcessInfo.beginActivity` to prevent App Nap and timer coalescing |
| Helper gets SIGTERM | Helper | Releases all from a `DispatchSourceSignal`, then exits |
| Helper crash or SIGKILL | launchd + helper | On restart, if any of `Ftst==1`, mode ≠ 0 (except 3) or `FS! ≠ 0` holds, release all unconditionally (up to ~10 s gap before restart). The `Tg` left by the crashed process is not macOS's, so an acquire within 10 s of that one release takes the fan's actual speed (`F%dAc`) as the floor instead. This applies only once, never to later normal releases |
| System sleep | Helper | Releases on `kIOMessageSystemWillSleep` from `IORegisterForSystemPower` → `IOAllowPowerChange` |
| Emergency temperature | Helper | See below |

### Emergency protection

A plain "switch when ≥ 95 °C" on the instantaneous maximum does not work on this hardware.
On M4 Pro the P-core maximum reaches 95–104 °C during ordinary work (measured: 95 °C while building, 104.5 °C under a `yes` load),
so manual settings would keep being overridden. The rules are:

- Signal: the hotter of CPU and GPU (4 s EMA of the hottest sensor, plus the raw peak).
- Trigger: the EMA stays ≥ L for 10 s, or the raw peak stays ≥ L + 10 °C for 3 s. L is the user's emergency limit, `FanPolicy.emergencyLimit`: 95–105 °C, default 100. The helper validates it, and a policy without the field decodes as 100, so old and new app/helper builds interoperate.
  Why it is adjustable: under ordinary sustained load, the smoothed hottest sensor on this M4 Pro sits at about 92–100 °C (99.8 °C measured on 2026-12-21). With L = 100 the override fired often and then rarely cleared. The upper bound of 105 (115 raw) keeps the override meaningful.
- Action (default): **pin every fan at maximum RPM (`Mx`).** The principle is that an emergency action never reduces cooling.
  Handing control back to System Auto would slow the fans at the hottest moment whenever the user's target is above the system target (e.g. manual 7000 RPM vs auto about 2500 RPM).
  System Auto release is used only (1) as a fallback when writes fail, and (2) when the user's target is at or below the current system target.
- Recovery: return to the user's setting after the EMA stays ≤ L − 5 °C **and** the raw peak stays below L + 10 °C for 30 s (hysteresis). Until 0.5.0 this was ≤ 90 °C for 60 s, which sustained load rarely allowed. A raw peak at the limit, or a sensor read gap, restarts the 30 s. Short read gaps do not reset the trigger timers (fail-safe). Changing L keeps the current state and timers.
- Logging: the helper writes `emergency on: <reason>; avg CPU … GPU …, peak …`, `emergency changed after N s: …` (overheat ↔ sensor loss) and `emergency off after N s; …` to `/Library/Logs/ThermoBarHelper.log`, so how often it fires can be measured. A helper that exits during an emergency writes `emergency off: helper exiting`.
- Compatibility: `HelperConstants.protocolVersion` is 2 from this change. A version-1 helper decodes the policy without `emergencyLimit` and keeps 100 °C. When the connected helper reports version 1, Settings says so and the chart's limit line stays at 100 °C until the helper is reinstalled.
- If neither a CPU nor a GPU temperature can be read for 5 s, the governor enters a separate sensor-loss state and the helper releases to System Auto, since there is nothing to judge by.

### Temp Rules mode

- Input: EMA (4 s time constant) of the CPU and GPU representative values. Rules: "<CPU|GPU|Hottest> ≥ N °C → P %", up to 8.
- The highest % among active rules wins. If no rule applies, control goes back to macOS.
- Release hysteresis (default 4 °C). When lowering speed, wait 15 s after the last raise (prevents fan noise oscillation).
- Fan presence has three states: `FNum` reads 0 → no fans (monitoring only); SMC or `FNum` read fails → unknown (control disabled, with a warning); 1 or more → fans present.

## Observability dashboard (time series, smoothing, charts)

```
ThermalMonitor (1 s sampling, background queue)
  └─ ThermalHistory  RingBuffer<ThermalSample> of 900 = 15 min, in memory only
       ThermalSample: timestamp, cpuAvg, cpuPeak (raw max), gpuAvg, gpuPeak, fanRPMs, cpuEMA, gpuEMA
       EMA: α = 0.25 per sample (time constant about 3.5 s). Missing values are carried for up to 5 samples, then dropped
  ├─ MenuBarLabel     Sparkline + Temp (default) / Compact 2-Line / Minimal Text — template NSImage, monospaced digits
  └─ PopoverView      Header (CPU/GPU EMA, Peak badge, hover values) + HistoryCharts (temperature 30–115°, RPM mini) + 1m/5m/15m
```

- The displayed numbers and main lines are **the EMA of the average** (like CloudWatch's Average statistic). The maximum is shown separately as a dashed peak line and the Peak badge.
  On this Mac the average and the maximum differ by about 20 °C under load (measured: average 93–97 °C, maximum 114–117 °C).
- The 15 min range is reduced to 300 buckets. Averages stay averages and maxima stay maxima, so spikes are not lost.
- The display EMA and the safety logic are fully separate. The helper samples on its own;
  the 110 °C tier fires when **the raw peak is ≥ 110 °C for 3 s in a row**, and the 100 °C tier when the 4 s EMA is ≥ 100 °C for 10 s.
- Cost: about 3.3% of one core at steady state. Sensor reads (318 SMC keys + HID) take 0.8%; the rest is the per-second menu bar redraw.
  Verified that the popover body is not evaluated while the popover is closed.
- Temp Rules and the safety logic use **the 4 s smoothed value of the hottest sensor**, not the on-screen average EMA. The rule editor says so.
- If the gap between samples exceeds 3 s (sleep etc.), the EMA restarts and the chart line breaks. The 15 min range uses 3 s buckets on absolute time, so past segments do not shift.
- Safety state is reset only when the loop stops driving the fans. Switching between Manual and Temp Rules does not cancel an emergency in progress.

## Build and signing constraints

- Builds with the Command Line Tools only, no Xcode.app: `Scripts/bundle.sh` (builds arm64 and x86_64 separately, then `lipo`), `Scripts/test.sh`.
- This Mac has **zero** code-signing identities. The read-only app is fine with ad-hoc signing.
  Registering with `SMAppService.daemon` needs an Apple-issued certificate (at least Apple Development; Developer ID and notarization for distribution).
  Without one, development uses a manual `/Library/LaunchDaemons` install + `launchctl bootstrap` instead.
- App Sandbox is not used (it blocks access to the AppleSMC user client).

## Verification

Emergency protection input: the hotter of CPU and GPU (4 s EMA ≥ 100 °C for 10 s, or raw peak ≥ 110 °C for 3 s) → all fans to maximum RPM.
Fixed after a safety review (three perspectives + adversarial verification): fans are not held during backoff; touched fans are tracked in `touched` so every release path writes Md=0;
control is refused if FNum/Mn/Mx cannot be read; the acquire wait is cancellable (aborts within 50 ms on SIGTERM or sleep); exit happens inside the queue on shutdown;
policy values are range-checked; the install script verifies and installs only a copy of the app placed in a root-only temporary folder (no TOCTOU).
Remaining limitation: the install script itself sits inside an app bundle the user can write to. This is inherent to installing through the administrator dialog without a certificate,
and goes away with Developer ID signing + `SMAppService`.

Also verified for fan control: unit tests for the rule engine, emergency protection and encoding; kernel rejection of unprivileged writes (on hardware);
that the cdhash requirement admits only the installed app (`codesign --verify -R`); UI rendering.
**Hardware write check (`sudo tbctl fan-test 4000 20`, 2026-12-18, M4 Pro / macOS 26.3)**:
acquired with a direct `Md=1` write in 0.06–0.21 s (no `Ftst` needed), converged to the target ±30 rpm in about 3 s, held for 20 s.
On release, writing `Md=0` succeeds at once, but an immediate read still shows 1 for a moment → release now waits until Md reads back as 0.
Afterwards Md=0, Ftst=0, and the target RPM dropped back under macOS control.
**Helper on hardware (2026-12-21, M4 Pro / macOS 26.3, from `/Library/Logs/ThermoBarHelper.log`)**:
- Install, connection and takeover in Manual and Temp Rules: acquire in about 1 s per fan, held at the target ±60 rpm.
- Release read-back after `Md=0`: 0.05–0.22 s across 20+ releases.
- SIGTERM (helper reinstall): `release: signal 15`, both fans read back as released within 1 s, then the new helper re-acquired.
- Sleep in Manual mode: on `kIOMessageSystemWillSleep` both held fans were released and read back (0.19–0.22 s) before the
  sleep was allowed; on wake (`HasPoweredOn`) both were re-acquired within 1 s. In these runs the system woke again within
  about a second (no `Entering Sleep state` entry in `pmset -g log`), so a long sleep has not been observed; the helper path is the same.
- Lid close with external displays attached does not sleep the Mac (clamshell mode), so it is not a sleep test.

- App crash (`kill -9` on the app in Manual mode): within the same second the helper logged `client disconnected: returning
  fans to macOS`, both fans read back as released in 0.07 s and showed `mode auto (0)`; after reopening the app,
  both fans were re-acquired within 6 s.

**Not yet done**: release by lease expiry when the app hangs but keeps its connection, and a long sleep.

- Verified: SMC reads, HID reads, key enumeration, sensor classification (load test) and fan values on M4 Pro + macOS 26.3;
  universal build; running the x86_64 binary under Rosetta; popover rendering (light and dark); unit tests;
  code review from two perspectives + adversarial verification (confirmed defects fixed).
- Not verified: a real Intel Mac (sp78/fpe2 paths, Intel key classification), a fanless model (M-series MacBook Air) on hardware,
  M1–M3 HID names and M3 `Tf` classification, the Intel `FS! ` path, menu bar icon clicks (offscreen rendering used instead).

## Fan helper install flow (2026-12-21)

- There is no separate install step. Choosing Manual or Temp Rules while the helper is missing or rejects this build shows the administrator dialog right away.
  The decision logic is in `ThermalKit/ModeSelection.swift` (pure function, tested); `HelperClient.selectMode` carries it out.
- The chosen mode is shown only as `pendingMode`, and is saved and applied after the helper actually responds. On cancel, install failure or 10 s without a response, the mode returns to System Auto with a one-line reason.
- Choosing while connecting (`.connecting`) waits for a response without installing. But if the heartbeat is retrying a helper that rejected this build, that counts as a failure and the reinstall dialog appears.
- If an established connection drops (helper restart, wake), the app reconnects once right away. Only a connection that never succeeded is left as `.failed`.
- Cancelling the dialog changes nothing (the existing connection stays). Remove switches the mode to System Auto only if removal succeeds.
- The dialog and the install script run in a child `/usr/bin/osascript` process (`do shell script … with administrator privileges`), so the main thread stays free. The earlier in-process `NSAppleScript` blocked it for as long as the dialog was open; opening the app again from Finder meanwhile produced "the application is not responding". Measured: the dialog belongs to SecurityAgent, which goes to the front at window layer 1000 and takes the keyboard by itself, so no activation step is needed. The requester shown is osascript; our prompt text names ThermoBar. `ModeSelection.privilegedResult` maps exit status and stderr (`… execution error: <text> (<number>)`, −128 = cancelled) to the result. Quitting while the dialog or the script runs is deferred (`applicationShouldTerminate` → `.terminateLater`) until osascript exits, so a root script is never orphaned half-way; cancelling the dialog ends the wait at once. While the script stops the helper on purpose, a dropped connection shows as connecting, not as a refusal. The in-app update is disabled during this time.
- Opening the app again while it runs (Finder, Spotlight) opens the dashboard, so an app without a window or Dock icon visibly answers.
- Control is raise-only (the macOS target RPM at takeover is the floor). This is stated under the mode picker and in its help text.
- Preview check: `--select-mode <mode> --simulate-install cancel|fail|pending`. Previews never run the real install script.

## Menu bar dashboard and settings (2026-12-21)

- The dashboard is the custom view of the status item's only NSMenuItem (`StatusItemController.swift`).
  Reason: on displays where the menu bar auto-hides (full-screen apps, displays set to hide it), macOS keeps the menu bar shown only while a menu is tracking. A separate window does not count:
  - MenuBarExtra: its window is attached to the menu bar window, so it slid up with the menu bar and was cut off.
  - A detached NSPanel: it stayed put, but the menu bar still hid as soon as the pointer moved down.
- Menu tracking runs a nested run loop that does not service the main dispatch queue, so `DispatchQueue.main.async` and `Task { @MainActor }` wait until the menu closes.
  Everything the open dashboard depends on therefore goes through `MainRunLoop.perform` / `MainRunLoop.after` (`CFRunLoopPerformBlock` or a timer in the common modes):
  - samples and dashboard resizes;
  - the helper lease heartbeat (otherwise the helper would hand the fans back after the 30 s lease while the dashboard is open);
  - policy pushes and XPC replies.
  The install flow deliberately stays on the main queue, so the password dialog runs only after the menu has closed.
- The menu bar label is frozen while the menu is open. Changing the status item while its menu is open makes AppKit close the menu (seen in the self-test). The label catches up on close.
- Height: measured once before opening, then follows the content height SwiftUI reports, capped at the space below the menu bar on the clicked display. Overflow scrolls.
- Things a menu cannot host:
  - pop-up menus: the rule source is a button that cycles CPU → GPU → Hottest.
  - the password dialog: the menu is closed first, as soon as an install starts.
  - Settings and Quit: these run after the menu has closed. Their Cmd-, and Cmd-Q come from hidden menu items, because a tracking menu does not pass key equivalents to SwiftUI shortcuts in the item view.
- Closing the menu discards the SwiftUI tree, so nothing updates while it is closed.
- While the helper installs or connects, the menu is closed, so the status item itself shows a progress symbol until the result is known; the outcome appears as a dismissable notice the next time the dashboard opens.
- `helper-tool.sh` reports failures as fixed one-line messages (`app signature check failed`, `launchctl bootstrap failed`, …) that the app maps to advice in the user's language.
- Check: `ThermoBar --selftest-menu` opens the menu and, while it is tracking, checks:
  - the dashboard is on screen;
  - the charts keep redrawing;
  - the menu follows a height change;
  - the menu does not close by itself.
  Check these by hand:
  - hover and scrolling: synthetic events do not reach a tracking menu;
  - the menu bar staying visible on a full-screen display: `performClick` opens the menu at the main display's copy of the item, and without Accessibility permission the app cannot post the mouse events that would test it.
- The app connects to HelperClient right at launch. Previously it connected on the first popover open, so a saved Manual/Temp Rules policy was not applied until then.
- The settings window (`SettingsView.swift`) is a self-managed NSWindow. An accessory app cannot reliably open a SwiftUI Settings scene, so Cmd-, also goes to this window.
  Items: language (System/English/한국어), temperature unit (°C/°F), menu bar style, fan helper status with reinstall and remove, version.
- Localization: English strings are the keys, looked up in a Korean table (`AppSettings.swift`). Changing the language applies immediately without a restart.
  Status sentences from the helper (English, °C) are converted by `HelperText` at display time: °F conversion, fan numbering from 1, Korean translation. The helper code is unchanged. Tests fail if the wording changes.
- Units: everything is measured, stored and compared in °C. Rule thresholds are stored as whole °C, and °F screens show converted values, so rule rows, helper status sentences and active-rule highlighting all use the same value.

## In-app update (2026-12-21)

- `Updater` asks `GET https://api.github.com/repos/hyoj0942/ThermoBar/releases/latest` (no token) 5 s after launch and every 6 h, unless turned off in Settings. It sends `If-None-Match` with the last ETag and reuses the cached answer on 304, which does not count against GitHub's unauthenticated limit (60 requests per hour per IP). The repository is the single constant `Updater.repository`. An unauthenticated request only sees a **public** repository; if it is made private, the check finds nothing (Settings → Check Now reports the HTTP status). No token is ever embedded.
- `ReleaseInfo.parse` (ThermalKit, tested) accepts only a non-draft, non-prerelease release whose tag is a plain dotted version, with both `ThermoBar-<version>.zip` and `.zip.sha256` served from `https://github.com/<repo>/releases/download/`. Only a strictly newer version is offered (no downgrade).
- Install, on the user's click, off the main thread: download both assets into a work folder on the app's volume → SHA-256 must match the listed digest → `ditto -x -k` → `codesign --verify --strict --deep` → bundle id `io.thermobar.app` and the release's version. Then `FileManager.replaceItemAt` swaps the bundle (a rename on the same volume), a `/bin/sh` waiter reopens the app once this process has exited, and the app quits normally (the fans go back to macOS).
- Trust: the digest comes from the same release as the zip, so it guards against corruption, not against someone who controls the GitHub account. Ad hoc signing proves integrity, not identity. The files are downloaded by the app itself and carry no quarantine; nothing removes quarantine or bypasses Gatekeeper.
- Refused up front: running from App Translocation (opened straight from a quarantined download) and an app folder the user cannot write to.
- Each build has a new cdhash, so the installed helper refuses the updated app. If fan control was on, the update sets `reinstallHelperAfterUpdate`; after the relaunch, the first `.failed` helper state triggers one reinstall (one password prompt). The dashboard warns about this next to the Update button.
- Self-test: `ThermoBar --selftest-update <zip> <sha256 file> <version> <target app>` runs verify-and-swap on local files and a throwaway app copy.
