#!/system/bin/sh
# 用户态安卓温控墙 daemon v0.7.1-alpha
#
# 设计要点：
# - 不再写死 cpu0/cpu6。按内核实际 cpufreq policy 发现 1..4 个集群，
#   写每个集群自己的 scaling_max_freq 请求；系统冷却/QoS 请求仍由内核取最小值。
# - 温控墙关闭是独立状态（wall_off 文件）：只释放本模块的 max 请求，停止控制，
#   不阻止系统自身温控。与“高性能模式”（boost：请求各集群最高频率、墙仍生效）分离。
# - 近墙时约 200ms 采样（FAST_SLEEP）；温控主循环避免每次读 config、频率表与 fork。
# - CPU 温度只扫描 CPU 结温区；没有 CPU 专区时才回退到 cpuss/soc 并在状态中标注。
#
# 写入 scaling_max_freq 只是本进程的一个 max QoS 请求，不会关闭系统 cooling、
# msm_performance 或安全墙。

PATH=/system/bin:/system/xbin:/vendor/bin:/odm/bin:$PATH
export PATH

case "$0" in
  /*) MODDIR=${0%/*} ;;
  */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) || MODDIR=$(pwd) ;;
  *) MODDIR=$(pwd) ;;
esac
DIR="$MODDIR"
SYS=${TW_SYS:-/sys}
CFG="$DIR/config"
CEIL_FILE="$DIR/ceilings"
STATE="$DIR/state.json"
PIDFILE="$DIR/daemon.pid"
LOCKFILE="$DIR/.daemon.lock"
LOG="$DIR/daemon.log"
ALGO_FILE="$DIR/algo"
BOOST_FILE="$DIR/boost"
LEGACY_UNLOCK_FILE="$DIR/unlock"
WALL_OFF_FILE="$DIR/wall_off"
ZONES_FILE="$DIR/zones.list"
ZONE_KIND_FILE="$DIR/zones.kind"
WAKE_FILE="$DIR/wake"
TEST_BOOST_FILE="$DIR/test_boost"
TEST_WALL_FILE="$DIR/test_wall"
TEST_PID="$DIR/test.pid"
DAEMON_EXIT_FILE="$DIR/daemon_exit"

. "$DIR/thermal_lib.sh"

MIN_WALL=70
MAX_WALL=105
MIN_INTERVAL=1
MAX_INTERVAL=10
DEFAULT_MARGIN_C=1
DEFAULT_STRENGTH=35
DEFAULT_TIME_MS=250
DEFAULT_KP=180
DEFAULT_KI=25
DEFAULT_KD=150
DEFAULT_INTERVAL_MS=1000
MIN_INTERVAL_MS=50
MAX_INTERVAL_MS=2000
REASSERT_SEC=30
TIME_PERIOD_MS=2000000000
FAST_BAND_C=8
FAST_SLEEP=0.2
FAST_HOLD_MS=1500
CFG_RELOAD_MS=2000
HARD_HYST_MC=500
GOV_TRY_INTERVAL_MS=60000
GOV_ATTEMPT_LIMIT=3
WRITE_BACKOFF_SEC=10
BOOST_REASSERT_MS=5000

WALL_C=95
RELEASE_C=85
INTERVAL=1
INTERVAL_MS=$DEFAULT_INTERVAL_MS
MARGIN_C=$DEFAULT_MARGIN_C
STRENGTH=$DEFAULT_STRENGTH
TIME_MS=$DEFAULT_TIME_MS
KP=$DEFAULT_KP
KI=$DEFAULT_KI
KD=$DEFAULT_KD
ALGO="pid"
BOOST=0
WALL_OFF=0
CFG_LAST_MS=-1000000
FORCE_CFG=0
TEST_BOOST=0
TEST_MODE=0
TEST_WALL=0
RUN_WALL=95
RUN_RELEASE=85

REQ0=0
REQ1=0
REQ2=0
REQ3=0
REQ_TS0=0
REQ_TS1=0
REQ_TS2=0
REQ_TS3=0

PREV_STATE=""
PREV_STATE_SIG=""
STATE_DIRTY=0
STATE_TS=-1000
EVT_LAST_S=-1000
CUR_SEC=0
LOG_CHECK_TS=0
T0_MS=0
PREV_ABS_MS=0
ALGO_PREV=""
CTRL_SIG_PREV=""
BIAS=500
SLOPE_F=0
T_FILT_MC=""
T_FILT_MS=0
APPLIED_PM=""
FAST_UNTIL=0
OFF_DONE=0
HARD_LATCH=0
AUTO_GOV=1
GOV_LAST_TRY_MS=-100000
GOV_ATTEMPTS=0
WRITE_BACKOFF_UNTIL=0
BOOST_LAST_REASSERT_MS=-100000

log_now() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$LOG" 2>/dev/null
}

# 同类事件 30 秒最多一条。使用主循环秒数，避免每次判定都 fork date。
log_event() {
    local _es=${CUR_SEC:-0}
    if [ "$EVT_LAST_S" -lt 0 ] || [ $(( _es - EVT_LAST_S )) -ge 30 ]; then
        EVT_LAST_S=$_es
        log_now "$*"
    fi
}

is_uint() {
    tw_is_uint "$1"
}

