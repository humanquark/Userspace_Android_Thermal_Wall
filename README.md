<img width="224" height="493" alt="1246714" src="https://github.com/user-attachments/assets/cab9251d-57dc-4f33-90fa-de75e641d788" />
<img width="224" height="493" alt="1246715" src="https://github.com/user-attachments/assets/23bc16d1-386c-4d61-bafd-aeb64864dcd8" />

# 用户态安卓温控墙（Userspace_Android_Thermal_Wall）

[English README](README_EN.md) | [简体中文](README.md)

用 CPU 温度来决定手机跑多快：温度上来时自动降一点频，减轻发热和掉帧；温度回落再恢复性能，不需要刷内核。

适合想给手机加一道温和温度限制、又不想改系统文件和底层的用户。安装后在 KernelSU / SukiSU 的 WebUI 里就能开关和调整；默认不会碰系统原始温控和 105℃ 安全墙，不放心可以随时关闭。

模块 ID：`thermal_wall_95` · 当前版本：`0.7.0-alpha`（versionCode 69） · 开发者：Deepseek V4.1Flash, humanquark · 许可证：GPL-3.0（见 `LICENSE`）

## 功能

- 自动发现 1–4 个 `cpufreq` 集群和 CPU 结温区，适配 OnePlus/OPPO/realme 骁龙平台与 Redmi Note 12 Turbo。
- 0.7.0-alpha 为全项目重写版本：保留全部原有功能与接口，统一数值与文件校验，修复 mksh 32 位回绕、配置文件末行无换行丢行、迁移完成标记过早写入、WebUI 预测曲线与守护不一致等问题（详见 `CHANGELOG.md`）。
- 默认贴近温度墙的 PI + 斜率阻尼控制：目标默认墙下 1℃，越墙立即压到最低并带回差释放；支持 `legacy` 线性回退。
- 顶部状态徽章可开关本模块温控墙；关闭后释放自己的 max 请求，系统自身温控继续生效。
- 关闭温控墙与高性能模式互斥：关闭墙会同时退出高性能模式，关闭期间不能开启高性能模式；重新开墙后保持关闭，需要时请手动再开。
- 常规各集群请求上限为硬件最高 90%（下限仍可用 `ceilings` 自定义）；高性能模式提高到硬件最高 100%，温度墙继续生效；近墙时采样间隔自动提速到约 200ms。
- 硬件最高频率优先取 `cpuinfo_max_freq` 或可用频率表最高档；两者都缺失时只把 `scaling_max_freq` 当作运行时上限，不把它持久化进 `ceilings`，避免把开机时的系统限频值固化。
- 烤机固定 15 秒，可中途停止并保留采样；曲线显示温度、频率、模块墙、内核 trip 和预测值。
- 开机预检覆盖已知红米温区和 cooling；未知温区或限频组件进入安全模式。
- 支持 `disable` / `remove` 即时停止、旧版本残留清理、`powersave` governor 检测和自动修复（`no_auto_gov` 可关闭）。
- `cpu_therm` 等虚拟温区仅作为 vendor 回退，不覆盖物理 CPU 温区。

## 控制

- 读 CPU 结温区，不读电池、壳温或 GPU。
- 控制目标 = 温度墙 - 余量（默认 1℃）。不再有固定“满频温度”或目标处基准输出：
  低于目标时由 PI 学习可持续频率，高于目标时按 P/D 降频并限制积分。
- 达到硬墙（原始温度 >= 墙）时输出立即归 0，并对正积分做 7/8 回退；温度降到墙下
  0.5℃ 才释放锁存，避免温度贴墙时频率反复跳变。温度低于目标 0.3℃ 以上会清除负积分，
  负载下降后回频更快。
- P/D/I 使用 0–1000 千分比例并带条件积分抗饱和，默认 180/25/150。
- 降频强度默认 35，降频时间默认 250ms；降频强度缩放 P/D 增益，每个集群按 `[min, max/ceiling]` 映射并对齐可用频率。
- `scaling_max_freq` 被重置为只读时临时 `chmod 644` 重试一次，正常写入不反复改权限。
- 系统 `cpufreq` cooling、`msm_performance`、`cpu-cluster` 等是独立请求，内核取
  最严格值；本模块不会覆盖它们，系统释放后会回到本模块请求。
- 高性能模式只把请求上限抬到硬件最高；温度墙仍按 PID 控制，关闭温控墙时忽略高性能模式。

## 烤机自检

