#!/system/bin/sh
# userspace thermal wall service v0.7.0-alpha — 开机启动看门狗
#
# 职责：
# 1. 清理旧版本残留（4.0.0 内核模块/Web 服务、旧进程、旧状态文件）。
# 2. 执行一次性的配置/ceilings 迁移（保留用户自定义值、注释与未知键）。
# 3. 启动 watchdog，由它拉起并看护 daemon。
#
# 迁移标记写不成功时不会写完成标记，下次开机重试；所有多行读取都处理
# “最后一行没有换行”的情况。

PATH=/system/bin:/system/xbin:/vendor/bin:/odm/bin:$PATH
export PATH

case "$0" in
  /*) MODDIR=${0%/*} ;;
  */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) || MODDIR=$(pwd) ;;
  *) MODDIR=$(pwd) ;;
esac
DIR="$MODDIR"
SYS=${TW_SYS:-/sys}
. "$DIR/thermal_lib.sh"
LOG="$DIR/daemon.log"
PIDFILE="$DIR/daemon.pid"
WDPID="$DIR/watchdog.pid"
STOP="$DIR/stop"
CFG="$DIR/config"
CEIL_FILE="$DIR/ceilings"

alive_as() {
    local p="$1" pat="$2"
    tw_is_uint "$p" || return 1
    kill -0 "$p" 2>/dev/null || return 1
    grep -aq -- "$pat" "/proc/$p/cmdline" 2>/dev/null
}

kill_pidfile() {
    local pf="$1" pat="$2" p=""
    [ -f "$pf" ] || return 0
    IFS= read -r p < "$pf" 2>/dev/null
    if alive_as "$p" "$pat"; then
        kill "$p" 2>/dev/null
    fi
}

log_now() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$LOG" 2>/dev/null
}

# 只结束本模块目录下的旧进程（参数为 DIR/name，或参数为 name 且 cwd=DIR）；
# thermal_wall_stress 是烤机负载的独有标记，按独立参数精确匹配清理。
# 不再使用无差别的全局 pkill -f，也不匹配 `sh -c "...name..."` 这类脚本字符串。
kill_stale_procs() {
    local _sig=$1 _pid _cands
    # 先用 ps 缩小候选（一次 fork），再逐个用参数精确校验；避免为每个
    # 进程都 fork tr/readlink。ps 结果只是候选，真正的判定在 tw_proc_* 中。
    _cands=$(ps -A -o PID,ARGS 2>/dev/null | \
        grep -E 'thermal_daemon\.sh|thermal_watchdog\.sh|thermal_test\.sh|web_server\.sh|thermal_wall_stress' | \
        awk '{print $1}' 2>/dev/null)
    for _pid in $_cands; do
        [ "$_pid" = "$$" ] && continue
        tw_is_uint "$_pid" || continue
        if tw_proc_mark "$_pid" "thermal_wall_stress" || \
           tw_proc_script_is "$_pid" "$DIR" "thermal_daemon.sh" || \
           tw_proc_script_is "$_pid" "$DIR" "thermal_watchdog.sh" || \
           tw_proc_script_is "$_pid" "$DIR" "thermal_test.sh" || \
           tw_proc_script_is "$_pid" "$DIR" "web_server.sh"; then
            kill -"$_sig" "$_pid" 2>/dev/null
        fi
    done
}

