<img width="224" height="493" alt="1246714" src="https://github.com/user-attachments/assets/cab9251d-57dc-4f33-90fa-de75e641d788" />
<img width="224" height="493" alt="1246715" src="https://github.com/user-attachments/assets/23bc16d1-386c-4d61-bafd-aeb64864dcd8" />

# Userspace Android Thermal Wall (Userspace_Android_Thermal_Wall)

English | [简体中文](README.md)

Use CPU temperature to decide how fast your phone runs: it lowers frequency a little when the CPU gets hot to reduce heat and frame drops, then restores performance when it cools — no kernel flashing needed.

Made for users who want a gentle temperature limit without touching system files or low-level settings. Toggle and adjust everything from the KernelSU / SukiSU WebUI. The system's original thermal protection and 105°C safety wall stay untouched, and you can turn the module's wall off at any time.

Module ID: `thermal_wall_95`<br>
Current version: `0.7.0-alpha` (versionCode 69)<br>
Developer: Deepseek V4.1Flash, humanquark<br>
License: GPL-3.0 (see `LICENSE`)

## Features

- Discovers 1–4 `cpufreq` clusters and CPU thermal zones. Supports OnePlus/OPPO/realme Snapdragon platforms and Redmi Note 12 Turbo.
- 0.7.0-alpha is a full rewrite: every existing feature and interface is kept, while numeric/file validation was unified and bugs were fixed in mksh 32-bit wrap-around, missing final newlines, premature migration markers, and the WebUI prediction curve (see `CHANGELOG.md`).
- PI + slope damping by default: the target sits 1°C below the wall, and crossing the wall cuts output to zero with hysteresis release. A `legacy` linear controller remains available.
- The top status badge turns this module's wall on or off. Disabling releases the module's max requests; system thermal protection remains active.
- Turning the wall off and high-performance mode are mutually exclusive: turning the wall off also turns high-performance mode off, and it cannot be enabled while the wall is off. Turning the wall back on leaves it off; enable it manually if needed.
- The normal request ceiling is 90% of each cluster's hardware maximum (`ceilings` can customize lower); high-performance mode raises it to 100% while the wall stays active. Near-wall sampling speeds up to about 200ms.
- Hardware maximum frequency comes from `cpuinfo_max_freq` or the highest step in the available frequency table. If both are missing, `scaling_max_freq` is used only as a runtime limit and is never persisted into `ceilings`, so a boot-time system cap is not locked in.
- The fixed 15-second burn-in can be stopped while retaining samples; the chart shows temperature, frequency, wall, kernel trip, and predicted output.
- Boot preflight recognizes known Redmi zones and cooling; unknown zones or limiters enter safe mode.
- Handles `disable` / `remove` immediately, cleans old residues, and detects and repairs a `powersave` governor lock (`no_auto_gov` disables automatic repair).
- Virtual zones such as `cpu_therm` are vendor fallbacks and never override physical CPU zones.

## Control

- Reads CPU junction zones only; battery, shell, and GPU temperatures are ignored.
- Control target = wall - margin (default 1°C). There is no fixed "full-frequency threshold" or target baseline: below the target the PI learns a sustainable frequency, and above it P/D reduces output with integral limits.
- At the hard wall (raw temperature >= wall) output drops to zero and positive integral is rolled back by 7/8. The latch releases only 0.5°C below the wall to avoid frequency oscillation. Being 0.3°C below target clears negative integral so frequency recovers faster after load drops.
- P/D/I use a 0–1000 millipercent scale with conditional anti-windup integration; defaults are 180/25/150.
- Throttling strength defaults to 35 and ramp time to 250ms; strength scales P/D gains and each cluster maps to `[min, max/ceiling]`.
- If `scaling_max_freq` becomes read-only, it retries once after a temporary `chmod 644`; normal writes do not repeatedly change permissions.
- System `cpufreq` cooling, `msm_performance`, and `cpu-cluster` requests are independent and the kernel applies the strictest request. The module does not overwrite them; its request resumes after the system releases its limit.
- High-performance mode only raises the request ceiling to the hardware maximum; the thermal wall still follows PID control, and high-performance mode is ignored while the wall is off.

## Burn-in self-test