norm_num() {
    OUT_NUM=$1
    while :; do
        _nn=${OUT_NUM#0}
        [ "$_nn" = "$OUT_NUM" ] && break
        OUT_NUM=$_nn
    done
    [ -z "$OUT_NUM" ] && OUT_NUM=0
}

# /proc/uptime 毫秒（内置 read，不 fork）。Android mksh 为 32 位算术，
# 先对秒取模，避免长 uptime 溢出；调用方在回绕时重置相对计时。
uptime_ms() {
    local up sec frac
    IFS=' ' read -r up _ < /proc/uptime 2>/dev/null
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
    norm_num "$sec"; sec=$OUT_NUM
    norm_num "$frac"; frac=$OUT_NUM
    sec=$(( sec % 2000000 ))
    OUT_MS=$(( sec * 1000 + frac * 10 ))
}

load_cfg() {
    local w=95 r=85 i=1 m=$DEFAULT_MARGIN_C k v ms="" s=$DEFAULT_STRENGTH
    local tm=$DEFAULT_TIME_MS kp=$DEFAULT_KP ki=$DEFAULT_KI kd=$DEFAULT_KD
    if [ -f "$CFG" ]; then
        # 最后一行可能没有换行；纯数字且范围安全的配置值才采用。
        while IFS='=' read -r k v || [ -n "$k" ]; do
            case "$k" in
                WALL_C)      tw_parse_uint "$v" && w=$OUT_NUM ;;
                RELEASE_C)   tw_parse_uint "$v" && r=$OUT_NUM ;;
                INTERVAL)    tw_parse_uint "$v" && i=$OUT_NUM ;;
                INTERVAL_MS) tw_parse_uint "$v" && ms=$OUT_NUM ;;
                MARGIN_C)    tw_parse_uint "$v" && m=$OUT_NUM ;;
                STRENGTH)    tw_parse_uint "$v" && s=$OUT_NUM ;;
                TIME_MS)     tw_parse_uint "$v" && tm=$OUT_NUM ;;
                KP)          tw_parse_uint "$v" && kp=$OUT_NUM ;;
                KI)          tw_parse_uint "$v" && ki=$OUT_NUM ;;
                KD)          tw_parse_uint "$v" && kd=$OUT_NUM ;;
            esac
        done < "$CFG"
    fi
    [ "$w" -lt "$MIN_WALL" ] && w=$MIN_WALL
    [ "$w" -gt "$MAX_WALL" ] && w=$MAX_WALL
    [ "$r" -lt 40 ] && r=40
    if [ "$r" -ge "$w" ]; then
        r=$(( w - 10 ))
        [ "$r" -lt 40 ] && r=40
    fi
    [ "$i" -lt "$MIN_INTERVAL" ] && i=$MIN_INTERVAL
    [ "$i" -gt "$MAX_INTERVAL" ] && i=$MAX_INTERVAL
    if [ -z "$ms" ]; then
        ms=$(( i * 1000 ))
    fi
    [ "$ms" -lt "$MIN_INTERVAL_MS" ] && ms=$MIN_INTERVAL_MS
    [ "$ms" -gt "$MAX_INTERVAL_MS" ] && ms=$MAX_INTERVAL_MS
    [ "$m" -lt 1 ] && m=1
    [ "$m" -gt 10 ] && m=10
    [ "$s" -lt 0 ] && s=0
    [ "$s" -gt 100 ] && s=100
    [ "$tm" -lt 0 ] && tm=0
    [ "$tm" -gt 2000 ] && tm=2000
    [ "$kp" -lt 0 ] && kp=0
    [ "$kp" -gt 300 ] && kp=300
    [ "$ki" -lt 0 ] && ki=0
    [ "$ki" -gt 200 ] && ki=200
    [ "$kd" -lt 0 ] && kd=0
    [ "$kd" -gt 200 ] && kd=200
    WALL_C=$w
    RELEASE_C=$r
    INTERVAL=$(( (ms + 999) / 1000 ))
    [ "$INTERVAL" -lt 1 ] && INTERVAL=1
    INTERVAL_MS=$ms
    MARGIN_C=$m
    STRENGTH=$s
    TIME_MS=$tm
    KP=$kp
    KI=$ki
    KD=$kd
}

base_sleep() {
    local remaining=$INTERVAL_MS chunk sec frac
    while [ "$remaining" -gt 0 ]; do
        if [ -e "$WAKE_FILE" ]; then
            rm -f "$WAKE_FILE" 2>/dev/null
            FORCE_CFG=1
            return 0
        fi
        chunk=1000
        [ "$remaining" -lt "$chunk" ] && chunk=$remaining
        sec=$(( chunk / 1000 ))
        frac=$(( chunk % 1000 ))
        case "$frac" in
            [0-9]) frac="00$frac" ;;
            [0-9][0-9]) frac="0$frac" ;;
        esac
        sleep "$sec.$frac"
        remaining=$(( remaining - chunk ))
    done
}

read_algo() {
    local a=""
    if [ -f "$ALGO_FILE" ]; then
        IFS= read -r a < "$ALGO_FILE" 2>/dev/null
    fi
    case "$a" in
        pid|legacy) OUT_ALGO=$a ;;
        *) OUT_ALGO=pid ;;
    esac
}

# 标记文件每轮检查，保证顶部开关/性能模式能立即生效（最多一个慢轮询间隔）。
read_markers() {
    AUTO_GOV=1
    [ -e "$DIR/no_auto_gov" ] && AUTO_GOV=0
    BOOST=0
    if [ -e "$BOOST_FILE" ] || [ -e "$LEGACY_UNLOCK_FILE" ]; then BOOST=1; fi
    WALL_OFF=0
    if [ -e "$WALL_OFF_FILE" ]; then WALL_OFF=1; fi
    # 温控墙关闭期间高性能模式无效（二者互斥，正常路径由 ctl 清除标记；
    # 这里再兜底，避免历史/外部写回的 boost 标记在关闭期间被当作有效状态）。
    if [ "$WALL_OFF" = 1 ]; then BOOST=0; fi
    TEST_BOOST=0
    TEST_MODE=0
    if [ -e "$TEST_BOOST_FILE" ]; then
        TEST_BOOST=1
        local _tm=""
        IFS= read -r _tm < "$TEST_BOOST_FILE" 2>/dev/null
        [ "$_tm" = "independent" ] && TEST_MODE=1
    fi
    TEST_WALL=0
    if [ -e "$TEST_WALL_FILE" ]; then
        local _tw=""
        IFS= read -r _tw < "$TEST_WALL_FILE" 2>/dev/null
        if is_uint "$_tw"; then
            norm_num "$_tw"; _tw=$OUT_NUM
            if [ "$_tw" -ge "$MIN_WALL" ] && [ "$_tw" -le "$MAX_WALL" ]; then TEST_WALL=$_tw; fi
        fi
    fi
    # 测试进程被强杀时，下一次循环清理测试专用的临时提速/降墙，避免长期持续。
    if [ "$TEST_BOOST" = 1 ] || [ "$TEST_WALL" -gt 0 ]; then
        local _tp=""
        [ -f "$TEST_PID" ] && IFS= read -r _tp < "$TEST_PID" 2>/dev/null
        if ! is_uint "$_tp" || ! kill -0 "$_tp" 2>/dev/null || \
           ! grep -aq -- "thermal_test.sh" "/proc/$_tp/cmdline" 2>/dev/null; then
            rm -f "$TEST_BOOST_FILE" "$TEST_WALL_FILE" 2>/dev/null
            TEST_BOOST=0
            TEST_MODE=0
            TEST_WALL=0
            log_now "stale test markers cleared (test process not running)"
        fi
    fi
}

