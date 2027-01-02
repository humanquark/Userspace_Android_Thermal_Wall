#!/system/bin/sh
# thermal_test.sh v0.7.0-alpha — 内置固定 15 秒烤机自检（独立测试墙，不调用 PID）
#
# 由 WebUI 的 test-start 在后台启动。
# 固定满载观察 15 秒，期间持续采样温度/主频/有效上限：
#   - 是否越过温度墙
#   - 越墙后多久把有效 max 压到最低（控制响应，目标 500ms）
#   - 温度多久回到墙以下（带载回墙）
#   - 回墙后频率是否从最低上限释放出来
#   - 停载后温度多久回到墙下（recover_after_stop_ms，最多约 3 秒、200ms 采样）
# 结果写入 test.json；运行中状态写入 test.status。
# 中途停止（TERM/INT）也会保留已经采到的数据并写出结果。
# 守护进程在运行中/结束时退出属于阻断失败：daemon=0、verdict=fail（不覆盖中断/取消），
# 原 reason 保留并追加“守护进程退出”。
# 这是测试工具，不参与日常温控；日常控制仍是 thermal_daemon.sh。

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
CFG="$DIR/config"
WALL_OFF_FILE="$DIR/wall_off"
DAEMON_PID="$DIR/daemon.pid"
DAEMON_START_PID=""
TPID="$DIR/test.pid"
STATUS="$DIR/test.status"
RESULT="$DIR/test.json"
LOADPIDS="$DIR/test_load.pid"
LOG="$DIR/test.log"
LOAD_MARK="thermal_wall_stress"
TEST_BOOST_FILE="$DIR/test_boost"
TEST_WALL_FILE="$DIR/test_wall"
TEST_MODE="independent"

SAMPLE_SLEEP=0.1
SAMPLE_EVERY_MS=200
TEST_MS=15000
BOOST_ATTEMPTS=20
BOOST_STEP_SLEEP=0.2
BOOST_BUDGET_TAIL_MS=500
BOOST_BUDGET_MIN_MS=1500
BOOST_LOW_PCT=90
MAX_SAMPLES=240
STATUS_EVERY_MS=500
TIME_PERIOD_MS=2000000000
LOG_MAX_BYTES=131072
RECOVER_STOP_MAX_MS=3000
RECOVER_STOP_STEP_SLEEP=0.2
DAEMON_CHECK_EVERY_MS=500

WALL_C=95
ORIGINAL_WALL_C=95
BOOST_INTERVAL_MS=1000
START_C=0
PEAK_C=0
PEAK_MC=0
FINAL_C=0
CROSSED=0
CROSS_MS=-1
CONTROL_MS=-1
RECOVER_MS=-1
FREQ_RELEASE_MS=-1
RECOVER_STOP_MS=-1
STOP_MS=-1
ELAPSED_MS=0
STOPPED=0
SAFETY_ABORT=0
READ_FAIL=0
ALREADY_MIN=0
DAEMON_OK=0
DAEMON_EXITED=0
CORES=0
VERDICT=""
REASON=""
ADVICE=""
VERDICT_SCOPE=""
PHASE="preparing"
T_MC=0
MAX_JSON=""
ALL_READ=0
ALL_MIN=0
BOOST_OK=0
BOOST_CHECKED=0
BOOST_REASON=""
BOOST_ATTEMPTS_DONE=0
BOOST_TEMP_C=0
BOOST_MAX_JSON=""
BOOST_ABS_JSON=""
GOVERNOR_LOCKED=0
WALL_REDUCED=0
WALL_REDUCED_REASON=""
FREQ_CUR=0
TRIP_C=0
LOAD_ON=0
S_JSON=""
LAST_SAMPLE_MS=-1
LAST_DAEMON_CHECK_MS=-1000
SAMPLE_COUNT=0
POST_CONTROL_MAX_C=0
OVER_WALL_AFTER_CONTROL=0
LAST_TRIP_MS=-1000
COMPLETE=1
INTERRUPTED=0
PRE_INTERRUPT=0

# 兼容旧调用点（内部值）；外部输入用 tw_parse_uint。
is_uint() {
    tw_is_uint "$1"
}

norm_num() {
    tw_norm "$1"
}

uptime_ms() {
    local up sec frac
    up=""
    IFS=' ' read -r up _ < /proc/uptime 2>/dev/null || :
    case "$up" in
        *.*) sec=${up%.*}; frac=${up#*.} ;;
        *) sec=$up; frac=00 ;;
    esac
    case "$sec" in ''|*[!0-9]*) sec=0 ;; esac
    case "$frac" in
        [0-9]) frac="${frac}0" ;;
        [0-9][0-9]) ;;
        *) frac=00 ;;
    esac
    tw_norm "$sec"; sec=$OUT_NUM
    tw_norm "$frac"; frac=$OUT_NUM
    sec=$(( sec % 2000000 ))
    OUT_MS=$(( sec * 1000 + frac * 10 ))
}

# 两个 uptime 毫秒值的差（32 位取模回绕安全）
ms_diff() {
    local d=$(( $1 - $2 ))
    [ "$d" -lt 0 ] && d=$(( d + TIME_PERIOD_MS ))
    OUT_D=$d
}