- 需守护运行、温控墙开启并存在可用集群/温度区；固定满载观察 15 秒，可随时停止，不因温度自动停载。
- 测试期间不调用 PID，也不读取目标温度、满频温度或算法：只按测试墙执行越墙压到 min、墙下释放。仅额外读取查询间隔（`INTERVAL_MS`，缺失时由 `INTERVAL` 推导）用于提速检查预算。提速检查（预算覆盖一个守护查询间隔，至少 1.5 秒；要求有效上限严格高于硬件 90%）失败且温度低于测试墙时，测试墙临时降到 70℃。
- 全部 governor 为 `powersave` 时标记 governor 锁死，不降测试墙；结果区分 `pass`、`warn`、`fail`、`inconclusive`、`incomplete` 和 `error/cancelled`。
- 结果写入 `test.json`，实时状态写入 `test.status`，包含采样序列、测试墙、频率和中断字段，并标明 `controller=test_wall`、`test_mode=independent`、`pid_active_during_test=0`。
- 守护进程在测试中途退出时结果标记 `daemon=0` 并判为失败；取消结果补齐与正常结果一致的字段（`complete`、`interrupted`、`final_c`、`boost_*`、`verdict_scope` 等）。
- 若测试中越墙，停载后会做最多约 3 秒的回墙测量并记录 `recover_after_stop_ms`（已低于墙记 0，否则记录实测毫秒，超时保持 -1；未越墙/中断时保持 -1）；`test.log` 超过 128KB 时保留最近部分。

## WebUI

- 顶部状态徽章开关温控墙；手动关闭与安全模式关闭分别记录。
- 预检提示显示 `preflight.json` 原因；红字区列出未知温区、组件和限频逻辑。
- 集群卡片显示当前频率、有效上限（常规 90% / 高性能 100%）和请求上限；提供高性能模式、PID/线性切换、70–105℃ 墙滑块和 50–2000ms 查询频率。
- 控制算法只有 PID（PI + 斜率阻尼）和旧版线性两种。目标温度和 P/I/D、降频强度、时间统一放在一个“高级设置”入口，不再有单独的目标/满频折叠面板。
- 提供烤机开始/停止、15 秒结果和可复制报告；曲线随墙、目标、增益、强度和时间联动。
- “CPU 温区”和“诊断数据”可展开；诊断包含预检、状态、CPU trips、cooling、cpufreq、属性、负载和最近守护日志。
- 右上角切换亮/暗主题；页面状态每 5 秒刷新，降低轮询开销。
- “模块更新”卡片可检查 GitHub Release 最新版本；发现更高版本时可下载模块包到 `/sdcard/Download`，下载后需在 KernelSU/SukiSU 模块页手动安装并重启。
- SukiSU Nova 管理器原生更新：模块 `module.prop` 带 `updateJson`，指向仓库 `main` 分支的 `update.json`（`version`、`versionCode`、`zipUrl`、`changelog`）。SukiSU Nova 的模块页会按远端 `versionCode` 大于已装版本提示更新，直接下载并安装新包，无需打开 WebUI。

## 系统限制与冲突

- 只维护本模块自己的 max 请求；系统 `cpufreq-cpu*`、`cpu-cluster*`、`msm_performance`、`perfservice` 可叠加更低上限。
- `perfservice` 抬高 `scaling_min_freq` 时，max 会被内核夹到 min，本模块不写回夹取值。
- 不触碰系统 105℃ 安全墙；同一 `scaling_max_freq` 节点只建议保留一个调校/温控模块。

## 安装

1. 在 KernelSU/SukiSU 管理器中安装模块，然后重启。
2. 打开 KernelSU/SukiSU 管理器中的 WebUI。
3. 若 WebUI 显示“需要手动启用”，先展开诊断并把单条报告发给开发者；确认后点顶部
   状态徽章打开温控墙，再调整设置或运行烤机自检。

## 文件

| 文件 | 说明 |
|---|---|
| `config` | 墙、目标、间隔、PID、强度和降频时间等参数 |
| `algo` | `pid` 或 `legacy` |
| `boost` / `wall_off` | 高性能模式 / 温控墙关闭标记；关闭原因分别记录 |
| `ceilings` | 各集群常规请求上限（默认硬件最高 90%，可自定义更低值） |
| `device.info`、`zones.*` | 设备与 CPU 温区缓存 |
| `state.json`、`*.log` | 状态快照与守护/看门狗/烤机日志 |
| `test.json`、`test.status` | 当前或上次烤机结果与采样 |
| `preflight.json` | 开机只读预检快照（安全判定依据）；`preflight-live.json` 由诊断命令刷新，用于运行期查看 |
| `wall_manual`、`daemon_recent.log`、`startup_loop` | 手动确认、启动记录和保护标记 |
| `external.cache` | 外部热控进程检测的 30 秒缓存（供 `status` 使用；诊断命令实时扫描） |
| `update_check.json`、`update.info`、`update.zip` | WebUI 更新检查缓存、待安装更新信息与下载的模块包 |
| `update.json`、`CHANGELOG.md` | 仓库根目录的更新清单与变更日志；`module.prop` 的 `updateJson` 指向 main 上的 `update.json` |