# 控制律：
# - 目标 = 墙值 - margin；不再使用满频阈值或固定基准曲线。
# - 硬墙（原始温度 >= 墙）立即输出 0 并锁存，直到原始温度降到墙下 0.5℃；
#   进入锁存时把正积分乘 7/8 回退，避免解冻后立刻再次冲墙。
# - 墙下：P 在目标附近纠偏，D 用滤波后的温度斜率提前降频，I 学习可持续
#   频率偏差；温度低于目标 0.3℃ 以上时清除负积分，避免负载下降后回频慢。
# 所有乘法限制在 32 位 mksh 的安全范围（归一化输出 0..1000）。
pid_step() {
    local raw_mc=$1 now_ms=$2 wall_c=$3 margin_c=$4
    local wall_mc target_mc t dt raw
    local err pterm dterm u raw_out scale
    local newf slope_raw

    wall_mc=$(( wall_c * 1000 ))
    target_mc=$(( (wall_c - margin_c) * 1000 ))
    raw=$raw_mc

    if [ -z "$T_FILT_MC" ]; then
        T_FILT_MC=$raw
        T_FILT_MS=$now_ms
        SLOPE_F=0
        dt=0
    else
        dt=$(( now_ms - T_FILT_MS ))
        if [ "$dt" -lt 0 ]; then dt=$(( dt + TIME_PERIOD_MS )); fi
        [ "$dt" -lt 50 ] && dt=50
        [ "$dt" -gt 5000 ] && dt=5000
        # 快速跟随：上升更积极，下降保留少量平滑但不再拖慢回升
        if [ "$raw" -gt "$T_FILT_MC" ]; then
            newf=$(( T_FILT_MC + (raw - T_FILT_MC) * 3 / 5 ))
        else
            newf=$(( T_FILT_MC + (raw - T_FILT_MC) * 7 / 20 ))
        fi
        slope_raw=$(( (newf - T_FILT_MC) * 1000 / dt ))
        SLOPE_F=$(( SLOPE_F + (slope_raw - SLOPE_F) / 2 ))
        [ "$SLOPE_F" -gt 100000 ] && SLOPE_F=100000
        [ "$SLOPE_F" -lt -100000 ] && SLOPE_F=-100000
        T_FILT_MC=$newf
        T_FILT_MS=$now_ms
    fi
    t=$T_FILT_MC

    # 硬墙保护：越墙立即输出 0，并在墙下 0.5℃ 才释放，避免墙边反复升降频。
    if [ "$raw" -ge "$wall_mc" ]; then
        if [ "$HARD_LATCH" = 0 ]; then
            if [ "$BIAS" -gt 0 ]; then BIAS=$(( BIAS * 7 / 8 )); fi
            HARD_LATCH=1
        fi
    elif [ "$HARD_LATCH" = 1 ]; then
        if [ "$raw" -le $(( wall_mc - HARD_HYST_MC )) ]; then HARD_LATCH=0; fi
    fi
    if [ "$HARD_LATCH" = 1 ]; then
        [ "$BIAS" -gt 1000 ] && BIAS=1000
        [ "$BIAS" -lt -300 ] && BIAS=-300
        APPLIED_PM=0
        OUT_PM=0
        return 0
    fi

    err=$(( target_mc - t ))
    # 已低于目标 0.3℃ 以上：丢弃上一次过热留下的负积分，负载下降后回频更快。
    if [ "$err" -gt 300 ] && [ "$BIAS" -lt 0 ]; then BIAS=0; fi
    pterm=$(( err * KP / 1000 ))
    [ "$pterm" -gt 600 ] && pterm=600
    [ "$pterm" -lt -600 ] && pterm=-600
    dterm=$(( -(SLOPE_F * KD / 1000) ))
    [ "$dterm" -gt 600 ] && dterm=600
    [ "$dterm" -lt -600 ] && dterm=-600
    # 降频强度缩放 P/D 增益（50 为 1 倍，35 约 0.85 倍）
    scale=$(( 50 + STRENGTH ))
    pterm=$(( pterm * scale / 100 ))
    dterm=$(( dterm * scale / 100 ))
    raw_out=$(( BIAS + pterm + dterm ))
    u=$raw_out
    [ "$u" -gt 1000 ] && u=1000
    [ "$u" -lt 0 ] && u=0

    # 条件积分（抗饱和）：输出到顶不再加正积分，输出到底不再加负积分。
    if [ "$err" -gt 0 ]; then
        if [ "$raw_out" -lt 1000 ]; then
            BIAS=$(( BIAS + (KI * err / 1000) * dt / 1000 ))
        fi
    elif [ "$err" -lt 0 ]; then
        if [ "$raw_out" -gt 0 ]; then
            BIAS=$(( BIAS + (KI * err / 1000) * dt * 65 / 100000 ))
        fi
    fi
    [ "$BIAS" -gt 1000 ] && BIAS=1000
    [ "$BIAS" -lt -300 ] && BIAS=-300

    if [ "$TIME_MS" -gt 0 ] && [ -n "$APPLIED_PM" ] && [ "$dt" -gt 0 ]; then
        u=$(( (APPLIED_PM * TIME_MS + u * dt) / (TIME_MS + dt) ))
        [ "$u" -gt 1000 ] && u=1000
        [ "$u" -lt 0 ] && u=0
    fi
    APPLIED_PM=$u
    OUT_PM=$u
}

# 旧版线性（保留供对比/回退）
calc_freq() {
    local t=$1 ceil=$2 min=$3 wall=$4 rel=$5
    if [ "$wall" -le "$rel" ] || [ "$t" -le "$rel" ]; then
        OUT_FREQ=$ceil
    elif [ "$t" -ge "$wall" ]; then
        OUT_FREQ=$min
    else
        _ratio=$(( (wall - t) * 100 / (wall - rel) ))
        OUT_FREQ=$(( min + (ceil - min) * _ratio / 100 ))
    fi
}