read_cfg() {
    # 独立测试墙模式：只读取墙值与守护查询间隔（INTERVAL_MS，缺失时由 INTERVAL 推导），
    # 不读取 PID 目标、满频或算法参数。末行无换行也读入。
    local w=95 ims="" iv="" k v
    if [ -f "$CFG" ]; then
        while IFS='=' read -r k v || [ -n "$k" ]; do
            case "$k" in
                WALL_C) tw_parse_uint "$v" && w=$OUT_NUM ;;
                INTERVAL_MS) tw_parse_uint "$v" && ims=$OUT_NUM ;;
                INTERVAL) tw_parse_uint "$v" && iv=$OUT_NUM ;;
            esac
        done < "$CFG"
    fi
    if [ -z "$ims" ]; then
        if [ -n "$iv" ]; then
            [ "$iv" -lt 1 ] && iv=1
            [ "$iv" -gt 10 ] && iv=10
            ims=$(( iv * 1000 ))
        else
            ims=1000
        fi
    fi
    [ "$w" -lt 70 ] && w=70
    [ "$w" -gt 105 ] && w=105
    [ "$ims" -lt 50 ] && ims=50
    [ "$ims" -gt 2000 ] && ims=2000
    BOOST_INTERVAL_MS=$ims
    ORIGINAL_WALL_C=$w
    WALL_C=$w
}

daemon_alive() {
    local p=""
    [ -f "$DAEMON_PID" ] && IFS= read -r p < "$DAEMON_PID" 2>/dev/null
    is_uint "$p" || return 1
    [ "$p" -gt 1 ] || return 1
    kill -0 "$p" 2>/dev/null || return 1
    grep -aq -- "thermal_daemon.sh" "/proc/$p/cmdline" 2>/dev/null
}

# 守护是否仍是测试开始时的那个实例。看门狗可能在几百毫秒内拉起新守护，
# 只看“当前有守护”会掩盖测试中途的崩溃，因此必须校验 pid 未变化。
daemon_same() {
    local p=""
    [ -n "$DAEMON_START_PID" ] || return 1
    [ -f "$DAEMON_PID" ] && IFS= read -r p < "$DAEMON_PID" 2>/dev/null
    [ "$p" = "$DAEMON_START_PID" ] || return 1
    daemon_alive
}

scan_zones() {
    tw_scan_cpu_zones
}

# 读取已发现 CPU 区的最高毫摄氏度到 OUT_TMC；成功返回 0
read_temp_max() {
    tw_read_cpu_temp || return 1
    OUT_TMC=$OUT_MC
    return 0
}

# 读取所有集群的 scaling_max/min：MAX_JSON 用于 status，
# ALL_MIN 只有全部集群都读成功且 max<=min 时才为 1。
read_cluster_snapshot() {
    local i node mx mn cur mj="" allmin=1 maxcur=0
    i=0
    while [ "$i" -lt "$CL_COUNT" ]; do
        eval "node=\$CL_NODE_$i"
        mx=""; mn=""
        IFS= read -r mx < "$node/scaling_max_freq" 2>/dev/null || :
        IFS= read -r mn < "$node/scaling_min_freq" 2>/dev/null || :
        if ! is_uint "$mx" || ! is_uint "$mn"; then
            ALL_READ=0
            ALL_MIN=0
            return 1
        fi
        [ "$mx" -gt "$mn" ] && allmin=0
        mj="${mj:+$mj,}$mx"
        cur=""
        IFS= read -r cur < "$node/scaling_cur_freq" 2>/dev/null || :
        if is_uint "$cur" && [ "$cur" -gt "$maxcur" ]; then maxcur=$cur; fi
        i=$(( i + 1 ))
    done
    MAX_JSON=$mj
    FREQ_CUR=$maxcur
    ALL_READ=1
    ALL_MIN=$allmin
    return 0
}

# 检查测试提速是否真正生效：所有集群有效 max 必须严格高于硬件最高值的 90%。
boost_effective() {
    local i node mx abs
    i=0
    while [ "$i" -lt "$CL_COUNT" ]; do
        eval "node=\$CL_NODE_$i"
        eval "abs=\$CL_MAX_$i"
        mx=""
        IFS= read -r mx < "$node/scaling_max_freq" 2>/dev/null || :
        is_uint "$mx" || return 1
        is_uint "$abs" || return 1
        [ "$abs" -gt 0 ] || return 1
        [ $(( mx * 100 )) -gt $(( abs * BOOST_LOW_PCT )) ] || return 1
        i=$(( i + 1 ))
    done
    return 0
}

# 所有集群都被外部 governor 锁为 powersave 时返回 0。
all_powersave() {
    local i node gov
    [ "$CL_COUNT" -gt 0 ] || return 1
    i=0
    while [ "$i" -lt "$CL_COUNT" ]; do
        eval "node=\$CL_NODE_$i"
        gov=""
        IFS= read -r gov < "$node/scaling_governor" 2>/dev/null || :
        [ "$gov" = "powersave" ] || return 1
        i=$(( i + 1 ))
    done
    return 0
}

