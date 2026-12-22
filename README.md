# ThermoBar

**macOS would rather let your MacBook hit 100 °C than let you hear a fan.**
ThermoBar steps in when you'd rather keep it cool — a menu bar temperature monitor and
raise-only fan controller that always hands control back to macOS on crash, sleep, or quit.

<p align="center">
  <img src="docs/screenshots/dashboard-rules.png" width="380" alt="ThermoBar dashboard in light mode, Temp Rules selected, hovering the temperature chart">
  &nbsp;
  <img src="docs/screenshots/dashboard-dark.png" width="380" alt="ThermoBar dashboard in dark mode">
</p>

On an M4 Pro, ordinary work pushes the hottest P-core to 101–106 °C while the fans idle along at
their minimum. That's by design: Apple tunes for silence. ThermoBar is for the times you'd trade a
little noise for a cooler machine. It never sets a fan below what macOS was asking for when
ThermoBar took over.

## What it does

- **Watches** CPU, GPU, SoC, storage, battery and wireless sensors (250+ on an M4 Pro). It plots
  the last 1, 5 or 15 minutes of CPU/GPU temperature and fan speed, with a hover crosshair.
- **Sits in the menu bar** in one of three styles:

  | Sparkline + temperature | Two-line summary | Text only |
  |:---:|:---:|:---:|
  | <img src="docs/screenshots/menubar-sparkline.png" height="24" alt="Sparkline style"> | <img src="docs/screenshots/menubar-compact.png" height="24" alt="Two-line style"> | <img src="docs/screenshots/menubar-minimal.png" height="24" alt="Text-only style"> |

- **Controls the fans** in three modes:
  - **System Auto:** macOS is in charge, and ThermoBar only watches. This is the default.
  - **Manual:** every fan runs at a fixed percentage of its range.
  - **Temp Rules:** rules like "CPU ≥ 80 °C → 40 %". The highest matching rule wins. With
    hysteresis, a rule turns off only after the temperature drops a few degrees below its
    threshold. When no rule matches, macOS takes over again.
- **Speaks English and Korean**, in **°C or °F**, in light and dark mode.

<p align="center">
  <img src="docs/screenshots/dashboard-manual.png" width="300" alt="Manual mode">
  &nbsp;
  <img src="docs/screenshots/dashboard-korean-fahrenheit.png" width="300" alt="Korean UI in Fahrenheit, dark mode">
  &nbsp;
  <img src="docs/screenshots/settings.png" width="330" alt="Settings window">
</p>

<sub>Screenshots come from the app's built-in offscreen renderer (`--render-popover`,
`--render-menubar`, `--render-settings`). They show 15 minutes of made-up history and a simulated
helper connection, mixed with live sensor and fan readings from the machine that rendered
them.</sub>

## Safety first

Writing to the SMC is a bit like holding the thermostat for someone else's house. The rules:

- **Raise-only, from the takeover point.** ThermoBar never sets a fan below the target macOS was
  using when ThermoBar took over. That baseline is fixed at takeover. If macOS would have ramped
  higher afterwards, your setting stays in effect until the emergency override kicks in. If you
  want macOS to keep ramping on its own, use Temp Rules: it hands the fans back to macOS whenever
  no rule is triggered.
- **Emergency override.** While Manual or Temp Rules is active, every fan goes to maximum in either
  of two cases. The one exception: if macOS has just taken the fans back after a failed write,
  they stay under macOS control until the retry window ends.
  - the smoothed CPU/GPU temperature stays at or above the **emergency limit** for 10 s;
  - the raw peak stays at or above the limit + 10 °C for 3 s.

  The limit is 100 °C by default. You can set it from 95 to 105 °C in **Settings → Emergency
  protection**, which puts the peak level at 105–115 °C. Raise it if your Mac runs hot under
  normal load. This override wins over whatever you configured. Your setting comes back after the
  temperature stays at least 5 °C below the limit, with no peak at the peak level, for 30 s. The
  helper log records when each emergency starts and ends.
