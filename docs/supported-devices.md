# 支持的平台与机型

适用于模块 `0.7.1-alpha`。

本项目按 **SoC + 内核接口** 适配，不按具体机型写白名单。OnePlus、OPPO、realme 使用同一套 ColorOS/Realme UI 内核与 `cpufreq` / `thermal_zone` 接口，同一 SoC 的地区版、运营商版、联名版通常无需单独适配。

覆盖骁龙 7+ Gen2 至 8 Elite Gen5（含 8s 与 8 Elite 系列；8 Gen1 为主力验证起点）：

| SoC | 平台名 | CPU 集群 | 常见机型 |
|---|---|---|---|
| SM7475 | 骁龙 7+ Gen2 | 3 | Redmi Note 12 Turbo、POCO F5 |
| SM8450 | 骁龙 8 Gen1 | 3 | OnePlus 10 Pro、OPPO Find X5 Pro（骁龙版）、realme GT2 Pro |
| SM8475 | 骁龙 8+ Gen1 | 3 | OnePlus 10T / Ace Pro / Ace 2 / 11R、OPPO Find N2、OPPO Reno9 Pro+ / Reno10 Pro+、realme GT2 大师探索版 / GT Neo5 / GT3 |
| SM8550 | 骁龙 8 Gen2 | 3 | OnePlus 11 / Ace 2 Pro / Ace 3 / 12R / Open、OPPO Find X6 Pro、OPPO Find N3、realme GT5 |
| SM8635 | 骁龙 8s Gen3 | 3 | OnePlus Nord 5、realme GT6（海外）、realme GT Neo6 |
| SM8650 | 骁龙 8 Gen3 | 4 | OnePlus 12 / Ace 3 Pro / Ace 5 / 13R、OPPO Find X7 Ultra、realme GT5 Pro、realme GT6（国行） |
| SM8735 | 骁龙 8s Gen4 | 4 | OnePlus Turbo 6 / Nord 6、OPPO K13 Turbo Pro |
| SM8750 | 骁龙 8 Elite | 2 | OnePlus 13 / Ace 5 Pro / Ace 6、OPPO Find X8 Ultra、OPPO Find N5、realme GT7 Pro / GT8 |
| SM8845 | 骁龙 8 Gen5 | 2 | OnePlus Ace 6T / 15R、realme Neo8 |
| SM8850 | 骁龙 8 Elite Gen5 | 2 | OnePlus 15、OPPO Find X9 Ultra、realme GT8 Pro |

## 适配原则

- 集群由 `cpufreq/policy*` 自动发现，支持 `related_cpus` / `affected_cpus` 的空格、逗号、范围格式，1–4 个集群均可工作。
- CPU 结温从 `/sys/class/thermal` 的 `cpu-*` 读取：支持 2/3 级的 `cpu-0-0`、`cpu-1-8`（SM8450、SM8475、SM8550 等），3/4 级的 `cpu-0-0-0`、`cpu-2-2-1`（SM8635 之后多个平台），以及 `cpu_*`、`cpuN*`、`mtktscpu*`；无专用 CPU 温区时回退 `cpuss/soc/apc`。
- 不同平台 CPU 温区数量不同，模块按实际暴露的 CPU 温区工作；`cpu_therm` 等虚拟温区仅作 vendor 回退，不覆盖物理 CPU 温区。
- 红米/小米/POCO 的已知物理温区与 cooling 组件可直接通过预检；未知温区或 CPU 限频组件进入安全模式。
- 机型表中的平台来自 OnePlusOSS 对应内核源码；具体地区型号以实际内核接口为准。

## 验证范围

- 真机验证：OnePlus Ace 6（SM8750）的温控墙开关、高性能模式、查询间隔、降频强度与烤机自检。
- 模拟验证：2/3/4 集群、`cpu-0-0` 与 `cpu-0-0-0` 温区命名、CPU 列表范围格式、4 集群默认上限，以及 Redmi Note 12 Turbo（SM7475）的 3 集群、`cpu-0-*` / `cpu-1-*` 物理温区和 `thermal-cpufreq-*`、`cpu0`、`cpu4`、`cpu7`、`cpu-hotplug*` 等已知 cooling 组件。

使用上述 SoC 但工作异常时，请先查看 WebUI 的“诊断数据”，并在 GitHub Issue 中附上设备型号、SoC 和诊断结果。