resolve_freq() {
    local v=$1 tbl=$2 mn=$3 best=0 f
    for f in $tbl; do
        is_uint "$f" || continue
        if [ "$f" -le "$v" ] && [ "$f" -gt "$best" ]; then
            best=$f
        fi
    done
    if [ "$best" -eq 0 ]; then best=$v; fi
    if [ "$best" -lt "$mn" ]; then best=$mn; fi
    OUT_F=$best
}

# 维护本进程自己的 max 请求。lastreq/lastts 只记录本进程写过的值。
apply_cluster() {
    local node=$1 target=$2 lastreq=$3 lastts=$4 now=$5
    local cur mn write new

    OUT_REQ=$lastreq
    OUT_TS=$lastts
    if [ ! -e "$node/scaling_max_freq" ]; then return 0; fi

    cur=""
    IFS= read -r cur < "$node/scaling_max_freq" 2>/dev/null
    if ! is_uint "$cur"; then
        log_event "${node%/cpufreq} scaling_max_freq 读取失败，跳过本轮"
        return 0
    fi
    mn=""
    IFS= read -r mn < "$node/scaling_min_freq" 2>/dev/null

    write=0
    if [ "$lastreq" != "$target" ]; then
        write=1
    elif [ "$cur" -gt "$target" ]; then
        if ! is_uint "$mn" || [ "$cur" != "$mn" ]; then write=1; fi
    elif [ "$cur" -lt "$target" ]; then
        if [ "$TEST_BOOST" = 1 ] || [ $(( now - lastts )) -ge "$REASSERT_SEC" ]; then write=1; fi
    fi
    # 高性能模式开启时，每 5 秒强制覆盖一次硬件最高上限请求；只在 cur 低于最高值时写，
    # 避免与系统 cooling 的更低值死循环，但能重新提交本模块的 min/max 请求。
    if [ "$BOOST" = 1 ] && [ "$WALL_OFF" = 0 ] && [ "$TEST_BOOST" = 0 ]; then
        if [ $(( now * 1000 - BOOST_LAST_REASSERT_MS )) -ge "$BOOST_REASSERT_MS" ]; then
            if [ "$cur" -le "$target" ]; then write=1; fi
            BOOST_LAST_REASSERT_MS=$(( now * 1000 ))
        fi
    fi

    if [ "$write" = 1 ]; then
        # 写入失败后退避，避免权限/SELinux 长期拒绝时每轮都重试并刷爆日志。
        if [ "$now" -lt "$WRITE_BACKOFF_UNTIL" ]; then
            OUT_REQ=$lastreq
            OUT_TS=$lastts
            return 0
        fi
        # mksh 的 shell 重定向错误不会被子 shell 内命令的 2>/dev/null 抑制，
        # 必须把整条重定向放进子 shell 再重定向该子 shell 的 stderr。
        if ! ( echo "$target" > "$node/scaling_max_freq" ) 2>/dev/null; then
            chmod 644 "$node/scaling_max_freq" 2>/dev/null
            if ! ( echo "$target" > "$node/scaling_max_freq" ) 2>/dev/null; then
                WRITE_BACKOFF_UNTIL=$(( now + WRITE_BACKOFF_SEC ))
                log_event "${node%/cpufreq} 写入 $target 失败：节点不可写（系统权限/SELinux 限制）"
                OUT_REQ=$lastreq
                OUT_TS=$lastts
                return 0
            fi
        fi
        WRITE_BACKOFF_UNTIL=0
        if [ "$BOOST" = 1 ] && [ "$WALL_OFF" = 0 ] && [ "$TEST_BOOST" = 0 ]; then
            BOOST_LAST_REASSERT_MS=$(( now * 1000 ))
        fi
        new=""
        IFS= read -r new < "$node/scaling_max_freq" 2>/dev/null
        lastreq=$target
        lastts=$now
        if ! is_uint "$new"; then
            log_event "${node%/cpufreq} 写入 $target 后读取失败"
        elif [ "$new" != "$target" ]; then
            # 某些 vendor（如小米）在写入后短暂异步回落；立即再读一次，
            # 不在这里 sleep，避免每个集群写一次就拖慢控制循环。
            new=""
            IFS= read -r new < "$node/scaling_max_freq" 2>/dev/null
            if is_uint "$new" && [ "$new" = "$target" ]; then
                log_now "${node%/cpufreq} 请求 $target 后在系统调度窗口内生效"
            else
                log_event "${node%/cpufreq} 请求 $target 后有效上限仍为 ${new:-?}（系统 QoS/min 或厂商调度限制，非写失败）"
            fi
        fi
    fi
    OUT_REQ=$lastreq
    OUT_TS=$lastts
}

release_on_exit() {
    local _i=0 _node _max
    while [ "$_i" -lt "$CL_COUNT" ]; do
        eval "_node=\$CL_NODE_$_i"
        eval "_max=\$CL_MAX_$_i"
        # 即使 CL_MAX 来自不可信的 scaling_max_freq，这也是守护启动前的原值；
        # 退出时写回它可撤销本模块自己的请求（跳过反而会把模块压低的 max 留下）。
        if [ -e "$_node/scaling_max_freq" ] && is_uint "$_max" && [ "$_max" -gt 0 ]; then
            chmod 644 "$_node/scaling_max_freq" 2>/dev/null
            ( echo "$_max" > "$_node/scaling_max_freq" ) 2>/dev/null
        fi
        _i=$(( _i + 1 ))
    done
}