# 记录所有集群当前 max 和硬件 max，便于报告分析系统锁频。
snapshot_boost_strings() {
    local i node mx abs mj="" aj=""
    i=0
    while [ "$i" -lt "$CL_COUNT" ]; do
        eval "node=\$CL_NODE_$i"
        eval "abs=\$CL_MAX_$i"
        mx=""
        IFS= read -r mx < "$node/scaling_max_freq" 2>/dev/null || :
        is_uint "$mx" || mx=0
        is_uint "$abs" || abs=0
        mj="${mj:+$mj,}$mx"
        aj="${aj:+$aj,}$abs"
        i=$(( i + 1 ))
    done
    BOOST_MAX_JSON=$mj
    BOOST_ABS_JSON=$aj
}

update_kernel_trip() {
    TRIP_C=0
    tw_read_kernel_trip_c 2>/dev/null && TRIP_C=$OUT_TRIP_C
}

append_sample() {
    [ "$SAMPLE_COUNT" -ge "$MAX_SAMPLES" ] && return 0
    local pt="[$ELAPSED_MS,$(( T_MC / 1000 )),$FREQ_CUR,$WALL_C,$TRIP_C,$LOAD_ON]"
    if [ -z "$S_JSON" ]; then S_JSON=$pt; else S_JSON="$S_JSON,$pt"; fi
    SAMPLE_COUNT=$(( SAMPLE_COUNT + 1 ))
    LAST_SAMPLE_MS=$ELAPSED_MS
}

# 停止本测试启动的满载负载：仅按 test_load.pid 中的 pid + cmdline 校验后终止
# （不使用宽 pkill -f，避免误杀其它目录/同名进程）。
stop_load() {
    local p=""
    LOAD_ON=0
    if [ -f "$LOADPIDS" ]; then
        while IFS= read -r p || [ -n "$p" ]; do
            case "$p" in ''|*[!0-9]*) continue ;; esac
            if kill -0 "$p" 2>/dev/null && grep -aq -- "$LOAD_MARK" "/proc/$p/cmdline" 2>/dev/null; then
                kill "$p" 2>/dev/null
            fi
        done < "$LOADPIDS"
        sleep 0.2
        while IFS= read -r p || [ -n "$p" ]; do
            case "$p" in ''|*[!0-9]*) continue ;; esac
            if kill -0 "$p" 2>/dev/null && grep -aq -- "$LOAD_MARK" "/proc/$p/cmdline" 2>/dev/null; then
                kill -9 "$p" 2>/dev/null
            fi
        done < "$LOADPIDS"
    fi
    rm -f "$LOADPIDS" 2>/dev/null
}

cleanup() {
    local p=""
    stop_load
    if [ -f "$TPID" ]; then
        IFS= read -r p < "$TPID" 2>/dev/null
        [ "$p" = "$$" ] && rm -f "$TPID" 2>/dev/null
    fi
    rm -f "$LOADPIDS" 2>/dev/null
    rm -f "$TEST_BOOST_FILE" "$TEST_WALL_FILE" 2>/dev/null
}

# test.log 截断：超过 128KB 时只保留最近 32KB。
truncate_log() {
    local sz
    sz=$(wc -c < "$LOG" 2>/dev/null)
    case "$sz" in
        ''|*[!0-9]*) return 0 ;;
    esac
    [ "$sz" -gt "$LOG_MAX_BYTES" ] || return 0
    if tail -c 32768 "$LOG" > "$LOG.tmp.$$" 2>/dev/null; then
        mv -f "$LOG.tmp.$$" "$LOG" 2>/dev/null || rm -f "$LOG.tmp.$$" 2>/dev/null
    else
        rm -f "$LOG.tmp.$$" 2>/dev/null
        : > "$LOG" 2>/dev/null
    fi
}

write_status() {
    printf '{"running":true,"phase":"%s","elapsed_ms":%s,"temp_c":%s,"peak_c":%s,"wall":%s,"original_wall":%s,"controller":"test_wall","max":[%s],"crossed":%s,"control_ms":%s,"recover_ms":%s,"freq_release_ms":%s,"boost_ok":%s,"boost_reason":"%s","governor_locked":%s,"wall_reduced":%s,"test_mode":"%s","pid_active_during_test":%s,"kernel_trip_c":%s,"complete":%s,"interrupted":%s,"sample_count":%s,"boost_attempts":%s,"boost_temp":%s,"boost_max":[%s],"boost_abs":[%s],"samples":[%s]}\n' \
        "$PHASE" "$ELAPSED_MS" "$(( T_MC / 1000 ))" "$PEAK_C" "$WALL_C" "$ORIGINAL_WALL_C" "$MAX_JSON" \
        "$CROSSED" "$CONTROL_MS" "$RECOVER_MS" "$FREQ_RELEASE_MS" "$BOOST_OK" "$BOOST_REASON" "$GOVERNOR_LOCKED" "$WALL_REDUCED" \
        "$TEST_MODE" "0" "$TRIP_C" "$COMPLETE" "$INTERRUPTED" "$SAMPLE_COUNT" "$BOOST_ATTEMPTS_DONE" "$BOOST_TEMP_C" "$BOOST_MAX_JSON" "$BOOST_ABS_JSON" "$S_JSON" > "$STATUS.tmp.$$" 2>/dev/null && \
        mv -f "$STATUS.tmp.$$" "$STATUS" 2>/dev/null
    rm -f "$STATUS.tmp.$$" 2>/dev/null
}