- Requires the daemon, an enabled wall, and usable clusters/zones. It runs a fixed 15-second full-load window and can be stopped manually; temperature never stops the load automatically.
- PID is not used during the test, and target temperature, full-frequency threshold, and algorithm are not read: it simply applies min over the test wall and releases below it. The query interval (`INTERVAL_MS`, or `INTERVAL` if missing) is the only extra value read, for the ramp-check budget. If the ramp check (budget covers one daemon query interval, at least 1.5s; requires effective max strictly above 90% of hardware maximum) fails while temperature is below the test wall, the test wall temporarily drops to 70°C.
- If every governor is `powersave`, it reports a governor lock and does not lower the test wall. Results are `pass`, `warn`, `fail`, `inconclusive`, `incomplete`, or `error`/`cancelled`.
- Results go to `test.json` and live state to `test.status`, including samples, test wall, frequency, and interruption fields, marked `controller=test_wall`, `test_mode=independent`, `pid_active_during_test=0`.
- If the daemon exits during the test, the result records `daemon=0` and fails; cancelled results now carry the same fields as normal results (`complete`, `interrupted`, `final_c`, `boost_*`, `verdict_scope`, and more).
- If the wall was crossed, a bounded recovery measurement after the load stops (up to about 3 seconds) records `recover_after_stop_ms` (0 if already below the wall, otherwise measured milliseconds, -1 on timeout; stays -1 when never crossed or interrupted); `test.log` is truncated to its most recent part above 128KB.

## WebUI

- The top status badge controls the wall; manual off and safe-mode off are tracked separately.
- The preflight notice shows the `preflight.json` reason, and a red section lists unknown zones, components, and limiters.
- Cluster cards show current, effective (normal 90% / high-performance 100%), and requested maximum frequencies. Controls include high-performance mode, PID/linear selection, a 70–105°C wall, and 50–2000ms query rate.
- Only two algorithms exist: PID (PI + slope damping) and legacy linear. Target temperature, P/I/D, throttling strength, and ramp time live in a single Advanced settings panel; there is no separate target/full-frequency panel.
- Burn-in supports start/stop, 15-second results, and a copyable report. The chart follows wall, target, gains, strength, and timing.
- CPU zones and diagnostic data expand on demand. Diagnostics include preflight, state, CPU trips, cooling, cpufreq, properties, load, and recent daemon logs.
- Light/dark theme is in the top right; the page refreshes state every 5 seconds to reduce polling overhead.
- The Update card checks the latest GitHub Release and can download the module zip to `/sdcard/Download`; install it from the KernelSU/SukiSU modules page and reboot.
- SukiSU Nova native update: `module.prop` carries `updateJson` pointing at `update.json` on the repository `main` branch (`version`, `versionCode`, `zipUrl`, `changelog`). The SukiSU Nova modules page compares the remote `versionCode` with the installed one, offers an update, and downloads/installs the new zip directly without opening the WebUI.

## System limits and conflicts

- The module owns only its max requests. System `cpufreq-cpu*`, `cpu-cluster*`, `msm_performance`, and `perfservice` can impose lower limits.
- When `perfservice` raises `scaling_min_freq`, the kernel clamps max to min; the module does not write that clamped value back.
- It never touches the system 105°C safety wall. Use only one module/app that writes the same `scaling_max_freq` node.

## Installation

1. Install the module in KernelSU/SukiSU and reboot.
2. Open its WebUI from KernelSU/SukiSU.
3. If manual enabling is required, expand diagnostics and send the single copyable report to the developer. After confirming, tap the top status badge, then adjust settings or run the burn-in self-test.

## Files

| File | Description |
|---|---|
| `config` | Wall, target, interval, PID, strength, and ramp parameters |
| `algo` | `pid` or `legacy` |
| `boost` / `wall_off` | High-performance mode / wall-off markers; off reason is recorded separately |
| `ceilings` | Per-cluster normal request ceilings (default 90% of hardware maximum, customizable lower) |
| `device.info`, `zones.*` | Device and CPU-zone cache |
| `state.json`, `*.log` | State snapshots and daemon/watchdog/burn-in logs |
| `test.json`, `test.status` | Current or previous burn-in results and samples |
| `preflight.json` | Read-only boot preflight snapshot (used for the safety decision); `preflight-live.json` is refreshed by diagnostics for runtime viewing |
| `wall_manual`, `daemon_recent.log`, `startup_loop` | Manual confirmation, boot history, and protection marker |
| `external.cache` | 30-second cache of the external thermal-process scan (used by `status`; diagnostics scan live) |
| `update_check.json`, `update.info`, `update.zip` | WebUI update-check cache, pending update info, and downloaded module zip |
| `update.json`, `CHANGELOG.md` | Update manifest and changelog at the repository root; `updateJson` in `module.prop` points to `update.json` on main |