cleanup_pid() {
    local p=""
    # 守护退出（关闭/更新/卸载）时归还本模块自己的 max 请求；即使进程被
    # 直接结束，下一次启动或 uninstall.sh 也会再次清理。
    release_on_exit
    rm -f "$TEST_BOOST_FILE" "$TEST_WALL_FILE" 2>/dev/null
    IFS= read -r p < "$PIDFILE" 2>/dev/null
    if [ "$p" = "$$" ]; then
        # TERM/HUP 的 trap 或 no_cluster 早退已经写过具体原因，EXIT trap
        # 不得再用 "stopped" 覆盖它。
        if [ ! -f "$DAEMON_EXIT_FILE" ]; then
            printf 'stopped\n' > "$DAEMON_EXIT_FILE.tmp" 2>/dev/null && \
                mv -f "$DAEMON_EXIT_FILE.tmp" "$DAEMON_EXIT_FILE" 2>/dev/null
        fi
        rm -f "$PIDFILE" 2>/dev/null
    fi
    # 只删除本进程持有的原子启动锁。
    p=""
    IFS= read -r p < "$LOCKFILE" 2>/dev/null
    if [ "$p" = "$$" ]; then rm -f "$LOCKFILE" 2>/dev/null; fi
}

# 原子启动锁：用 noclobber 创建（O_EXCL 语义），先写 pid 再校验所有权，
# 避免两个守护/两个看门狗同时通过“读取 pid + kill -0”检查。
claim_lock() {
    local _lk=$1 _pat=$2 _old _cur _try=0
    while [ "$_try" -lt 5 ]; do
        if [ -f "$_lk" ]; then
            _old=""
            IFS= read -r _old < "$_lk" 2>/dev/null
            if is_uint "$_old" && [ "$_old" != "$$" ] && kill -0 "$_old" 2>/dev/null && \
               grep -aq -- "$_pat" "/proc/$_old/cmdline" 2>/dev/null; then
                return 1
            fi
            rm -f "$_lk" 2>/dev/null
        fi
        if ( set -C; printf '%s\n' "$$" > "$_lk" ) 2>/dev/null; then
            _cur=""
            IFS= read -r _cur < "$_lk" 2>/dev/null
            [ "$_cur" = "$$" ] && return 0
        fi
        _try=$(( _try + 1 ))
        sleep 0.1
    done
    return 1
}

set_device_info() {
    local soc="" model="" vendor="" brand=""
    if command -v getprop >/dev/null 2>&1; then
        soc=$(getprop ro.soc.model 2>/dev/null)
        model=$(getprop ro.product.vendor.model 2>/dev/null)
        [ -z "$model" ] && model=$(getprop ro.product.model 2>/dev/null)
        vendor=$(getprop ro.product.vendor.manufacturer 2>/dev/null)
        [ -z "$vendor" ] && vendor=$(getprop ro.product.manufacturer 2>/dev/null)
        brand=$(getprop ro.product.brand 2>/dev/null)
    fi
    case "$soc" in *[!A-Za-z0-9_.-]*) soc=unknown ;; esac
    case "$model" in *[!A-Za-z0-9_.-]*) model=unknown ;; esac
    case "$vendor" in *[!A-Za-z0-9_.-]*) vendor=unknown ;; esac
    case "$brand" in *[!A-Za-z0-9_.-]*) brand=unknown ;; esac
    [ -z "$soc" ] && soc=unknown
    [ -z "$model" ] && model=unknown
    [ -z "$vendor" ] && vendor=unknown
    [ -z "$brand" ] && brand=unknown
    printf 'SOC=%s\nMODEL=%s\nVENDOR=%s\nBRAND=%s\n' "$soc" "$model" "$vendor" "$brand" > "$DIR/device.info.tmp" 2>/dev/null && \
        mv -f "$DIR/device.info.tmp" "$DIR/device.info" 2>/dev/null
}

# WebUI 的 status 每 3s 调用一次；把 CPU 区列表缓存下来，避免每次重新读 80+ 个
# thermal_zone 的 type。守护启动/重扫时原子更新。
write_zone_cache() {
    local _f _tmp="$ZONES_FILE.tmp"
    : > "$_tmp" 2>/dev/null || return 0
    for _f in $CPU_ZONES; do
        printf '%s\n' "$_f" >> "$_tmp" 2>/dev/null
    done
    mv -f "$_tmp" "$ZONES_FILE" 2>/dev/null
    printf '%s\n' "${CPU_ZONE_KIND:-none}" > "$ZONE_KIND_FILE.tmp" 2>/dev/null && \
        mv -f "$ZONE_KIND_FILE.tmp" "$ZONE_KIND_FILE" 2>/dev/null
}

mkdir -p "$DIR" 2>/dev/null

# 防止 PID 复用误判
if [ -f "$PIDFILE" ]; then
    _old=""
    IFS= read -r _old < "$PIDFILE" 2>/dev/null
    if is_uint "$_old" && [ "$_old" != "$$" ] && kill -0 "$_old" 2>/dev/null && \
       grep -aq -- "thermal_daemon.sh" "/proc/$_old/cmdline" 2>/dev/null; then
        log_now "another daemon is running (pid $_old), exit"
        exit 0
    fi
fi

if ! claim_lock "$LOCKFILE" "thermal_daemon.sh"; then
    log_now "another daemon is running (lock), exit"
    exit 0
fi

trap 'cleanup_pid' EXIT
trap 'printf "term\\n" > "$DAEMON_EXIT_FILE.tmp" 2>/dev/null; mv -f "$DAEMON_EXIT_FILE.tmp" "$DAEMON_EXIT_FILE" 2>/dev/null; exit 0' TERM INT HUP

echo $$ > "$PIDFILE" 2>/dev/null
set_device_info

# 发现 CPU 集群；不再依赖特定 SoC/簇数量
tw_discover_clusters
tw_validate_clusters
if [ "$CL_COUNT" -eq 0 ]; then
    log_now "ERROR: no usable cpufreq cluster under $SYS; daemon idle"
    printf 'no_cluster\n' > "$DAEMON_EXIT_FILE.tmp" 2>/dev/null && \
        mv -f "$DAEMON_EXIT_FILE.tmp" "$DAEMON_EXIT_FILE" 2>/dev/null
    exit 1
fi

read_algo
ALGO=$OUT_ALGO
load_cfg

if [ ! -f "$CFG" ]; then
    printf 'WALL_C=95\nRELEASE_C=85\nINTERVAL=1\nINTERVAL_MS=1000\nMARGIN_C=%s\nSTRENGTH=%s\nTIME_MS=%s\nKP=%s\nKI=%s\nKD=%s\n' \
        "$DEFAULT_MARGIN_C" "$DEFAULT_STRENGTH" "$DEFAULT_TIME_MS" \
        "$DEFAULT_KP" "$DEFAULT_KI" "$DEFAULT_KD" > "$CFG.tmp" 2>/dev/null && \
        mv -f "$CFG.tmp" "$CFG" 2>/dev/null