write_result() {
    local epoch=""
    epoch=$(date +%s 2>/dev/null)
    case "$epoch" in ''|*[!0-9]*) epoch=0 ;; esac
    printf '{"running":false,"ts":%s,"verdict":"%s","reason":"%s","advice":"%s","wall":%s,"original_wall":%s,"controller":"test_wall","start_c":%s,"peak_c":%s,"final_c":%s,"crossed":%s,"control_ms":%s,"recover_ms":%s,"freq_release_ms":%s,"recover_after_stop_ms":%s,"stop_ms":%s,"elapsed_ms":%s,"duration_target_ms":%s,"complete":%s,"interrupted":%s,"sample_count":%s,"daemon":%s,"already_min":%s,"safety_abort":%s,"cores":%s,"boost_ok":%s,"boost_reason":"%s","governor_locked":%s,"test_mode":"%s","pid_active_during_test":%s,"boost_attempts":%s,"boost_temp":%s,"boost_max":[%s],"boost_abs":[%s],"wall_reduced":%s,"wall_reduced_reason":"%s","kernel_trip_c":%s,"post_control_max_c":%s,"over_wall_after_control":%s,"verdict_scope":"%s","samples":[%s]}\n' \
        "$epoch" "$VERDICT" "$REASON" "$ADVICE" "$WALL_C" "$ORIGINAL_WALL_C" \
        "$START_C" "$PEAK_C" "$FINAL_C" "$CROSSED" "$CONTROL_MS" "$RECOVER_MS" "$FREQ_RELEASE_MS" "$RECOVER_STOP_MS" "$STOP_MS" \
        "$ELAPSED_MS" "$TEST_MS" "$COMPLETE" "$INTERRUPTED" "$SAMPLE_COUNT" "$DAEMON_OK" "$ALREADY_MIN" "$SAFETY_ABORT" "$CORES" \
        "$BOOST_OK" "$BOOST_REASON" "$GOVERNOR_LOCKED" "$TEST_MODE" "0" "$BOOST_ATTEMPTS_DONE" "$BOOST_TEMP_C" "$BOOST_MAX_JSON" "$BOOST_ABS_JSON" \
        "$WALL_REDUCED" "$WALL_REDUCED_REASON" "$TRIP_C" "$POST_CONTROL_MAX_C" "$OVER_WALL_AFTER_CONTROL" "$VERDICT_SCOPE" "$S_JSON" > "$RESULT.tmp.$$" 2>/dev/null && \
        mv -f "$RESULT.tmp.$$" "$RESULT" 2>/dev/null
    rm -f "$RESULT.tmp.$$" 2>/dev/null
}

early_error() {
    VERDICT="error"
    REASON="$1"
    ADVICE="$2"
    ELAPSED_MS=0
    COMPLETE=1
    write_result
    echo "early error: $REASON" >> "$LOG"
    exit 0
}

# 停载后温度回墙测量（有界：最多约 3 秒、200ms 采样）。
# - 已低于墙：0（或首采样时刻实测毫秒）；
# - 超时/未越墙/中断/读不到温度：保持 -1。
# 只在主测试窗口结束后调用，不改变 15s 主窗口与取消路径。
measure_recover_after_stop() {
    local _rs0=0
    RECOVER_STOP_MS=-1
    [ "$CROSSED" = 1 ] || return 0
    [ "$INTERRUPTED" = 1 ] && return 0
    [ "$READ_FAIL" = 1 ] && return 0
    [ "$DAEMON_OK" = 1 ] || return 0
    if [ "$T_MC" -lt "$WALL_MC" ]; then
        RECOVER_STOP_MS=0
        return 0
    fi
    uptime_ms
    _rs0=$OUT_MS
    while :; do
        sleep "$RECOVER_STOP_STEP_SLEEP"
        if ! read_temp_max; then break; fi
        T_MC=$OUT_TMC
        if [ "$T_MC" -lt "$WALL_MC" ]; then
            uptime_ms
            ms_diff "$OUT_MS" "$_rs0"
            RECOVER_STOP_MS=$OUT_D
            break
        fi
        uptime_ms
        ms_diff "$OUT_MS" "$_rs0"
        [ "$OUT_D" -ge "$RECOVER_STOP_MAX_MS" ] && break
    done
    return 0
}

mkdir -p "$DIR" 2>/dev/null
trap 'cleanup' EXIT
trap 'INTERRUPTED=1' TERM INT HUP
echo $$ > "$TPID" 2>/dev/null

# 清理上一轮残留：只按旧 test_load.pid + cmdline 校验清理，不使用宽 pkill。
if [ -f "$LOADPIDS" ]; then
    while IFS= read -r _lp || [ -n "$_lp" ]; do
        case "$_lp" in ''|*[!0-9]*) continue ;; esac
        if kill -0 "$_lp" 2>/dev/null && grep -aq -- "$LOAD_MARK" "/proc/$_lp/cmdline" 2>/dev/null; then
            kill "$_lp" 2>/dev/null
        fi
    done < "$LOADPIDS"
    sleep 0.2
    while IFS= read -r _lp || [ -n "$_lp" ]; do
        case "$_lp" in ''|*[!0-9]*) continue ;; esac
        if kill -0 "$_lp" 2>/dev/null && grep -aq -- "$LOAD_MARK" "/proc/$_lp/cmdline" 2>/dev/null; then
            kill -9 "$_lp" 2>/dev/null
        fi
    done < "$LOADPIDS"