# 按行重写配置（mode=v045|v0507|v0508|v062|retired），只改指定键的旧默认值，
# 注释、空行、未知键、无 '=' 行原样保留。OUT_CFG_CHANGED=1 表示确实有改动。
cfg_rewrite() {
    local _mode=$1 _line _k _v _nv _drop _changed=0 _tmp="$CFG.tmp"
    OUT_CFG_CHANGED=0
    [ -f "$CFG" ] || return 0
    : > "$_tmp" 2>/dev/null || return 1
    while IFS= read -r _line || [ -n "$_line" ]; do
        _k=""; _v=""; _nv=""; _drop=0
        case "$_line" in
            *=*) _k=${_line%%=*}; _v=${_line#*=} ;;
        esac
        _nv=$_v
        if [ -n "$_k" ]; then
            case "$_mode" in
                v045)
                    if [ "$_k" = "MARGIN_C" ] && [ "$_v" = "2" ]; then _nv=1; fi
                    ;;
                v0507)
                    if [ "$_k" = "MARGIN_C" ] && [ "$_v" = "1" ]; then _nv=5; fi
                    ;;
                v0508)
                    case "$_k" in
                        MARGIN_C) if [ "$_v" = "5" ]; then _nv=6; fi ;;
                        KP) if [ "$_v" = "120" ]; then _nv=90; fi ;;
                        KI) if [ "$_v" = "60" ]; then _nv=30; fi ;;
                        KD) if [ "$_v" = "60" ]; then _nv=40; fi ;;
                        STRENGTH) if [ "$_v" = "50" ]; then _nv=35; fi ;;
                        TIME_MS) if [ "$_v" = "0" ]; then _nv=250; fi ;;
                    esac
                    ;;
                v062)
                    case "$_k" in
                        MARGIN_C) if [ "$_v" = "6" ]; then _nv=1; fi ;;
                        KP) if [ "$_v" = "90" ]; then _nv=180; fi ;;
                        KI) if [ "$_v" = "30" ]; then _nv=25; fi ;;
                        KD) if [ "$_v" = "40" ]; then _nv=150; fi ;;
                    esac
                    ;;
                retired)
                    case "$_k" in
                        KNEE_MARGIN_C|FLOOR) _drop=1 ;;
                    esac
                    ;;
            esac
        fi
        if [ "$_drop" = 1 ]; then
            _changed=1
            continue
        fi
        if [ -n "$_k" ]; then
            if [ "$_nv" != "$_v" ]; then _changed=1; fi
            printf '%s=%s\n' "$_k" "$_nv" >> "$_tmp"
        else
            printf '%s\n' "$_line" >> "$_tmp"
        fi
    done < "$CFG"
    if [ "$_changed" = 0 ]; then
        rm -f "$_tmp" 2>/dev/null
        return 0
    fi
    if mv -f "$_tmp" "$CFG" 2>/dev/null; then
        OUT_CFG_CHANGED=1
        return 0
    fi
    rm -f "$_tmp" 2>/dev/null
    return 1
}

migrate_cfg() {
    local _mode=$1 _marker=$2 _msg=$3
    [ -f "$DIR/$_marker" ] && return 0
    if cfg_rewrite "$_mode"; then
        [ "$OUT_CFG_CHANGED" = "1" ] && log_now "$_msg"
        : > "$DIR/$_marker" 2>/dev/null || log_now "WARN: cannot write $_marker; migration will retry"
    else
        log_now "WARN: config migration $_mode failed; marker not written"
    fi
}