## 兼容性

支持 OnePlus、OPPO、realme 骁龙 8 Gen1 及以上平台及 Redmi Note 12 Turbo 等红米系设备，按 SoC 自动发现集群和温区。覆盖骁龙 7+ Gen2 至 8 Elite Gen5；平台与常见机型表见 [docs/supported-devices.md](docs/supported-devices.md)。

红米/小米/POCO 的已知物理温区和 cooling 可直接通过预检；已知设备只保留警告，未知温区或 CPU 限频组件仍进入安全模式。集群和温区从 `cpufreq/policy*`、`cpu-*`、`cpu_*`、`cpuN*`、`mtktscpu*` 等名称发现，必要时使用 `cpuss/soc/apc`。真机验证以 OnePlus Ace 6（SM8750）为主，其他平台使用模拟 sysfs 和源码接口验证。

## GitHub

https://github.com/humanquark/Userspace_Android_Thermal_Wall

### 发布与更新清单

- 发版时同步改 `module.prop` 的 `version`/`versionCode`，并在 `update.json` 写入相同的 `version`/`versionCode`、指向附件 zip 的 `zipUrl` 和 `CHANGELOG.md` 的 `changelog`。
- 打 `vX.Y.Z-alpha` 标签并创建预发布 Release，附件名与 `zipUrl` 中的文件名一致（`userspace_cpu_thermal_wall-X.Y.Z-alpha.zip`）。
- `module.prop` 的 `updateJson` 固定指向 `main` 分支的 `update.json`；已安装 0.6.4 或更新版本（含 0.7.0）的用户，管理器检查时会看到新 `versionCode` 并提示更新。0.6.3 及更早的安装没有 `updateJson`，需手动安装一次 0.6.4 或更新版本之后才会走上原生更新。`updateJson` 不是随包文件，而是仓库根目录的发布清单。
- SukiSU Nova 通过管理器安装更新包时会重装模块目录，模块运行时的 `config`、`ceilings` 等设置会被清空；更新前如需保留，请先备份。`module.prop`、`update.json` 与 Release 附件三者版本必须一致，否则管理器不会提示或会下载到不符的包。

## 卸载

运行 `uninstall.sh` 或由管理器卸载。会停止看门狗、守护、自检和满载进程，并把所有 `cpufreq` policy 的 `scaling_max_freq` 恢复到可信的硬件最高（`cpuinfo_max_freq` 或频率表最高档；两者都缺失时跳过，避免写入被限频的值），再恢复 0444 权限；随后清理状态、日志、测试、boost、wall_off、算法、配置、预检和启动循环记录。旧版 4.0.0 的 `thermal_wall.ko` 及 `post-fs-data.sh`、`kernel/`、`web_server.sh` 等遗留文件也会被清理。

管理器写入 `disable` / `remove` 后，守护和看门狗会立即停止控制、释放 max 并清理临时测试墙；若卸载时所有 governor 都是 `powersave`，会先恢复可用 governor，必要时恢复 `cpuinfo` min/max 范围。

## 已知限制

- 真机验证以 Ace 6 / SM8750 为主；其他机型可能存在不同的传感器命名、cooling
  行为或 vendor 干预。
- 曲线图的“预测”是基于当前烤机采样拟合的简化热模型与 PID 公式估算，不是厂商
  热模型；用于比较参数方向，不代表精确温度。它跟随 `boost` 开关，并已与守护的硬墙锁存和积分回退保持一致。
- 温度读数是 CPU 结温，不是电池/壳温。
- 常规上限是硬件最高的 90%，高性能模式是硬件最高 100%；两者都不能覆盖系统 cooling/msm_performance，也不能绕过系统安全墙。高性能模式开启但有效上限仍低于请求时，优先考虑系统限频。
- 如果 `cpuinfo_max_freq` 与可用频率表都不存在，硬件最高频率只能取 `scaling_max_freq`；此时本模块不会把该值持久化进 `ceilings`，但也无法判断它是否已被系统限频。
- 控制目标是墙下一档，高温稳定时 PID 会把频率压到刚好维持目标的水平。