fi
rm -f "$LOADPIDS" "$STATUS" "$STATUS.tmp" "$STATUS.tmp.$$" "$RESULT" "$RESULT.tmp" "$RESULT.tmp.$$" \
      "$TEST_BOOST_FILE" "$TEST_WALL_FILE" 2>/dev/null
truncate_log

read_cfg
tw_discover_clusters
tw_validate_clusters

if [ -e "$DIR/remove" ] || [ -e "$DIR/disable" ]; then
    early_error "模块已停用或等待移除" "重新启用模块并重启后再测试。"
fi
if [ -e "$WALL_OFF_FILE" ]; then
    early_error "温控墙已关闭，无法测试降频响应" "先在 WebUI 点顶部状态打开温控墙，再运行烤机自检。"
fi
IFS= read -r DAEMON_START_PID < "$DAEMON_PID" 2>/dev/null
if ! daemon_alive; then
    DAEMON_OK=0
    early_error "守护进程未运行，无法测试温控墙" "请在 WebUI 确认守护为运行中；必要时重启模块后再测。"
fi
if [ "$CL_COUNT" -eq 0 ]; then
    early_error "找不到可用的 cpufreq 集群" "请把本报告和 WebUI 诊断数据发给开发者，以便补充机型适配。"
fi
scan_zones
if [ -z "$CPU_ZONES" ]; then
    early_error "找不到 CPU 温度传感器" "请检查设备热区/重启后再试；把报告发给开发者以补充机型适配。"
fi
if ! read_temp_max; then
    early_error "读取 CPU 温度失败" "请检查热区/重启后再试；把本报告发给开发者。"
fi
START_C=$(( OUT_TMC / 1000 ))
PEAK_C=$START_C
PEAK_MC=$OUT_TMC
T_MC=$OUT_TMC
FINAL_C=$START_C

WALL_MC=$(( WALL_C * 1000 ))

# 初始 max 快照；系统可能已经在限频
ALREADY_MIN=0
if read_cluster_snapshot; then
    [ "$ALL_MIN" = 1 ] && ALREADY_MIN=1
else
    MAX_JSON=""
fi
DAEMON_OK=1

# ------------------------------------------------------------
# 自动提速检查：总预算覆盖至少一个查询间隔（下限 1.5s），避免守护还在
# 上一轮 base_sleep 分片里就把慢响应误判成系统锁频；采样间隔 200ms 用于
# 过滤单次瞬时读数。阈值要求 >90%，避免常规 90% 上限被当成提速生效。
# ------------------------------------------------------------
BOOST_CHECKED=1
printf 'independent\n' > "$TEST_BOOST_FILE" 2>/dev/null
: > "$DIR/wake" 2>/dev/null
PHASE="preparing"
ELAPSED_MS=0
write_status
BOOST_BUDGET_MS=$(( BOOST_INTERVAL_MS + BOOST_BUDGET_TAIL_MS ))
[ "$BOOST_BUDGET_MS" -lt "$BOOST_BUDGET_MIN_MS" ] && BOOST_BUDGET_MS=$BOOST_BUDGET_MIN_MS
uptime_ms
_BOOST_START_MS=$OUT_MS
_attempt=0
while [ "$_attempt" -lt "$BOOST_ATTEMPTS" ]; do
    sleep "$BOOST_STEP_SLEEP"
    _attempt=$(( _attempt + 1 ))
    BOOST_ATTEMPTS_DONE=$_attempt
    if ! daemon_same; then
        DAEMON_OK=0
        DAEMON_EXITED=1
        echo "daemon exited during boost check at attempt=$_attempt; abort test" >> "$LOG"
        break
    fi
    read_temp_max || true
    T_MC=$OUT_TMC
    BOOST_TEMP_C=$(( T_MC / 1000 ))
    snapshot_boost_strings
    if boost_effective; then
        BOOST_OK=1
        BOOST_REASON="ok"
        break
    fi
    if [ "$INTERRUPTED" = 1 ] || [ -e "$DIR/remove" ] || [ -e "$DIR/disable" ]; then
        INTERRUPTED=1
        PRE_INTERRUPT=1
        break
    fi
    uptime_ms
    now=$OUT_MS
    ms_diff "$now" "$_BOOST_START_MS"
    [ "$OUT_D" -ge "$BOOST_BUDGET_MS" ] && break
done
if [ "$INTERRUPTED" = 1 ]; then PRE_INTERRUPT=1; fi
if all_powersave; then GOVERNOR_LOCKED=1; fi
if [ "$BOOST_OK" = 1 ]; then
    echo "test boost check: effective max reaches >${BOOST_LOW_PCT}% for all clusters" >> "$LOG"
