<img width="224" height="493" alt="1246714" src="https://github.com/user-attachments/assets/cab9251d-57dc-4f33-90fa-de75e641d788" />
<img width="224" height="493" alt="1246715" src="https://github.com/user-attachments/assets/23bc16d1-386c-4d61-bafd-aeb64864dcd8" />

# Userspace Android Thermal Wall (Userspace_Android_Thermal_Wall)

English | [简体中文](README.md)

Use CPU temperature to decide how fast your phone runs: it lowers frequency a little when the CPU gets hot to reduce heat and frame drops, then restores performance when it cools. No kernel flashing or system-file edits; the system's original thermal protection and 105°C safety wall stay untouched, and the wall can be turned off at any time.

Module ID: `thermal_wall_95` · Current version: `0.7.1-alpha` (versionCode 70) · Developer: Deepseek V4.1Flash, humanquark · License: GPL-3.0 (see `LICENSE`)

## Highlights

- Discovers 1–4 `cpufreq` clusters and CPU junction zones, adapting by SoC to OnePlus/OPPO/realme Snapdragon platforms and Redmi-family devices (see [docs/supported-devices.md](docs/supported-devices.md)).
- PI + slope damping by default: the target is 1°C below the wall; at the hard wall output drops to the lowest frequency immediately and is released with 0.5°C hysteresis. A `legacy` linear controller remains available.
- Normal per-cluster request ceiling is 90% of the hardware maximum (`ceilings` can lower it); high-performance mode raises it to 100% while the wall stays active.
- The top status badge turns the wall on/off; turning the wall off also exits high-performance mode. System cooling, `msm_performance`, and similar limits stack in the kernel and are not overridden.
- Burn-in runs a fixed 15 seconds and can be interrupted while keeping samples; boot preflight enters safe mode on unknown zones or limiters; a locked `powersave` governor is repaired automatically; a watchdog restarts the daemon if it dies.
- WebUI: cluster status, algorithm/PID advanced settings, burn-in chart, copyable diagnostics, update check, and light/dark themes.

## Temperature wall: drag, then Apply

- Dragging the wall slider only updates a pending value; nothing is written until you tap **Apply**.
- The 5-second status refresh does not overwrite the pending value; it clears after a successful apply and is kept on failure.
- Other settings keep their existing controls.

## 90% / 100% and the hard wall

- Normal ceiling = 90% of the hardware maximum; high-performance mode = 100%, with the hard wall still enforced.
- At the hard wall (raw temperature ≥ wall) output drops to 0 immediately and positive integral is rolled back by 7/8; the latch releases only 0.5°C below the wall to avoid oscillation.
- Only CPU junction temperature is read (not battery, shell, or GPU); the system 105°C safety wall is never touched. Keep only one tuning/thermal module per `scaling_max_freq` node.

## Burn-in self-test

- Requires a running daemon, an enabled wall, and usable clusters/zones. It runs a fixed 15-second full load; temperature never stops it automatically, and it can be stopped manually while keeping results.
- The test uses an independent test wall and does not invoke PID; verdicts are `pass` / `warn` / `fail` / `inconclusive` / `incomplete` / `error`.

## Languages

- WebUI and installer output follow the system language automatically: 中文, English, العربية, Français, Русский, Español; unsupported languages fall back to English.
- Chinese is Simplified only; Arabic enables RTL layout.
- Diagnostic output stays as the raw technical report and is not translated.

## Installation

1. Install the module in KernelSU / SukiSU and reboot.
2. Open the module WebUI. If it says manual enabling is required, expand diagnostics and send the single copyable report to the developer; once confirmed, tap the top status badge to enable the wall, then adjust settings or run burn-in.

## Updating

- 0.6.4 and newer: `updateJson` in `module.prop` points to `update.json` on the repository `main` branch, so the manager's modules page raises an update and can install it directly (SukiSU Nova needs no WebUI). The WebUI Update card can also check and download the zip to `/sdcard/Download` for manual installation.
- 0.6.3 and earlier: no `updateJson`; install 0.6.4 or newer manually once, after which native checks work.
- Installing an update reinstalls the module directory and clears runtime settings (`config`, `ceilings`, etc.); back them up first if needed.

## Uninstall

Uninstall from the manager or run `uninstall.sh`: it stops the watchdog, daemon, self-test, and stress process, restores each policy's `scaling_max_freq` to the trusted hardware maximum (`cpuinfo_max_freq` or the highest frequency-table step; skipped if both are missing) and restores 0444 permissions, then clears state, logs, tests, preflight, and legacy 4.0.0 leftovers such as `thermal_wall.ko`, `post-fs-data.sh`, `kernel/`, and `web_server.sh`. If every governor is `powersave`, a usable governor is restored first.

## Known limitations

- Real-device validation is mainly OnePlus Ace 6 (SM8750); other devices may have different zone names, cooling behavior, or vendor controls.
- The chart's "predicted" curve is a simplified thermal-model/PID estimate for comparing parameter direction, not an exact temperature.
- Neither 90% nor 100% can override system cooling/`msm_performance` or the system safety wall; if high-performance is on but the effective ceiling is still below the request, the system is likely limiting it.
- If both `cpuinfo_max_freq` and the frequency table are missing, the hardware maximum can only come from `scaling_max_freq`, and whether it is already system-throttled cannot be determined.

## Repository

https://github.com/humanquark/Userspace_Android_Thermal_Wall