- **Always hands back.** A small root helper does the writing. It returns the fans to macOS when:

  | Event | What happens |
  |---|---|
  | You quit ThermoBar | The app asks the helper to release and waits up to 1.5 s for the answer. Closing the connection makes the helper release in any case |
  | The app crashes or hangs | The XPC connection drops, or the 30 s lease expires, and the helper releases |
  | The Mac goes to sleep | The helper releases before sleep and takes control again after wake |
  | The helper is stopped | `SIGTERM` makes it release before it exits |
  | The helper itself crashes | launchd restarts it, and the first thing it does is release any fan left in manual mode |
  | Sensors stop reading for 5 s | macOS gets the fans back, because there is nothing to judge by |

- **Monitoring needs no privileges.** Without the helper, ThermoBar is a read-only monitor.

## Compatibility

| Hardware | Status |
|---|---|
| **Apple M4 Pro** (MacBook Pro, Mac16,8), macOS 26.3 | ✅ Measured: sensors; fan takeover, hold and release through the helper (Manual, Temp Rules) and `tbctl fan-test`; release when the app crashes (`kill -9`) or the helper is stopped; release before sleep and takeover again after wake. Not yet observed: release by lease expiry when the app hangs |
| **Apple M1 / M2 / M3** | 🟡 Should work by design: the same Apple Silicon code path handles both known fan-unlock variants (direct `F%dMd`, or the `Ftst` unlock), the M1/M2 sensor names and the M3's `Tf*` keys. **Not yet verified on real hardware.** [Feedback welcome](https://github.com/hyoj0942/ThermoBar/issues) |
| **Apple M5 family** | 🟡 M5 firmware spells the fan mode key in lowercase (`F%dmd`) and has no `Ftst`. ThermoBar detects the spelling at startup (0.4.0/0.5.0 did not, so these Macs stayed in System Auto). Key layout confirmed from an M5 Max (Mac17,6) report; fan takeover **not yet verified on real hardware** |
| **Intel Macs with fans** | 🟡 There is a code path (`F%dMd`, or the `FS! ` mask on older models), but it is untested |
| **Fanless Macs** (MacBook Air) | Monitoring only. The dashboard hides the fan controls and the rpm chart |

The app is a universal binary and needs **macOS 13 Ventura or later**.

If you try it on another Mac, please open an issue with the output of these commands. They are
read-only and need no `sudo`:

```bash
/Applications/ThermoBar.app/Contents/MacOS/tbctl status
```

```bash
/Applications/ThermoBar.app/Contents/MacOS/tbctl fans
```

Did fan control work on your Mac? Say so in the issue.

## Install

### Download