## Compatibility

Supports OnePlus, OPPO, and realme Snapdragon 8 Gen1 and newer platforms, plus Redmi Note 12 Turbo and other Redmi-family devices, discovering clusters and zones by SoC. Coverage spans Snapdragon 7+ Gen2 through 8 Elite Gen5; see [docs/supported-devices.md](docs/supported-devices.md) for the platform/model table.

Known Xiaomi/Redmi/POCO physical zones and cooling components pass preflight; known devices keep warnings, while unknown zones or CPU limiters enter safe mode. Zones are discovered from `cpufreq/policy*`, `cpu-*`, `cpu_*`, `cpuN*`, `mtktscpu*`, and similar names, with `cpuss/soc/apc` fallback where needed. Real-device validation is mainly OnePlus Ace 6 (SM8750); other platforms use simulated sysfs and source-interface validation.

## GitHub

https://github.com/humanquark/Userspace_Android_Thermal_Wall

### Release and update manifest

- On release, bump `version`/`versionCode` in `module.prop`, and write the same `version`/`versionCode`, the release asset URL in `zipUrl`, and `CHANGELOG.md` URL in `changelog` to `update.json`.
- Tag `vX.Y.Z-alpha` and create a prerelease; the asset name must match the file name in `zipUrl` (`userspace_cpu_thermal_wall-X.Y.Z-alpha.zip`).
- `updateJson` in `module.prop` always points to `update.json` on `main`. Installs of 0.6.4 or later (including 0.7.0) see the higher `versionCode` on the next manager check and are offered the update; 0.6.3 and earlier have no `updateJson`, so one manual install of 0.6.4 or newer is needed before native updates work. `updateJson` is a repository-root release manifest, not a file shipped inside the module zip.
- When SukiSU Nova installs an update, the module directory is reinstalled and runtime settings such as `config` and `ceilings` are cleared; back them up first if you need them. Keep `module.prop`, `update.json`, and the release asset versions in sync, or the manager will not offer (or will fetch the wrong) package.

## Uninstall

Run `uninstall.sh` or uninstall from the manager. It stops the watchdog, daemon, self-test, and stress processes, restores every `cpufreq` policy's `scaling_max_freq` to the trusted hardware maximum (`cpuinfo_max_freq` or the highest frequency-table step; if both are missing it skips instead of writing a throttled value), restores 0444 permissions, then clears state, logs, tests, boost, wall_off, algorithm, configuration, preflight, and boot-loop records. It also cleans an old 4.0.0 `thermal_wall.ko` and legacy `post-fs-data.sh`, `kernel/`, `web_server.sh`, and similar files.

After the manager writes `disable` / `remove`, the daemon and watchdog stop control, release max requests, and clear temporary test walls immediately. If all governors are `powersave` at uninstall, the uninstall script restores a usable governor and, if needed, the `cpuinfo` min/max range.

## Known limitations

- Real-device validation is mainly Ace 6 / SM8750; other devices may have different sensor names, cooling behavior, or vendor controls.
- Chart prediction is a simplified thermal-model and PID estimate, not a vendor model or exact temperature. It follows the `boost` switch and matches the daemon's hard-wall latch and integral rollback. Temperature is CPU junction temperature.
- The normal ceiling is 90% of hardware maximum and high-performance mode is 100%; neither can override system cooling/msm_performance or bypass the system safety wall. If high-performance is on but the effective maximum is still below the request, check system limits.
- If neither `cpuinfo_max_freq` nor an available frequency table exists, the hardware maximum can only come from `scaling_max_freq`; the module will not persist it into `ceilings`, but it also cannot tell whether the system has throttled it.
- The control target is one step below the wall; at high-temperature steady state, PID reduces frequency to just maintain that target.
