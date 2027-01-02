#!/system/bin/sh
# userspace thermal wall uninstall v0.7.0-alpha
# 目标：清理本模块和旧版本留下的一切运行状态，恢复所有 cpufreq policy 的
# scaling_max_freq 到可信的硬件最高频率，并把节点权限恢复为系统默认 0444。
#
# 注意：无论 wall_off/wall_manual 等标记是否存在，都必须恢复频率。
# 旧版 uninstall 在 wall_off 存在时跳过恢复，正是“卸载后仍显示被模块限频”
# 的来源之一。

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
PIDFILE="$DIR/daemon.pid"
WDPID="$DIR/watchdog.pid"
STOP="$DIR/stop"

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

# 列出并结束命令行包含指定标记的进程。卸载时覆盖旧安装路径/旧版本进程，
# 但只匹配本模块专有的脚本名与负载标记，不使用会误伤其它脚本的泛化模式。
ours_candidates() {
    ps -A -o PID,ARGS 2>/dev/null | \
        grep -E 'thermal_daemon\.sh|thermal_watchdog\.sh|thermal_test\.sh|web_server\.sh|thermal_wall_stress' | \
        awk '{print $1}' 2>/dev/null
}

kill_marked() {
    local _sig=$1 _mark=$2 _pid
    for _pid in $(ours_candidates); do
        [ "$_pid" = "$$" ] && continue
        tw_is_uint "$_pid" || continue
        if tw_proc_mark "$_pid" "$_mark"; then
            kill -"$_sig" "$_pid" 2>/dev/null
        fi
    done
}

any_marked() {
    local _mark=$1 _pid
    for _pid in $(ours_candidates); do
        tw_is_uint "$_pid" || continue
        if tw_proc_mark "$_pid" "$_mark"; then
            return 0
        fi
    done
    return 1
}

wait_gone() {
    local _mark=$1 _i=0
    while [ "$_i" -lt 10 ]; do
        any_marked "$_mark" || return 0
        sleep 0.5
        _i=$(( _i + 1 ))
    done
    return 1
}

kill_all_ours() {
    local _sig=$1 _m
    for _m in thermal_watchdog.sh thermal_daemon.sh thermal_test.sh web_server.sh thermal_wall_stress; do
        kill_marked "$_sig" "$_m"
    done
}

# 1) 停所有本模块进程（包括旧路径、旧版本安装目录中的同名进程）
: > "$STOP" 2>/dev/null
kill_pidfile "$WDPID" "thermal_watchdog.sh"
kill_pidfile "$PIDFILE" "thermal_daemon.sh"
kill_all_ours TERM
sleep 1
kill_all_ours KILL
wait_gone "thermal_daemon.sh" || true
wait_gone "thermal_test.sh" || true
wait_gone "thermal_wall_stress" || true

# 1b) 卸载旧版 4.0.0 可能加载的内核限频模块 thermal_wall.ko。旧 uninstall
# 没有 rmmod，它的 freq_qos 请求会在卸载后继续压住 CPU 上限。
if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
    command -v rmmod >/dev/null 2>&1 && rmmod thermal_wall 2>/dev/null
    if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
        /system/bin/rmmod thermal_wall 2>/dev/null
    fi
fi

# 1c) 如果全部 governor 被外部锁成 powersave，卸载时也顺手恢复，避免模块
# 移除后 CPU 仍固定在最低频。只修复 powersave 集群。
tw_discover_clusters
tw_validate_clusters
if tw_all_powersave; then
    tw_repair_governor
fi

# 2) 无条件恢复所有 policy 的可信硬件最高频率（旧版本遗留、wall_off 遗留都清）
tw_release_all_max

# 3) 恢复系统默认只读权限，避免继续留下可写状态
for _node in "$SYS"/devices/system/cpu/cpufreq/policy* \
             "$SYS"/devices/system/cpu/cpu*/cpufreq; do
    [ -e "$_node/scaling_max_freq" ] || continue
    chmod 444 "$_node/scaling_max_freq" 2>/dev/null
done

# 4) 清理状态（包括自检、boost/墙开关/算法/缓存/旧版本残留）
rm -f "$PIDFILE" "$WDPID" "$STOP" "$DIR/state.json" "$DIR/daemon.log" \
      "$DIR/test.json" "$DIR/test.status" "$DIR/test.pid" "$DIR/test_load.pid" "$DIR/test.log" \
      "$DIR/unlock" "$DIR/boost" "$DIR/wall_off" "$DIR/wall_off_user" "$DIR/wall_off_reason" \
      "$DIR/wall_manual" "$DIR/algo" "$DIR/device.info" "$DIR/config" "$DIR/ceilings" \
      "$DIR/zones.list" "$DIR/zones.kind" "$DIR/wake" "$DIR/test_boost" "$DIR/test_wall" \
      "$DIR/.v045" "$DIR/.v0507" "$DIR/.v0508" "$DIR/.v062" "$DIR/.v063ceil" "$DIR/preflight.json" "$DIR/preflight-live.json" \
      "$DIR/preflight.json.tmp" "$DIR/preflight-live.json.tmp" "$DIR/preflight.stderr" "$DIR/startup_loop" \
      "$DIR/daemon_recent.log" "$DIR/daemon_exit" "$DIR/web_server.sh" "$DIR/web_server.pid" \
      "$DIR/status.json" "$DIR/state.json.tmp" "$DIR/.preflight_ps.tmp" \
      "$DIR"/.proc_thermal.tmp "$DIR"/.proc_all.tmp \
      "$DIR/update.json" "$DIR/update_check.json" "$DIR/update.info" "$DIR/update.zip" "$DIR/update.zip.part" "$DIR/update.zip.url" \
      "$DIR/cool.cache" "$DIR/trip.cache" "$DIR/external.cache" "$DIR/no_auto_gov" 2>/dev/null
rm -f "$DIR/.daemon.lock" "$DIR/.watchdog.lock" 2>/dev/null
# 清理旧版内核模块与 Web 服务文件（若管理器没有删除它们）。
rm -rf "$DIR/kernel" "$DIR/post-fs-data.sh" "$DIR/web_server.sh" "$DIR/webui" 2>/dev/null