else
    read_temp_max
    _t_after=$OUT_TMC
    T_MC=$_t_after
    BOOST_TEMP_C=$(( T_MC / 1000 ))
    _wall_mc=$(( WALL_C * 1000 ))
    if [ "$DAEMON_EXITED" = 1 ]; then
        # 提速检查因守护退出而中止：不是系统锁频，不能降测试墙或污染原因。
        BOOST_REASON="system_limit"
        echo "test boost check aborted: daemon exited; skip test wall fallback" >> "$LOG"
    elif [ "$T_MC" -ge "$_wall_mc" ]; then
        BOOST_REASON="test_wall"
        echo "test boost check: temperature >= test wall; max lowering is test wall control" >> "$LOG"
    elif all_powersave; then
        GOVERNOR_LOCKED=1
        BOOST_REASON="governor_locked"
        echo "test boost check: all CPU governors are powersave; skip TEST WALL fallback" >> "$LOG"
    else
        BOOST_REASON="system_limit"
        if [ "$ORIGINAL_WALL_C" -gt 70 ]; then
            WALL_REDUCED=1
            WALL_REDUCED_REASON="system_limit_repeated_writeback"
            printf '70\n' > "$TEST_WALL_FILE.tmp.$$" 2>/dev/null && \
                mv -f "$TEST_WALL_FILE.tmp.$$" "$TEST_WALL_FILE" 2>/dev/null
            rm -f "$TEST_WALL_FILE.tmp.$$" 2>/dev/null
            : > "$DIR/wake" 2>/dev/null
            WALL_C=70
            WALL_MC=$(( WALL_C * 1000 ))
            echo "test boost check: repeated writeback stayed below hardware max; TEST WALL lowered to 70C" >> "$LOG"
            sleep 0.4
        else
            WALL_REDUCED_REASON="system_limit_original_wall_70"
            echo "test boost check: system limited; user wall already 70C" >> "$LOG"
        fi
    fi
fi

echo "test started: original_wall=$ORIGINAL_WALL_C wall=$WALL_C controller=test_wall mode=independent pid_active=0 start=${START_C}C boost_ok=$BOOST_OK boost_reason=$BOOST_REASON wall_reduced=$WALL_REDUCED" >> "$LOG"

if [ "$PRE_INTERRUPT" = 0 ] && [ "$DAEMON_EXITED" = 0 ]; then
    PHASE="heating"
    T_START=0
    uptime_ms
    T_START=$OUT_MS
    LAST_STATUS_MS=-1000
    ELAPSED_MS=0
    write_status

    # 启动满载负载
    _cores=""
    if [ -n "${TW_TEST_CORES:-}" ]; then
        tw_parse_uint "$TW_TEST_CORES" && _cores=$OUT_NUM
    fi
    if [ -z "$_cores" ]; then
        _cores=$(nproc 2>/dev/null)
        is_uint "$_cores" || _cores=8
    fi
    [ "$_cores" -lt 1 ] && _cores=1
    [ "$_cores" -gt 16 ] && _cores=16
    CORES=$_cores
    : > "$LOADPIDS" 2>/dev/null
    _i=0
    while [ "$_i" -lt "$CORES" ]; do
        if command -v nice >/dev/null 2>&1; then
            nice -n 19 sh -c 'while :; do :; done' "$LOAD_MARK" &
        else
            sh -c 'while :; do :; done' "$LOAD_MARK" &
        fi
        echo $! >> "$LOADPIDS"
        _i=$(( _i + 1 ))
    done
    if [ ! -s "$LOADPIDS" ]; then
        early_error "无法启动烤机负载进程" "请重启设备后再试；把本报告发给开发者。"
    fi
    LOAD_ON=1
    ELAPSED_MS=0
    read_cluster_snapshot >/dev/null 2>&1
    update_kernel_trip
    append_sample

    while :; do
        uptime_ms
        NOW=$OUT_MS
        ms_diff "$NOW" "$T_START"
        ELAPSED_MS=$OUT_D

        read_cfg
        if [ "$WALL_REDUCED" = 1 ]; then WALL_C=70; fi
        WALL_MC=$(( WALL_C * 1000 ))

        if ! read_temp_max; then
            READ_FAIL=1
            stop_load
            STOPPED=1
            STOP_MS=$NOW
            PHASE="done"
            break
        fi
        T_MC=$OUT_TMC
        FINAL_C=$(( T_MC / 1000 ))
        if [ "$T_MC" -gt "$PEAK_MC" ]; then
            PEAK_MC=$T_MC
            PEAK_C=$(( PEAK_MC / 1000 ))
        fi

        _ok=0
        if read_cluster_snapshot; then _ok=1; fi
        # 内核 trip 是静态值，2 秒刷新一次，避免每个 100ms 采样都扫描全部 trip 文件。
        if [ "$TRIP_C" = 0 ] || [ $(( ELAPSED_MS - LAST_TRIP_MS )) -ge 2000 ]; then
            update_kernel_trip
            LAST_TRIP_MS=$ELAPSED_MS
        fi
        if [ $(( ELAPSED_MS - LAST_SAMPLE_MS )) -ge "$SAMPLE_EVERY_MS" ]; then
            append_sample
        fi

        # 守护进程运行中检查（每 ~500ms）：中途退出是阻断失败，停止负载并保留原
        # reason 追加说明（最终 daemon=0、verdict=fail，不覆盖中断/取消语义）。
        if [ $(( ELAPSED_MS - LAST_DAEMON_CHECK_MS )) -ge "$DAEMON_CHECK_EVERY_MS" ]; then
            LAST_DAEMON_CHECK_MS=$ELAPSED_MS
            if ! daemon_same; then
                DAEMON_OK=0
                DAEMON_EXITED=1
                stop_load
                STOPPED=1
                STOP_MS=$NOW
                COMPLETE=0
                PHASE="done"
                echo "daemon exited during test at elapsed=$ELAPSED_MS; stopping load and preserving partial result" >> "$LOG"
                break
            fi
        fi

        if [ "$CROSSED" = 0 ] && [ "$T_MC" -ge "$WALL_MC" ]; then
            CROSSED=1
            CROSS_MS=$NOW
            PHASE="holding"
            echo "wall crossed at elapsed=$ELAPSED_MS peak=$PEAK_C" >> "$LOG"
        fi

        if [ "$CROSSED" = 1 ] && [ "$CONTROL_MS" -lt 0 ] && [ "$STOPPED" = 0 ] && [ "$_ok" = 1 ]; then
            if [ "$ALL_MIN" = 1 ]; then
                ms_diff "$NOW" "$CROSS_MS"
                CONTROL_MS=$OUT_D
                echo "control applied at ${CONTROL_MS}ms after crossing" >> "$LOG"
            fi
        fi

        if [ "$STOPPED" = 0 ] && [ "$CROSSED" = 1 ] && [ "$RECOVER_MS" -lt 0 ] && [ "$T_MC" -lt "$WALL_MC" ]; then
            ms_diff "$NOW" "$CROSS_MS"
            RECOVER_MS=$OUT_D
            echo "recovered under load at ${RECOVER_MS}ms after crossing" >> "$LOG"
        fi

        # 控制之后、温度回到墙下时，观察频率是否从最低上限释放。
        if [ "$CROSSED" = 1 ] && [ "$CONTROL_MS" -ge 0 ] && [ "$T_MC" -lt "$WALL_MC" ] &&
           [ "$FREQ_RELEASE_MS" -lt 0 ] && [ "$_ok" = 1 ] && [ "$ALL_MIN" = 0 ]; then
            ms_diff "$NOW" "$CROSS_MS"
            FREQ_RELEASE_MS=$OUT_D
            echo "frequency released at ${FREQ_RELEASE_MS}ms after crossing" >> "$LOG"
        fi

        if [ "$CROSSED" = 1 ] && [ "$CONTROL_MS" -ge 0 ]; then
            _tc=$(( T_MC / 1000 ))
            if [ "$_tc" -gt "$POST_CONTROL_MAX_C" ]; then POST_CONTROL_MAX_C=$_tc; fi
            if [ "$T_MC" -ge "$WALL_MC" ]; then
                OVER_WALL_AFTER_CONTROL=$(( OVER_WALL_AFTER_CONTROL + 1 ))
            fi
        fi

        ms_diff "$NOW" "$LAST_STATUS_MS"
        if [ "$OUT_D" -ge "$STATUS_EVERY_MS" ]; then
            write_status
            LAST_STATUS_MS=$NOW
        fi

        if [ "$INTERRUPTED" = 1 ] || [ -e "$DIR/remove" ] || [ -e "$DIR/disable" ]; then
            INTERRUPTED=1
            stop_load
            STOPPED=1
            STOP_MS=$NOW
            PHASE="done"
            echo "test interrupted/ module removed at elapsed=$ELAPSED_MS; preserving partial result" >> "$LOG"
            break
        fi

        if [ "$ELAPSED_MS" -ge "$TEST_MS" ]; then
            stop_load
            STOPPED=1
            STOP_MS=$NOW
            PHASE="done"
            echo "fixed test window finished at ${ELAPSED_MS}ms" >> "$LOG"
            break
        fi

        sleep "$SAMPLE_SLEEP"
    done