# 0.6.3 的一次性 ceilings 迁移：旧默认值（等于/高于硬件最高）改为 90%，
# 用户自定义的更低值保留，非法值按默认 90% 处理。
# 只有至少一个集群的硬件上限可信时才迁移；CL_COUNT=0、全部不可信、
# 写文件失败都不写 .v063ceil 完成标记。
migrate_ceilings() {
    local _line _k _v _nv _idx _max _min _def _changed=0 _trusted=0 _tmp="$CEIL_FILE.tmp"
    local _i _valid _write_ok
    [ -f "$CEIL_FILE" ] || return 0
    [ -f "$DIR/.v063ceil" ] && return 0
    tw_discover_clusters
    tw_validate_clusters
    if [ "$CL_COUNT" -le 0 ]; then
        log_now "ceilings migration skipped: no cpufreq cluster discovered"
        return 0
    fi
    _i=0
    while [ "$_i" -lt "$CL_COUNT" ]; do
        eval "_valid=\$CL_ABS_VALID_$_i"
        if [ "$_valid" = "1" ]; then _trusted=1; break; fi
        _i=$(( _i + 1 ))
    done
    if [ "$_trusted" = 0 ]; then
        log_now "ceilings migration skipped: hardware max unavailable for all clusters"
        return 0
    fi
    : > "$_tmp" 2>/dev/null || {
        log_now "WARN: cannot write ceilings temp file; migration will retry"
        return 0
    }
    while IFS= read -r _line || [ -n "$_line" ]; do
        _k=""; _v=""; _idx=-1
        case "$_line" in
            *=*) _k=${_line%%=*}; _v=${_line#*=} ;;
        esac
        case "$_k" in
            SILVER_CEIL|CLUSTER0_CEIL) _idx=0 ;;
            PRIME_CEIL|CLUSTER1_CEIL)  _idx=1 ;;
            CLUSTER2_CEIL)             _idx=2 ;;
            CLUSTER3_CEIL)             _idx=3 ;;
        esac
        if [ "$_idx" -ge 0 ] && [ "$_idx" -lt "$CL_COUNT" ]; then
            eval "_valid=\$CL_ABS_VALID_$_idx"
            if [ "$_valid" != "1" ]; then
                # 硬件上限不可信：保留原值，等运行时按可用最大值封顶。
                printf '%s\n' "$_line" >> "$_tmp"
                continue
            fi
            eval "_max=\$CL_MAX_$_idx"
            eval "_min=\$CL_MIN_$_idx"
            tw_is_uint "$_max" || _max=0
            tw_is_uint "$_min" || _min=0
            _nv=$_v
            if ! tw_ceil_value_ok "$_nv"; then _nv=0; fi
            if [ "$_max" -gt 0 ]; then
                tw_cap_normal_ceil "$_max"; _def=$OUT_CEIL
                if [ "$_nv" -le 0 ] || [ "$_nv" -ge "$_max" ]; then _nv=$_def; fi
                if [ "$_nv" -gt "$_def" ]; then _nv=$_def; fi
                if [ "$_nv" -lt "$_min" ]; then _nv=$_min; fi
            fi
            if [ "$_nv" != "$_v" ]; then _changed=1; fi
            printf '%s=%s\n' "$_k" "$_nv" >> "$_tmp" 2>/dev/null
        else
            printf '%s\n' "$_line" >> "$_tmp" 2>/dev/null
        fi
    done < "$CEIL_FILE"
    _write_ok=0
    if [ -s "$_tmp" ]; then
        if mv -f "$_tmp" "$CEIL_FILE" 2>/dev/null; then _write_ok=1; fi
        rm -f "$_tmp" 2>/dev/null
        if [ "$_write_ok" = "1" ]; then
            [ "$_changed" = "1" ] && log_now "ceilings migrated: normal ceiling capped at 90% of hardware max"
        else
            log_now "WARN: ceilings migration write failed; marker not written"
            return 0
        fi
    else
        rm -f "$_tmp" 2>/dev/null
        if tw_write_default_ceilings "$CEIL_FILE"; then
            _write_ok=1
            log_now "ceilings regenerated: default normal ceiling = 90% of hardware max"
        else
            log_now "WARN: ceilings empty and defaults could not be written; marker not written"
            return 0
        fi
    fi
    [ "$_write_ok" = "1" ] || return 0
    : > "$DIR/.v063ceil" 2>/dev/null || log_now "WARN: cannot write .v063ceil; migration will retry"
}

mkdir -p "$DIR" 2>/dev/null

log_now "service.sh starting"

# 已标记停用/待移除的模块不启动看门狗。守护会在运行时检查这两个标记并
# 主动释放频率；这里只作为开机兜底。
if [ -e "$DIR/disable" ] || [ -e "$DIR/remove" ]; then
    log_now "module disabled/remove pending; service not starting"
    exit 0
fi

# 自动修复旧版本遗留：残留的 test_wall/test_boost 说明上次烤机没有正常
# 收尾（旧版在卸载时可能留下 70℃ 测试墙）。清标记后把我们的 max 请求
# 释放回硬件上限；不触碰其他模块或系统 trip/cooling。
_stale_test=0
if [ -e "$DIR/test_wall" ] || [ -e "$DIR/test_boost" ]; then
    _stale_test=1
fi

# 0) 清理旧版本遗留：4.0.0 曾通过 post-fs-data.sh 加载 thermal_wall.ko，
# 它的旧 uninstall 不卸载内核模块，导致卸载后频率仍被 QoS 限制。
rm -rf "$DIR/kernel" "$DIR/post-fs-data.sh" "$DIR/webui" 2>/dev/null
if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
    log_now "legacy kernel module thermal_wall loaded; unloading"
    command -v rmmod >/dev/null 2>&1 && rmmod thermal_wall 2>/dev/null
    if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
        /system/bin/rmmod thermal_wall 2>/dev/null
    fi
    if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
        log_now "WARN: legacy thermal_wall kernel module still loaded; reboot may be required"
    fi