Get `ThermoBar-<version>.zip` from [Releases](https://github.com/hyoj0942/ThermoBar/releases). Unzip it,
move `ThermoBar.app` to `/Applications`, and open it.

The app is signed ad hoc, not notarized (there is no Apple Developer ID behind it yet), so macOS
blocks the first launch. Open it once, then go to **System Settings → Privacy & Security** and click
**Open Anyway**. Each release lists the zip's SHA-256 so you can check what you downloaded:

```bash
shasum -a 256 ThermoBar-*.zip
```

### Updates

ThermoBar checks GitHub Releases at launch and every 6 hours. Only the request itself is sent, with
no identifiers. You can turn this off in **Settings → Updates**. When a newer version exists, the
dashboard offers **Update**, which does the following:

1. Downloads the release zip and its `.sha256`.
2. Checks the digest, the code signature, the bundle id and the version.
3. Swaps the app in place and relaunches it. Quitting hands the fans back to macOS first.

Every build has its own code hash, so the helper does not trust the new build. If fan control was
on, ThermoBar reinstalls the helper right after the relaunch, and macOS asks for your password once.
The dashboard says so before you click.

### Build from source

Building it yourself takes about a minute. You need Xcode or the Command Line Tools (Swift 5.9 or
later).

```bash
git clone https://github.com/hyoj0942/ThermoBar.git
```

```bash
cd ThermoBar && Scripts/install.sh
```

`install.sh` does three things:
- builds a universal (arm64 + x86_64) `ThermoBar.app`;
- signs it ad hoc (`codesign --sign -`);
- copies it to `/Applications` and launches it.

ThermoBar runs as a normal app. It has no Dock icon and no login item, so open it from
Launchpad or Spotlight when you want it.

### The fan helper

The first time you pick **Manual** or **Temp Rules**, macOS asks for your administrator password
to install the helper. You can also install it ahead of time from **Settings → Install Fan Helper…**.
It is a launchd daemon:

| Path | What it is |
|---|---|
| `/Library/PrivilegedHelperTools/io.thermobar.helper` | The helper binary |
| `/Library/LaunchDaemons/io.thermobar.helper.plist` | Its launchd job |
| `/Library/Application Support/ThermoBar/client.requirement` | The only app build allowed to talk to it, pinned by code hash |
| `/Library/Logs/ThermoBarHelper.log` | Its log |

The helper accepts connections only from the exact app build that installed it. After you rebuild
the app, the helper refuses the new build. If you were in Manual or Temp Rules, the dashboard shows
**"Not applied … Reinstall…"**. Otherwise use **Settings → Reinstall Fan Helper…**, or just pick a
mode again. Enter your password once, and you're back.

### Uninstall

1. **Settings → Remove Fan Helper…** This hands the fans back to macOS and deletes the helper, its
   launchd job and the client requirement. The log at `/Library/Logs/ThermoBarHelper.log` stays;
   delete it yourself if you want.
2. Quit ThermoBar and delete `/Applications/ThermoBar.app`.

## Command line

`tbctl` comes in the app bundle (`ThermoBar.app/Contents/MacOS/tbctl`), and `Scripts/install.sh`
also leaves a copy at `build/tbctl`:

```text
tbctl status            platform, CPU/GPU summary and fans
tbctl sensors           every valid temperature sensor, grouped by category
tbctl fans              per-fan current / min / max / target RPM and mode
tbctl watch [seconds]   print the summary repeatedly
tbctl json              one full snapshot as JSON
sudo tbctl fan-test <rpm> [seconds]   take every fan, hold <rpm>, then release
sudo tbctl fan-release                return every fan to macOS, including leftovers from a crash
```

## Development

```bash
swift build
```

```bash
Scripts/test.sh
```

`Scripts/test.sh` runs the unit tests: the safety governor, rule engine, SMC value codecs, sensor
catalog, display formatting and the mode-selection/install flow. With `THERMOBAR_HW_TESTS=1` (run as a normal user, not root) it
also checks against the real SMC that the kernel rejects an unprivileged write. The test writes back
the value the key already holds, so nothing changes.

```bash
.build/debug/ThermoBar --render-popover out.png --seed-history --lang en --preview-control rules
```

This renders the dashboard offscreen. It never talks to the real helper.

[ARCHITECTURE.md](ARCHITECTURE.md) covers the internals:
- the SMC write sequence on Apple Silicon (`Ftst`, `F%dMd`, `F%dTg`);
- how releases are confirmed;
- how the root helper decides which app build it trusts (a pinned cdhash), and the limits of that
  approach without a Developer ID certificate;
- why the dashboard lives inside an `NSMenu`. Only a tracking menu keeps an auto-hiding menu bar
  on screen.

## Credits

The SMC key and sensor tables build on public research by
[exelban/stats](https://github.com/exelban/stats), macos-smc-fan,
[smcFanControl](https://github.com/hholtmann/smcFanControl), the VirtualSMC SDK and the Linux
`macsmc-hwmon` driver. Everything here was then checked against a real M4 Pro.

## Disclaimer

ThermoBar writes to your Mac's System Management Controller. It was built carefully, but it comes
with **no warranty** (see [LICENSE](LICENSE)). The design only ever adds cooling and always hands
control back to macOS. Still, you use it at your own risk.

## License

[MIT](LICENSE)