fi
if [ ! -f "$CEIL_FILE" ]; then
    tw_write_default_ceilings "$CEIL_FILE"
fi
tw_load_ceilings "$CEIL_FILE"
tw_scan_cpu_zones
write_zone_cache

# 一次性放开本模块需要写的 max 节点，避免热路径反复 fork chmod。
_ci=0
while [ "$_ci" -lt "$CL_COUNT" ]; do
    eval "_node=\$CL_NODE_$_ci"
    [ -e "$_node/scaling_max_freq" ] && chmod 644 "$_node/scaling_max_freq" 2>/dev/null
    _ci=$(( _ci + 1 ))
done

log_now "daemon started (v0.7.1-alpha) pid=$$ sys=$SYS clusters=$CL_COUNT sensors=$(printf '%s' "$CPU_ZONES" | wc -w) kind=$CPU_ZONE_KIND interval_ms=$INTERVAL_MS margin=$MARGIN_C strength=$STRENGTH time_ms=$TIME_MS"
rm -f "$DAEMON_EXIT_FILE" 2>/dev/null

uptime_ms
T0_MS=$OUT_MS
PREV_ABS_MS=$OUT_MS

while :; do
    uptime_ms
    if [ "$OUT_MS" -lt "$PREV_ABS_MS" ]; then
        T0_MS=$OUT_MS
        STATE_TS=-1000
        LOG_CHECK_TS=0
        REQ_TS0=0; REQ_TS1=0; REQ_TS2=0; REQ_TS3=0
        PREV_STATE_SIG=""
        STATE_DIRTY=0
        CTRL_SIG_PREV=""
        T_FILT_MC=""; T_FILT_MS=0; SLOPE_F=0; BIAS=500; APPLIED_PM=""; FAST_UNTIL=0
        log_now "uptime ms wrapped; timers/controller state reset"
    fi
    PREV_ABS_MS=$OUT_MS
    _rel_ms=$(( OUT_MS - T0_MS ))
    _now=$(( _rel_ms / 1000 ))
    CUR_SEC=$_now

    # 标记文件每轮查；配置/算法/上限每 500ms 刷新即可，避免热循环里反复打开 5+ 文件
    read_markers
    if [ ! -d "$DIR" ]; then
        exit 0
    fi
    if [ -e "$DIR/disable" ] || [ -e "$DIR/remove" ]; then
        log_now "module disable/remove marker detected; releasing max and exiting"
        rm -f "$TEST_BOOST_FILE" "$TEST_WALL_FILE" 2>/dev/null
        exit 0
    fi
    # 外部性能模块/省电模式把全部集群锁成 powersave 时，按用户开关做有限次数
    # 自愈。只在 governor 确实全部为 powersave 时动作；不覆盖正常 governor。
    if [ "$AUTO_GOV" = 1 ] && [ "$GOV_ATTEMPTS" -lt "$GOV_ATTEMPT_LIMIT" ] && \
       [ $(( _rel_ms - GOV_LAST_TRY_MS )) -ge "$GOV_TRY_INTERVAL_MS" ]; then
        GOV_LAST_TRY_MS=$_rel_ms
        if tw_all_powersave; then
            if tw_repair_governor; then
                log_now "auto-repaired powersave governor -> $OUT_GOV_NAME (min_restored=$OUT_GOV_MIN max_restored=$OUT_GOV_MAX)"
            else
                log_event "powersave governor detected but repair failed"
            fi
            GOV_ATTEMPTS=$(( GOV_ATTEMPTS + 1 ))
        fi
    fi
    if [ "$CFG_LAST_MS" -lt 0 ] || [ "$FORCE_CFG" = 1 ] || [ $(( _rel_ms - CFG_LAST_MS )) -ge "$CFG_RELOAD_MS" ]; then
        load_cfg
        tw_load_ceilings "$CEIL_FILE"
        read_algo
        ALGO=$OUT_ALGO
        CFG_LAST_MS=$_rel_ms
        FORCE_CFG=0
    fi

    RUN_WALL=$WALL_C
    RUN_RELEASE=$RELEASE_C
    if [ "$TEST_WALL" -gt 0 ]; then
        RUN_WALL=$TEST_WALL
        RUN_RELEASE=$RELEASE_C
        if [ "$RUN_RELEASE" -ge "$RUN_WALL" ]; then
            RUN_RELEASE=$(( RUN_WALL - 10 ))
            [ "$RUN_RELEASE" -lt 40 ] && RUN_RELEASE=40
        fi
    fi
    BOOST_EFF=0
    if [ "$BOOST" = 1 ] || [ "$TEST_BOOST" = 1 ]; then BOOST_EFF=1; fi

    _sig="$RUN_WALL:$RUN_RELEASE:$MARGIN_C:$STRENGTH:$TIME_MS:$KP:$KI:$KD:$ALGO:$BOOST_EFF:$WALL_OFF:$TEST_BOOST:$TEST_MODE"
    if [ "$ALGO" != "$ALGO_PREV" ] || [ "$_sig" != "$CTRL_SIG_PREV" ]; then
        BIAS=500
        SLOPE_F=0
        T_FILT_MC=""
        T_FILT_MS=0
        APPLIED_PM=""
        FAST_UNTIL=0
        OFF_DONE=0
        HARD_LATCH=0
        BOOST_LAST_REASSERT_MS=-100000
        ALGO_PREV=$ALGO
        CTRL_SIG_PREV=$_sig
        STATE_TS=-1000
        STATE_DIRTY=1
        log_now "control reset: algo=$ALGO wall=$RUN_WALL release=$RUN_RELEASE margin=$MARGIN_C strength=$STRENGTH time_ms=$TIME_MS kp=$KP ki=$KI kd=$KD boost=$BOOST_EFF wall_off=$WALL_OFF clusters=$CL_COUNT"
    fi

    if [ -z "$CPU_ZONES" ]; then
        tw_scan_cpu_zones
        write_zone_cache
    fi

    # 读取 CPU 结温（只读已发现 CPU 区，不扫描 GPU/电池/全部热区）
    _valid=0
    _maxmc=""
    if [ -n "$CPU_ZONES" ]; then
        if tw_read_cpu_temp; then
            _valid=1
            _maxmc=$OUT_MC
            _maxt=$OUT_C
        fi
    fi
    [ "$_valid" = 1 ] || _maxt=0

    i=0
    while [ "$i" -lt "$CL_COUNT" ]; do
        eval "TGT_$i=0"
        i=$(( i + 1 ))
    done

    _state="unknown"

    if [ "$WALL_OFF" = 1 ]; then
        # 独立“关闭温控墙”：只把本模块 max 请求释放到各集群最高频，之后不再调节。
        if [ "$OFF_DONE" = 0 ]; then
            _all_req=1
            i=0
            while [ "$i" -lt "$CL_COUNT" ]; do
                eval "_node=\$CL_NODE_$i"
                eval "_max=\$CL_MAX_$i"
                eval "_lastreq=\$REQ$i"
                eval "_lastts=\$REQ_TS$i"
                apply_cluster "$_node" "$_max" "$_lastreq" "$_lastts" "$_now"
                [ "$OUT_REQ" = "$_max" ] || _all_req=0
                eval "REQ$i=\$OUT_REQ"
                eval "REQ_TS$i=\$OUT_TS"
                eval "TGT_$i=\$_max"
                i=$(( i + 1 ))
            done
            # 只有所有集群都成功提交过释放请求才结束重试；写失败/退避时
            # 下一轮继续尝试（apply_cluster 自带 10 秒退避）。
            if [ "$_all_req" = 1 ]; then
                OFF_DONE=1
                log_now "wall disabled: released module max requests, control paused"
            fi
        else
            i=0
            while [ "$i" -lt "$CL_COUNT" ]; do
                eval "_max=\$CL_MAX_$i"
                eval "TGT_$i=\$_max"
                i=$(( i + 1 ))
            done
        fi
        _state="off"
    elif [ "$_valid" = 1 ] && [ "$TEST_MODE" = 1 ]; then
        # 烤机自检独立模式：不运行 PID、不使用 PID 参数，仅按测试墙做简单的
        # 越墙压到 min / 回墙释放保护，保证测试可以真正测到墙响应。
        _tc=$_maxt
        _test_ceil=0
        if [ "$_maxt" -ge "$RUN_WALL" ]; then _test_ceil=1; fi
        i=0
        while [ "$i" -lt "$CL_COUNT" ]; do
            eval "_node=\$CL_NODE_$i"
            eval "_max=\$CL_MAX_$i"
            eval "_min=\$CL_MIN_$i"
            eval "_tbl=\$CL_TBL_$i"
            if [ "$_test_ceil" = 1 ]; then _t0=$_min; else _t0=$_max; fi
            if [ -n "$_tbl" ] && [ "$_test_ceil" = 0 ]; then resolve_freq "$_t0" "$_tbl" "$_min"; _t0=$OUT_F; fi
            eval "TGT_$i=\$_t0"
            eval "_lastreq=\$REQ$i"
            eval "_lastts=\$REQ_TS$i"
            apply_cluster "$_node" "$_t0" "$_lastreq" "$_lastts" "$_now"
            eval "REQ$i=\$OUT_REQ"
            eval "REQ_TS$i=\$OUT_TS"
            i=$(( i + 1 ))
        done
        if [ "$_tc" -ge "$RUN_WALL" ]; then
            _state="throttling"
        elif [ "$_tc" -gt "$RUN_RELEASE" ]; then
            _state="moderate"
        else
            _state="released"
        fi
    elif [ "$_valid" = 1 ]; then
        _tc=$_maxt
        if [ "$ALGO" = "pid" ]; then
            pid_step "$_maxmc" "$_rel_ms" "$RUN_WALL" "$MARGIN_C"
            _pm=$OUT_PM
            i=0
            while [ "$i" -lt "$CL_COUNT" ]; do
                eval "_node=\$CL_NODE_$i"
                eval "_max=\$CL_MAX_$i"
                eval "_min=\$CL_MIN_$i"
                eval "_tbl=\$CL_TBL_$i"
                if [ "$BOOST_EFF" = 1 ]; then _ceil=$_max; else eval "_ceil=\$CL_CEIL_$i"; fi
                _r=$(( _ceil - _min ))
                _raw=$(( _min + (_r / 1000) * _pm + ((_r % 1000) * _pm) / 1000 ))
                if [ -n "$_tbl" ]; then resolve_freq "$_raw" "$_tbl" "$_min"; else OUT_F=$_raw; fi
                _t0=$OUT_F
                eval "TGT_$i=\$_t0"
                eval "_lastreq=\$REQ$i"
                eval "_lastts=\$REQ_TS$i"
                apply_cluster "$_node" "$_t0" "$_lastreq" "$_lastts" "$_now"
                eval "REQ$i=\$OUT_REQ"
                eval "REQ_TS$i=\$OUT_TS"
                i=$(( i + 1 ))
            done
        else
            i=0
            while [ "$i" -lt "$CL_COUNT" ]; do
                eval "_node=\$CL_NODE_$i"
                eval "_max=\$CL_MAX_$i"
                eval "_min=\$CL_MIN_$i"
                eval "_tbl=\$CL_TBL_$i"
                if [ "$BOOST_EFF" = 1 ]; then _ceil=$_max; else eval "_ceil=\$CL_CEIL_$i"; fi
                calc_freq "$_tc" "$_ceil" "$_min" "$RUN_WALL" "$RUN_RELEASE"
                _raw=$OUT_FREQ
                if [ "$_tc" -lt "$RUN_WALL" ] && [ "$STRENGTH" -ne 50 ]; then
                    _red=$(( _ceil - _raw ))
                    _red=$(( _red * (50 + STRENGTH) / 100 ))
                    _raw=$(( _ceil - _red ))
                    [ "$_raw" -lt "$_min" ] && _raw=$_min
                fi
                if [ -n "$_tbl" ]; then resolve_freq "$_raw" "$_tbl" "$_min"; else OUT_F=$_raw; fi
                _t0=$OUT_F
                eval "TGT_$i=\$_t0"
                eval "_lastreq=\$REQ$i"
                eval "_lastts=\$REQ_TS$i"
                apply_cluster "$_node" "$_t0" "$_lastreq" "$_lastts" "$_now"
                eval "REQ$i=\$OUT_REQ"
                eval "REQ_TS$i=\$OUT_TS"
                i=$(( i + 1 ))
            done
        fi

        if [ "$_tc" -ge "$RUN_WALL" ]; then
            _state="throttling"
        elif [ "$_tc" -gt "$RUN_RELEASE" ]; then
            _state="moderate"
        else
            _state="released"
        fi
    else
        # 没有温度读数时不写任何 max QOS（wall_off 分支除外）
        log_event "没有可用的 CPU 温度读数，本轮不调整频率"
        T_FILT_MC=""
        SLOPE_F=0
        APPLIED_PM=""
        HARD_LATCH=0
    fi

    # 状态快照：只在状态/目标/有效上限变化时写，且状态变化或间隔>=10s
    _tgts=""
    _maxs=""
    _msig=""
    i=0
    while [ "$i" -lt "$CL_COUNT" ]; do
        eval "_tgt=\$TGT_$i"
        _tgts="${_tgts:+$_tgts,}$_tgt"
        eval "_node=\$CL_NODE_$i"
        _m=""
        IFS= read -r _m < "$_node/scaling_max_freq" 2>/dev/null
        is_uint "$_m" || _m=0
        _maxs="${_maxs:+$_maxs,}$_m"
        _msig="$_msig$_tgt:$_m|"
        i=$(( i + 1 ))
    done
    _state_sig="$_state|$_valid|$STRENGTH|$_msig"
    if [ "$_state_sig" != "$PREV_STATE_SIG" ]; then
        STATE_DIRTY=1
        PREV_STATE_SIG=$_state_sig
    elif [ $(( _now - STATE_TS )) -ge 15 ]; then
        # 状态/目标/上限都没变时，也让 WebUI/诊断看到较新的温度与时间戳。
        STATE_DIRTY=1
    fi
    if [ "$STATE_DIRTY" = 1 ]; then
        if [ "$_state" != "$PREV_STATE" ] || [ $(( _now - STATE_TS )) -ge 15 ]; then
            _epoch=$(date +%s 2>/dev/null)
            case "$_epoch" in ''|*[!0-9]*) _epoch=0 ;; esac
            printf '{"ts":%s,"temp":%s,"wall":%s,"wall_config":%s,"test_wall":%s,"release":%s,"margin":%s,"strength":%s,"time_ms":%s,"kp":%s,"ki":%s,"kd":%s,"interval_ms":%s,"algo":"%s","boost":%s,"test_boost":%s,"test_mode":%s,"off":%s,"bias":%s,"slope":%s,"state":"%s","sensor":%s,"clusters":%s,"target":[%s],"max":[%s]}\n' \
                "$_epoch" "${_maxt:-0}" "$RUN_WALL" "$WALL_C" "$TEST_WALL" "$RUN_RELEASE" "$MARGIN_C" "$STRENGTH" "$TIME_MS" "$KP" "$KI" "$KD" "$INTERVAL_MS" "$ALGO" "$BOOST_EFF" "$TEST_BOOST" "$TEST_MODE" "$WALL_OFF" \
                "$BIAS" "$SLOPE_F" "$_state" "$_valid" "$CL_COUNT" "$_tgts" "$_maxs" > "$STATE.tmp" 2>/dev/null && \
                mv -f "$STATE.tmp" "$STATE" 2>/dev/null
            STATE_TS=$_now
            STATE_DIRTY=0
        fi
    fi
    PREV_STATE=$_state

    # 日志 128KB 截断（限速后增长慢）
    if [ $(( _now - LOG_CHECK_TS )) -ge 300 ]; then
        LOG_CHECK_TS=$_now
        _sz=$(wc -c < "$LOG" 2>/dev/null)
        case "$_sz" in
            ''|*[!0-9]*) ;;
            *) [ "$_sz" -gt 131072 ] && : > "$LOG" ;;
        esac
    fi

    # 自适应轮询：
    # - 距墙 <= 8℃ 时约 200ms 采样；进入近墙区间后保持 1.5s。
    # - 不再因为主频高就持续快速轮询，避免游戏等高频场景下守护占用 CPU。
    # - 关闭温控墙时 1..10s 慢轮询，只等待重新开启。
    _fast=0
    if [ "$WALL_OFF" = 0 ] && [ "$_valid" = 1 ]; then
        if [ "$_maxt" -ge $(( RUN_WALL - FAST_BAND_C )) ]; then
            _fast=1
        fi
        # 只在接近温度墙时提高轮询频率；不因为“主频高”就一直快速轮询，
        # 避免游戏等高频场景下守护持续占用 CPU。
        if [ "$_fast" = 1 ]; then
            FAST_UNTIL=$(( _rel_ms + FAST_HOLD_MS ))
        fi
        if [ "$_rel_ms" -lt "$FAST_UNTIL" ]; then _fast=1; fi
    fi

    if [ "$WALL_OFF" = 1 ]; then
        # 关闭墙时只等待重新开启，固定 1s，避免用户把查询间隔设得很长后关墙→开墙反应迟钝。
        sleep 1
        if [ -e "$WAKE_FILE" ]; then rm -f "$WAKE_FILE" 2>/dev/null; FORCE_CFG=1; fi
    elif [ "$TEST_BOOST" = 1 ]; then
        # 烤机自检期间用 200ms 轮询反复写回测试提速，便于识别系统锁频。
        sleep 0.2
        if [ -e "$WAKE_FILE" ]; then rm -f "$WAKE_FILE" 2>/dev/null; FORCE_CFG=1; fi
    elif [ "$_fast" = 1 ]; then
        if [ "$INTERVAL_MS" -lt 100 ]; then
            base_sleep
        else
            sleep "$FAST_SLEEP"
            # 快速轮询分支也要消费 wake 文件，否则改配置后要等回慢轮询才生效。
            if [ -e "$WAKE_FILE" ]; then rm -f "$WAKE_FILE" 2>/dev/null; FORCE_CFG=1; fi
        fi
    else
        base_sleep
    fi
done