fi

# 1) 通知旧看门狗退出（其退出清理会顺带停掉旧守护），并精准按 PID 停旧实例
: > "$STOP" 2>/dev/null
kill_pidfile "$WDPID" "thermal_watchdog.sh"
kill_pidfile "$PIDFILE" "thermal_daemon.sh"

# 2) 清理本模块目录下的旧实例（旧版本以相对路径启动时靠 cwd 匹配），
# 以及旧版 4.0.0 的 web_server 与烤机负载；不使用全局 pkill。
kill_stale_procs TERM
sleep 1
kill_stale_procs KILL
sleep 1

# 3) 清理旧版本遗留文件/pid/测试快照，避免误判
rm -f "$PIDFILE" "$WDPID" "$STOP" "$DIR/web_server.sh" "$DIR/web_server.pid" "$DIR/status.json" \
      "$DIR/test.json" "$DIR/test.status" "$DIR/test.pid" "$DIR/test_load.pid" "$DIR/test.log" \
      "$DIR/zones.list" "$DIR/zones.kind" "$DIR/wake" "$DIR/test_boost" "$DIR/test_wall" \
      "$DIR/daemon_recent.log" "$DIR/startup_loop" "$DIR/daemon_exit" \
      "$DIR/preflight.json.tmp" "$DIR/preflight-live.json.tmp" "$DIR/preflight.stderr" "$DIR/.preflight_ps.tmp" \
      "$DIR/.proc_thermal.tmp" "$DIR/.proc_all.tmp" 2>/dev/null
if [ "$_stale_test" = 1 ]; then
    tw_discover_clusters
    tw_validate_clusters
    tw_release_all_max
    log_now "stale test markers repaired; module max requests released"
fi

# 0.4.2 的 unlock 是“暂停温控墙”；0.4.5 改为“高性能模式，墙继续生效”。
# 升级后保留开关状态，但含义按 0.4.5 执行。
if [ -e "$DIR/unlock" ]; then
    : > "$DIR/boost" 2>/dev/null
    rm -f "$DIR/unlock" 2>/dev/null
fi

# 配置迁移链。每步只在标记不存在时运行，且只有迁移成功才写标记。
migrate_cfg v045 ".v045" "config migrated: MARGIN_C 2 -> 1 (0.4.5 default)"
migrate_cfg v0507 ".v0507" "config migrated: temperature spacing"
migrate_cfg v0508 ".v0508" "config migrated: smoother PID defaults"
migrate_cfg v062 ".v062" "config migrated: 0.6.2 target near wall and faster PID gains"

# 0.6.3：PID 不再使用“满频温度”(KNEE_MARGIN_C) 和“目标处基准输出”(FLOOR)。
# 先保留旧版本迁移链（它们处理的是 MARGIN_C/KP/KI/KD 等仍有效的参数），
# 再清理这两个已退役键；旧版本升级时不会因为残留键影响新默认行为。
if [ -f "$CFG" ]; then
    if cfg_rewrite retired && [ "$OUT_CFG_CHANGED" = "1" ]; then
        log_now "config cleanup: removed retired KNEE_MARGIN_C/FLOOR keys"
    fi
fi

# 0.6.3 的 ceilings 迁移（一次性）。
migrate_ceilings

# 4) 启动看门狗，由它拉起并看护 daemon
if command -v nohup >/dev/null 2>&1; then
    nohup sh "$DIR/thermal_watchdog.sh" >> "$LOG" 2>&1 &
else
    sh "$DIR/thermal_watchdog.sh" >> "$LOG" 2>&1 &
fi
sleep 2

_w=""
[ -f "$WDPID" ] && IFS= read -r _w < "$WDPID" 2>/dev/null
if alive_as "$_w" "thermal_watchdog.sh"; then
    _d=""
    [ -f "$PIDFILE" ] && IFS= read -r _d < "$PIDFILE" 2>/dev/null
    if alive_as "$_d" "thermal_daemon.sh"; then
        log_now "service.sh ok: watchdog=$_w daemon=$_d"
    else
        log_now "service.sh warning: watchdog=$_w started, daemon not up yet"
    fi
else
    log_now "service.sh ERROR: watchdog failed to start"
fi
