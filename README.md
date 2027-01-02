<img width="224" height="493" alt="1246714" src="https://github.com/user-attachments/assets/cab9251d-57dc-4f33-90fa-de75e641d788" />
<img width="224" height="493" alt="1246715" src="https://github.com/user-attachments/assets/23bc16d1-386c-4d61-bafd-aeb64864dcd8" />

# 用户态安卓温控墙（Userspace_Android_Thermal_Wall）

[English README](README_EN.md) | 简体中文

用 CPU 温度决定手机跑多快：温度上来自动降一点频，减轻发热和掉帧；回落再恢复性能。不改内核、不刷系统文件，默认不碰系统原始温控和 105℃ 安全墙，随时可关闭。

模块 ID：`thermal_wall_95` · 当前版本：`0.7.1-alpha`（versionCode 70） · 开发者：Deepseek V4.1Flash, humanquark · 许可证：GPL-3.0（见 `LICENSE`）

## 功能要点

- 自动发现 1–4 个 `cpufreq` 集群和 CPU 结温区，按 SoC 适配 OnePlus/OPPO/realme 骁龙平台及红米系（见 [docs/supported-devices.md](docs/supported-devices.md)）。
- 默认 PI + 斜率阻尼：控制目标为墙下 1℃；达到硬墙立即压到最低频率，回落带 0.5℃ 回差释放；另保留 `legacy` 线性算法。
- 常规各集群请求上限为硬件最高 90%（可用 `ceilings` 调低）；高性能模式提高到 100%，温度墙继续生效。
- 顶部状态徽章开关温控墙；关闭温控墙会同时退出高性能模式；系统 cooling、`msm_performance` 等独立上限由内核叠加，不会被覆盖。
- 烤机固定 15 秒，可中断并保留采样；开机预检未知温区或限频组件时进入安全模式；自动修复被锁死的 `powersave` governor；看门狗守护异常退出自动重启。
- WebUI 提供集群状态、算法/PID 高级设置、烤机曲线、可复制诊断、模块更新检查和亮暗主题。

## 温度墙：拖动后按“应用”

- 拖动温度墙滑块只更新“待应用”值，不会立刻下发；松开后仍须点击 **应用** 才生效。
- 页面每 5 秒刷新状态也不会覆盖待应用值；应用成功后才清除，失败则保留。
- 其它设置沿用原有操作方式。

## 90% / 100% 与硬墙

- 常规上限 = 硬件最高 90%；高性能模式 = 硬件最高 100%，硬墙保护不变。
- 读到的原始温度达到硬墙（≥ 墙）时输出立即归 0，正积分回退 7/8；降到墙下 0.5℃ 才释放锁存，避免频率反复跳变。
- 只读 CPU 结温，不读电池/壳温/GPU；不改系统 105℃ 安全墙；同一 `scaling_max_freq` 节点建议只保留一个调校/温控模块。

## 烤机自检

- 需要守护运行、温控墙开启且存在可用集群/温区；固定满载 15 秒，温度不会自动停载，可手动中断并保留结果。
- 烤机使用独立测试墙，不调用 PID；结果区分 `pass` / `warn` / `fail` / `inconclusive` / `incomplete` / `error`。

## 多语言

- WebUI 与安装回显自动跟随系统语言：中文、English、العربية、Français、Русский、Español；不支持的语言回退 English。
- 中文只做简体；阿拉伯语界面启用 RTL。
- 诊断数据保持原始技术报告，不随界面翻译。

## 安装

1. 在 KernelSU / SukiSU 管理器中安装模块，然后重启。
2. 打开模块的 WebUI；若提示“需要手动启用”，先展开诊断并把单条报告发给开发者，确认后点顶部状态徽章开启温控墙，再调整设置或烤机。

## 更新

- 0.6.4 及以上：`module.prop` 的 `updateJson` 指向仓库 `main` 的 `update.json`，管理器模块页会按远端 `versionCode` 提示并可直接下载安装（SukiSU Nova 无需打开 WebUI）。WebUI 的“模块更新”卡片也可检查并下载 zip 到 `/sdcard/Download`，再手动安装。
- 0.6.3 及更早：没有 `updateJson`，需先手动安装一次 0.6.4 或更新版本，之后才能由管理器原生检查更新。
- 管理器安装更新会重装模块目录，运行时设置（`config`、`ceilings` 等）会被清空；更新前如需保留，请先备份。

## 卸载

在管理器中卸载或运行 `uninstall.sh`：停止看门狗、守护、自检和满载进程，将各 policy 的 `scaling_max_freq` 恢复到可信的硬件最高（`cpuinfo_max_freq` 或频率表最高；都缺失则跳过）并恢复 0444，清理状态、日志、测试、预检及旧版 4.0.0 的 `thermal_wall.ko`、`post-fs-data.sh`、`kernel/`、`web_server.sh` 等残留；全为 `powersave` 时先恢复可用 governor。

## 已知限制

- 真机验证以 OnePlus Ace 6（SM8750）为主；其它机型可能有不同的温区命名、cooling 行为或 vendor 干预。
- 曲线中的“预测”由简化热模型与 PID 公式估算，用于比较参数方向，不代表精确温度。
- 90%/100% 均不能越过系统 cooling/`msm_performance` 或系统安全墙；高性能已开但有效上限仍低于请求时，多半是系统限频。
- 若 `cpuinfo_max_freq` 与可用频率表都缺失，硬件最高只能取 `scaling_max_freq`，且无法判断它是否已被系统限频。

## 仓库

https://github.com/humanquark/Userspace_Android_Thermal_Wall