elif [ "$DAEMON_EXITED" = 1 ]; then
    # 提速检查阶段守护退出：无法继续测试，保留已有数据。
    COMPLETE=0
    PHASE="done"
    STOPPED=1
else
    # 在准备阶段被停止：把已有初始值写进结果。
    ELAPSED_MS=0
    STOPPED=1
    COMPLETE=0
    INTERRUPTED=1
    PHASE="done"
fi

# 结束：清理负载并按情况生成诊断
stop_load
# 结尾只在从未发现过守护退出时重新探测；若运行中已判定退出（看门狗可能
# 很快又拉起一个新守护），不得用当前 pid 覆盖已记录的失败。
if [ "$DAEMON_EXITED" = 0 ] && ! daemon_same; then
    if [ "$DAEMON_OK" = 1 ]; then
        DAEMON_OK=0
        DAEMON_EXITED=1
        echo "daemon no longer running at test end" >> "$LOG"
    fi
fi

# 停载后温度回墙测量（有界 ≤3s、200ms 采样；只读，不影响主窗口与取消路径）
if [ "$DAEMON_EXITED" = 0 ] && [ "$PRE_INTERRUPT" = 0 ] && [ "$INTERRUPTED" = 0 ]; then
    measure_recover_after_stop
fi

if [ "$READ_FAIL" = 1 ]; then
    VERDICT="error"
    REASON="测试过程中读取 CPU 温度失败"
    ADVICE="请检查热区/重启后再试；把本报告和 WebUI 诊断数据发给开发者。"
elif [ "$INTERRUPTED" = 1 ]; then
    COMPLETE=0
    INTERRUPTED=1
    if [ "$SAMPLE_COUNT" -gt 0 ] || [ "$ELAPSED_MS" -gt 0 ]; then
        VERDICT="incomplete"
        REASON="测试被中断，已保留 ${ELAPSED_MS}ms、${SAMPLE_COUNT} 个采样"
        if [ "$CONTROL_MS" -ge 0 ]; then REASON="$REASON；控制响应 ${CONTROL_MS}ms"; fi
        if [ "$RECOVER_MS" -ge 0 ]; then REASON="$REASON；带载回墙 ${RECOVER_MS}ms"; fi
        if [ "$FREQ_RELEASE_MS" -ge 0 ]; then REASON="$REASON；频率释放 ${FREQ_RELEASE_MS}ms"; fi
        ADVICE="重新测试并等待完整 15 秒，结果更可靠。"
    else
        VERDICT="cancelled"
        REASON="测试在准备阶段被停止"
        ADVICE="如需验证请重新开始测试。"
    fi
elif [ "$CROSSED" = 1 ]; then
    if [ "$CONTROL_MS" -ge 0 ] && [ "$CONTROL_MS" -le 500 ]; then
        if [ "$RECOVER_MS" -ge 0 ] && [ "$RECOVER_MS" -le 500 ]; then
            if [ "$FREQ_RELEASE_MS" -lt 0 ]; then
                VERDICT="warn"
                REASON="温度在 ${RECOVER_MS}ms 回墙，但频率未从最低上限释放"
                ADVICE="温度控制生效；若长期停在最低频，可能是系统 cooling/QoS 仍压低上限。请查看诊断并等待下一次采样。"
            elif [ "$FINAL_C" -ge "$WALL_C" ]; then
                VERDICT="warn"
                REASON="控制 ${CONTROL_MS}ms、回墙 ${RECOVER_MS}ms 生效，但 15 秒结束时温度 ${FINAL_C}℃ 仍不低于墙"
                ADVICE="温度已进入控制，但带载稳态仍贴着墙；可降低墙值或改善散热后重测。"
            else
                VERDICT="pass"
                REASON="15 秒固定测试：越墙后 ${CONTROL_MS}ms 内把有效 max 压到最低，带载 ${RECOVER_MS}ms 回墙，${FREQ_RELEASE_MS}ms 后频率释放"
                ADVICE="温控墙、降频响应和恢复在 15 秒观察窗口内均通过。"
            fi
        elif [ "$RECOVER_MS" -ge 0 ]; then
            VERDICT="warn"
            REASON="控制 ${CONTROL_MS}ms 内生效，但带载回墙用了 ${RECOVER_MS}ms"
            ADVICE="降频/墙本身生效；回墙超过 500ms 是散热、负载和热惯性的物理限制，可降低墙值或改善散热后重测。"
        else
            VERDICT="warn"
            REASON="控制 ${CONTROL_MS}ms 内生效，但 15 秒内仍未回墙"
            ADVICE="控制生效；请检查散热、环境温度和墙值；可把本报告发给开发者。"
        fi
    else
        VERDICT="fail"
        REASON="越墙后 500ms 内未把有效 max 压到最低（control_ms=${CONTROL_MS}）"
        ADVICE="温控墙可能未生效：检查守护/权限/温控墙是否被关闭；把本报告和 WebUI 诊断数据发给开发者；可临时切回旧版线性算法对比。"
    fi
else
    if [ "$GOVERNOR_LOCKED" = 1 ]; then
        VERDICT="inconclusive"
        REASON="CPU governor 被外部锁定为 powersave，无法验证温度墙响应"
        ADVICE="请检查 uperf/Scene 是否处于 powersave 模式或系统省电模式；可在 WebUI 摘要卡片尝试恢复 governor。本模块没有修改 governor，也没有把测试墙降到 70℃。"
    elif [ "$PEAK_C" -ge $(( WALL_C - 5 )) ]; then
        VERDICT="pass"
        REASON="15 秒满载峰值 ${PEAK_C}℃，未触及墙 ${WALL_C}℃；温度被控制在墙下"
        ADVICE="控制把温度压在墙内，未发生越墙。"
    else
        VERDICT="inconclusive"
        REASON="15 秒满载峰值仅 ${PEAK_C}℃，距墙 ${WALL_C}℃ 较远，无法验证越墙响应"
        ADVICE="负载不足以把温度推到墙附近；可降低墙值或改善散热后重测。"
    fi
fi

# 守护退出：阻断失败（不覆盖 incomplete/cancelled），保留并追加原 reason。
if [ "$DAEMON_OK" = 0 ] && [ "$VERDICT" != "incomplete" ] && [ "$VERDICT" != "cancelled" ]; then
    VERDICT="fail"
    if [ -n "$REASON" ]; then
        REASON="测试期间守护进程退出；原结果：$REASON"
    else
        REASON="测试期间守护进程退出"
    fi
    ADVICE="请重启模块/检查 daemon.log；把本报告和 WebUI 诊断数据发给开发者。"
fi

if [ "$WALL_REDUCED" = 1 ]; then
    if [ "$VERDICT" = "pass" ]; then
        VERDICT_SCOPE="reduced_wall_70"
        REASON="降墙后通过：系统锁频使自动提速无效，测试墙临时降到 70℃；${REASON}"
    else
        VERDICT_SCOPE="reduced_wall_70"
        REASON="系统锁频使自动提速无效，测试墙临时降到 70℃；${REASON}"
    fi
fi
if [ -z "$VERDICT_SCOPE" ]; then VERDICT_SCOPE="user_wall"; fi

echo "verdict=$VERDICT reason=$REASON elapsed=$ELAPSED_MS samples=$SAMPLE_COUNT" >> "$LOG"
write_result
exit 0
