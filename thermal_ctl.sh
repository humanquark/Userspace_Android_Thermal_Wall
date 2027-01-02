#!/system/bin/sh
# 用户态安卓温控墙 ctl v0.7.1-alpha — WebUI 调用的查询/设置脚本
# 用法:
#   status | set <wall> | set-algo <pid|legacy> | set-boost <on|off>
#   set-interval <ms> | set-pid <target|kp|ki|kd|strength|time> <value>
#   set-strength <0..100>（兼容别名） | reset-pid | reset-temps | repair-governor | set-autogov <on|off>
#   set-wall <on|off> | set-unlock <on|off>（兼容别名，控制 boost）
#   test-start | test-status | test-stop | components | log | diagnostics
#   update-check | update-status | update-download
#
# 0.7.0 重写要点：
# - 所有外部数字输入先经 tw_parse_uint（纯数字、<=9 位、<=100000000），再按字段范围
#   校验，避免 mksh 32 位算术回绕；所有多行读取处理末行无换行。
# - 状态/组件/诊断共享同一套 boost/wall_off/test_boost 口径与 cpu_limit_detected
#   判定；status 的 external_thermal 使用 30 秒 external.cache（保存 epoch+0/1）。
# - wall_off 与 boost 互斥：关闭墙会删除 boost/unlock；wall_off 时拒绝 set-boost on；
#   重新开墙不会恢复 boost。wall_off 期间有效 boost 报 0。
# - target 口径：algo=pid 时为墙值-余量，algo=legacy 时为墙值；status 与 set/set-pid
#   返回一致。
# - update 解析按 JSON 字段边界匹配（避免 "status":"current" 抢先命中 current 键）；
#   update-download 下载前校验缓存 current 与当前版本一致、TAG 高于当前版本。
# - test-stop 取消结果与正常 test.json 同 schema（40 个占位）；daemon 用真实探测值。
# - 清理负载只按 test_load.pid + /proc/<pid>/cmdline 校验后 kill，不再宽 pkill -f。
# - 所有临时文件使用唯一名，写完 mv -f 原子替换。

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
PIDFILE="$DIR/daemon.pid"
WDPID="$DIR/watchdog.pid"
STATE="$DIR/state.json"
LOG="$DIR/daemon.log"
MODPROP="$DIR/module.prop"
TEST_SCRIPT="$DIR/thermal_test.sh"
TEST_PID="$DIR/test.pid"
TEST_STATUS="$DIR/test.status"
TEST_RESULT="$DIR/test.json"
TEST_LOAD="$DIR/test_load.pid"
TEST_LOG="$DIR/test.log"
LOAD_MARK="thermal_wall_stress"
ALGO_FILE="$DIR/algo"
BOOST_FILE="$DIR/boost"
LEGACY_UNLOCK_FILE="$DIR/unlock"
WALL_OFF_FILE="$DIR/wall_off"
DEVICE_INFO="$DIR/device.info"
ZONES_FILE="$DIR/zones.list"
ZONE_KIND_FILE="$DIR/zones.kind"
WAKE_FILE="$DIR/wake"
TEST_BOOST_FILE="$DIR/test_boost"
TEST_WALL_FILE="$DIR/test_wall"
PREFLIGHT_SCRIPT="$DIR/thermal_preflight.sh"
PREFLIGHT_FILE="$DIR/preflight.json"
PREFLIGHT_LIVE_FILE="$DIR/preflight-live.json"
MANUAL_FILE="$DIR/wall_manual"
RECENT_FILE="$DIR/daemon_recent.log"
LOOP_FILE="$DIR/startup_loop"
DAEMON_EXIT_FILE="$DIR/daemon_exit"
UPDATE_FILE="$DIR/update_check.json"
UPDATE_INFO_FILE="$DIR/update.info"
UPDATE_ZIP="$DIR/update.zip"
UPDATE_ZIP_URL="${UPDATE_ZIP}.url"
UPDATE_REPO="humanquark/Userspace_Android_Thermal_Wall"
UPDATE_API="https://api.github.com/repos/${UPDATE_REPO}/releases?per_page=20"
UPDATE_DEST_DIR="/sdcard/Download"
COOL_CACHE="$DIR/cool.cache"
TRIP_CACHE="$DIR/trip.cache"
EXTERNAL_CACHE="$DIR/external.cache"

. "$DIR/thermal_lib.sh"

MIN_WALL=70
MAX_WALL=105
DEFAULT_MARGIN_C=1
DEFAULT_STRENGTH=35
DEFAULT_TIME_MS=250
DEFAULT_KP=180
DEFAULT_KI=25
DEFAULT_KD=150
DEFAULT_INTERVAL_MS=1000
MIN_INTERVAL_MS=50
MAX_INTERVAL_MS=2000
UPDATE_TIMEOUT=15
TEST_DURATION_MS=15000

WALL_C=95
LOCALE=""
RELEASE_C=85
TARGET_C=94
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
TEST_BOOST=0
TEST_WALL=0
VER="unknown"
DEV_SOC="unknown"
DEV_MODEL="unknown"
DEV_VENDOR="unknown"
DEV_BRAND="unknown"
DEV_MANUFACTURER="unknown"
DEV_PRODUCT_MODEL="unknown"
DEV_BOOT_HASH="unknown"
PROP_MANUFACTURER="unknown"
PROP_BRAND="unknown"
PROP_MODEL="unknown"
PROP_SOC="unknown"
PROP_INCREMENTAL="unknown"
PROP_BOOT_FINGERPRINT="unknown"
PROP_BUILD_FINGERPRINT="unknown"
PROP_BOOT_HARDWARE="unknown"
PROP_BOOT_SKU="unknown"
PROP_VENDOR_INCREMENTAL="unknown"
KERNEL_TRIP_KIND="none"
KERNEL_TRIP_ZONE=""
KERNEL_TRIP_INDEX=""
KERNEL_VER="unknown"
KERNEL_CMD="unknown"
PREFLIGHT_SAFE=0
PREFLIGHT_REASON="missing"
PREFLIGHT_DETAIL=""
PREFLIGHT_CURRENT_REASON=""
PREFLIGHT_CURRENT_DETAIL=""
LAST_PREFLIGHT=0
PREFLIGHT_UNEXPECTED_ZONES=""
PREFLIGHT_UNEXPECTED_COOLING=""
PREFLIGHT_UNEXPECTED_LIMITERS=""
PREFLIGHT_WARNINGS=""
PREFLIGHT_PROFILE="unknown"
WATCHDOG_LOOP=0
DAEMON_EXIT_REASON="none"
PROC_EXTERNAL=0
PROC_NAMES=""
COMP_PROC_NAMES=""
COMP_PROC_STATE=""
CUR_OVER_REQUEST=0
CUR_COOL=0

# =====================================================================
# 基础工具
# =====================================================================

# 兼容旧调用点的纯数字判断（内部/已校验值）；外部输入用 tw_parse_uint。
is_uint() {
    tw_is_uint "$1"
}

norm_num() {
    tw_norm "$1"
}

# epoch/时间戳是 10 位数字（> tw_is_uint 的 9 位上限），单独做纯数字+长度校验。
ts_ok() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "${#1}" -le 12 ] || return 1
    return 0
}

sanitize() {
    case "$1" in
        ''|*[!A-Za-z0-9_.-]*) OUT_STR="unknown" ;;
        *) OUT_STR=$1 ;;
    esac
}

# 毫摄氏度文本 -> 整数摄氏度；拒收非数字/过长/低于 -100℃。
to_c() {
    local sg nu
    OUT_C=0
    case "$1" in
        ''|-) return 1 ;;
        -*) sg=-1; nu=${1#-} ;;
        *)  sg=1;  nu=$1 ;;
    esac
    case "$nu" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "${#nu}" -le 9 ] || return 1
    if [ "$sg" = -1 ]; then
        OUT_C=$(( - ((nu + 999) / 1000) ))
    else
        OUT_C=$(( nu / 1000 ))
    fi
    [ "$OUT_C" -le -100 ] && return 1
    return 0
}

load_cfg() {
    local w=95 r=85 i=1 m=$DEFAULT_MARGIN_C k v ms="" s=$DEFAULT_STRENGTH
    local tm=$DEFAULT_TIME_MS kp=$DEFAULT_KP ki=$DEFAULT_KI kd=$DEFAULT_KD
    if [ -f "$CFG" ]; then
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
    [ "$i" -lt 1 ] && i=1
    [ "$i" -gt 10 ] && i=10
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

# 原子写 config：唯一临时文件名（并发 ctl 不互相踩），mv -f 替换；失败清 tmp。
write_cfg() {
    local _tmp="$CFG.tmp.$$"
    if printf 'WALL_C=%s\nRELEASE_C=%s\nINTERVAL=%s\nINTERVAL_MS=%s\nMARGIN_C=%s\nSTRENGTH=%s\nTIME_MS=%s\nKP=%s\nKI=%s\nKD=%s\n' \
        "$WALL_C" "$RELEASE_C" "$INTERVAL" "$INTERVAL_MS" "$MARGIN_C" "$STRENGTH" "$TIME_MS" "$KP" "$KI" "$KD" > "$_tmp" 2>/dev/null && \
        mv -f "$_tmp" "$CFG" 2>/dev/null; then
        : > "$WAKE_FILE" 2>/dev/null
        return 0
    fi
    rm -f "$_tmp" 2>/dev/null
    return 1
}

wake_daemon() {
    : > "$WAKE_FILE" 2>/dev/null
}

version() {
    local k v
    VER="unknown"
    if [ -f "$MODPROP" ]; then
        while IFS='=' read -r k v || [ -n "$k" ]; do
            case "$k" in
                version) VER=$v ;;
            esac
        done < "$MODPROP"
    fi
    sanitize "$VER"
    VER=$OUT_STR
}

# =====================================================================
# 在线更新（GitHub Releases）
# =====================================================================

# 将字符串按 JSON 字符串的内容转义（输出到 OUT_JSON）。
json_escape() {
    OUT_JSON=$(printf '%s' "$1" | tr '\n\r\t' '   ' | sed 's/\\/\\\\/g; s/"/\\"/g')
}

update_net_get() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 8 --max-time "$UPDATE_TIMEOUT" \
            -H 'User-Agent: ThermalWall-Updater' \
            -H 'Accept: application/vnd.github+json' "$1" 2>/dev/null
        return $?
    fi
    if command -v wget >/dev/null 2>&1; then
        wget -q -T "$UPDATE_TIMEOUT" -O - \
            --header='User-Agent: ThermalWall-Updater' \
            --header='Accept: application/vnd.github+json' "$1" 2>/dev/null
        return $?
    fi
    return 127
}

update_net_download() {
    if command -v curl >/dev/null 2>&1; then
        curl -fL --connect-timeout 8 --max-time 120 \
            -H 'User-Agent: ThermalWall-Updater' \
            -o "$2" "$1" 2>/dev/null
        return $?
    fi
    if command -v wget >/dev/null 2>&1; then
        wget -q -T 120 --header='User-Agent: ThermalWall-Updater' \
            -O "$2" "$1" 2>/dev/null
        return $?
    fi
    return 127
}

# 语义化版本比较：输出 1（a>b）/0（相等）/-1（a<b）。
# 支持 0.6.2-alpha、0.6.2-alpha.2、0.6.0 这类形式。
update_ver_cmp() {
    local a=$1 b=$2 ar="" br="" a1 a2 a3 b1 b2 b3 ak=9 an=0 ad=0 bk=9 bn=0 bd=0
    case "$a" in v*|V*) a=${a#?} ;; esac
    case "$b" in v*|V*) b=${b#?} ;; esac
    a=${a%%+*}; b=${b%%+*}
    case "$a" in *-*) ar=${a#*-}; a=${a%%-*} ;; esac
    case "$b" in *-*) br=${b#*-}; b=${b%%-*} ;; esac
    a1=${a%%.*}; a=${a#*.}; a2=${a%%.*}; a=${a#*.}; a3=${a%%.*}
    b1=${b%%.*}; b=${b#*.}; b2=${b%%.*}; b=${b#*.}; b3=${b%%.*}
    is_uint "$a1" || a1=0; is_uint "$a2" || a2=0; is_uint "$a3" || a3=0
    is_uint "$b1" || b1=0; is_uint "$b2" || b2=0; is_uint "$b3" || b3=0
    if [ "$a1" -ne "$b1" ]; then [ "$a1" -gt "$b1" ] && echo 1 || echo -1; return 0; fi
    if [ "$a2" -ne "$b2" ]; then [ "$a2" -gt "$b2" ] && echo 1 || echo -1; return 0; fi
    if [ "$a3" -ne "$b3" ]; then [ "$a3" -gt "$b3" ] && echo 1 || echo -1; return 0; fi
    # 正式版高于任意预发布版
    if [ -z "$ar" ] && [ -z "$br" ]; then echo 0; return 0; fi
    if [ -z "$ar" ]; then echo 1; return 0; fi
    if [ -z "$br" ]; then echo -1; return 0; fi
    case "$ar" in
        alpha) ak=0; an=0 ;;
        alpha.*) ak=0; an=${ar#alpha.}; is_uint "$an" || an=0; ad=1 ;;
        beta) ak=1; an=0 ;;
        beta.*) ak=1; an=${ar#beta.}; is_uint "$an" || an=0; ad=1 ;;
        rc) ak=2; an=0 ;;
        rc.*) ak=2; an=${ar#rc.}; is_uint "$an" || an=0; ad=1 ;;
    esac
    case "$br" in
        alpha) bk=0; bn=0 ;;
        alpha.*) bk=0; bn=${br#alpha.}; is_uint "$bn" || bn=0; bd=1 ;;
        beta) bk=1; bn=0 ;;
        beta.*) bk=1; bn=${br#beta.}; is_uint "$bn" || bn=0; bd=1 ;;
        rc) bk=2; bn=0 ;;
        rc.*) bk=2; bn=${br#rc.}; is_uint "$bn" || bn=0; bd=1 ;;
    esac
    if [ "$ak" -ne "$bk" ]; then [ "$ak" -gt "$bk" ] && echo 1 || echo -1; return 0; fi
    # 同级别时 alpha < alpha.0 < alpha.1
    if [ "$ad" -ne "$bd" ]; then [ "$ad" -gt "$bd" ] && echo 1 || echo -1; return 0; fi
    if [ "$an" -ne "$bn" ]; then [ "$an" -gt "$bn" ] && echo 1 || echo -1; return 0; fi
    echo 0
}

# 从 GitHub releases 数组里取第一个（最新）release 对象。
update_first_object() {
    printf '%s' "$1" | awk '
    {
        for (i=1; i<=length($0); i++) {
            c=substr($0,i,1)
            if (instr) {
                buf=buf c
                if (esc) esc=0
                else if (c=="\\") esc=1
                else if (c=="\"") instr=0
                continue
            }
            if (c=="\"") { instr=1; buf=buf c; continue }
            if (c=="{") {
                depth++
                if (depth==1) buf="{"; else buf=buf c
                continue
            }
            if (c=="}") {
                depth--
                buf=buf c
                if (depth==0) { print buf; exit }
                continue
            }
            if (depth>0) buf=buf c
        }
    }'
}

# 取字段的 JSON 字符串/标量值；必须命中真正的字段边界（key 前为 { 或 , 或其空白，
# key 后紧跟可选空白与冒号），避免 "status":"current" 抢占 "current" 字段。
update_first_field() {
    printf '%s' "$1" | awk -v key="\"$2\"" '
    function findfield(s, k,   i, p, q, rest, j, c, prev) {
        i = 1
        while (i <= length(s)) {
            p = index(substr(s, i), k)
            if (p == 0) return ""
            p = i + p - 1
            q = p - 1
            while (q >= 1) {
                c = substr(s, q, 1)
                if (c == " " || c == "\t" || c == "\r" || c == "\n") q--
                else break
            }
            prev = (q >= 1) ? substr(s, q, 1) : ""
            rest = substr(s, p + length(k))
            if ((q == 0 || prev == "{" || prev == ",") && rest ~ /^[ \t\r\n]*:/) {
                sub(/^[ \t\r\n]*:[ \t\r\n]*/, "", rest)
                if (substr(rest, 1, 1) == "\"") {
                    rest = substr(rest, 2)
                    j = index(rest, "\"")
                    if (j > 0) return substr(rest, 1, j - 1)
                    return ""
                }
                match(rest, /^[^,}\] \t\r\n]*/)
                if (RLENGTH > 0) return substr(rest, 1, RLENGTH)
                return ""
            }
            i = p + length(k)
        }
        return ""
    }
    { print findfield($0, key) }'
}

# 从 release 对象中选出第一个 .zip 资源，输出两行：URL 和 DIGEST。
update_pick_zip_asset() {
    printf '%s' "$1" | awk '
    function fieldval(str, key,   i, p, q, rest, j, c, prev, k) {
        k = "\"" key "\""
        i = 1
        while (i <= length(str)) {
            p = index(substr(str, i), k)
            if (p == 0) return ""
            p = i + p - 1
            q = p - 1
            while (q >= 1) {
                c = substr(str, q, 1)
                if (c == " " || c == "\t") q--
                else break
            }
            prev = (q >= 1) ? substr(str, q, 1) : ""
            rest = substr(str, p + length(k))
            if ((q == 0 || prev == "{" || prev == ",") && rest ~ /^[ \t]*:/) {
                sub(/^[ \t]*:[ \t]*/, "", rest)
                if (substr(rest, 1, 1) == "\"") {
                    rest = substr(rest, 2)
                    j = index(rest, "\"")
                    if (j > 0) return substr(rest, 1, j - 1)
                    return ""
                }
                return ""
            }
            i = p + length(k)
        }
        return ""
    }
    {
        s=$0; pos=0
        while ((p=index(substr(s,pos+1), "browser_download_url"))>0) {
            p+=pos
            objStart=0
            for (k=p; k>=1; k--) { if (substr(s,k,1)=="{") { objStart=k; break } }
            objEnd=0
            for (k=p; k<=length(s); k++) { if (substr(s,k,1)=="}") { objEnd=k; break } }
            if (objStart>0 && objEnd>objStart) seg=substr(s,objStart,objEnd-objStart+1)
            else seg=s
            u=fieldval(seg, "browser_download_url")
            if (u ~ /\.zip$/) {
                print u
                print fieldval(seg, "digest")
                exit
            }
            pos=p+18
        }
        print ""; print ""
    }'
}

update_check_emit() {
    local ok=$1 status=$2 cur=$3 latest=$4 avail=$5 dl=$6 name=$7 digest=$8 msg=$9
    local latest_j msg_j dl_j name_j digest_j cur_j status_j json _tmp
    json_escape "$latest"; latest_j=$OUT_JSON
    json_escape "$msg"; msg_j=$OUT_JSON
    json_escape "$dl"; dl_j=$OUT_JSON
    json_escape "$name"; name_j=$OUT_JSON
    json_escape "$digest"; digest_j=$OUT_JSON
    json_escape "$cur"; cur_j=$OUT_JSON
    json_escape "$status"; status_j=$OUT_JSON
    json=$(printf '{"ok":%s,"status":"%s","current":"%s","latest":"%s","available":%s,"download_url":"%s","name":"%s","digest":"%s","msg":"%s","ts":%s}' \
        "$ok" "$status_j" "$cur_j" "$latest_j" "$avail" "$dl_j" "$name_j" "$digest_j" "$msg_j" "$(date +%s 2>/dev/null || echo 0)")
    _tmp="$UPDATE_FILE.tmp.$$"
    if printf '%s\n' "$json" > "$_tmp" 2>/dev/null; then
        mv -f "$_tmp" "$UPDATE_FILE" 2>/dev/null || rm -f "$_tmp" 2>/dev/null
    else
        rm -f "$_tmp" 2>/dev/null
    fi
    printf '%s\n' "$json"
}

update_download_emit() {
    local ok=$1 err=$2 name=$3 tag=$4 path=$5 sha=$6 msg=$7
    local name_j tag_j path_j sha_j msg_j json
    json_escape "$name"; name_j=$OUT_JSON
    json_escape "$tag"; tag_j=$OUT_JSON
    json_escape "$path"; path_j=$OUT_JSON
    json_escape "$sha"; sha_j=$OUT_JSON
    json_escape "$msg"; msg_j=$OUT_JSON
    json=$(printf '{"ok":%s,"err":"%s","name":"%s","tag":"%s","path":"%s","sha256":"%s","msg":"%s"}' \
        "$ok" "$err" "$name_j" "$tag_j" "$path_j" "$sha_j" "$msg_j")
    printf '%s\n' "$json"
}

update_check() {
    local body rc obj cur latest dl digest name cmp status msg avail=0 _asset _tmp
    cur=$VER
    body=$(update_net_get "$UPDATE_API"); rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$body" ]; then
        update_check_emit false check_failed "$cur" "" 0 "" "" "" "网络请求失败或超时，请检查网络后重试"
        return 1
    fi
    obj=$(update_first_object "$body")
    latest=$(update_first_field "$obj" tag_name)
    if [ -z "$latest" ]; then
        update_check_emit false check_failed "$cur" "" 0 "" "" "" "无法解析 Release 信息"
        return 1
    fi
    _asset=$(update_pick_zip_asset "$obj")
    dl=$(printf '%s\n' "$_asset" | sed -n '1p')
    digest=$(printf '%s\n' "$_asset" | sed -n '2p')
    name=""
    case "$dl" in
        *.zip) name=${dl##*/} ;;
        *) dl="" ;;
    esac
    cmp=$(update_ver_cmp "$latest" "$cur")
    if [ "$cmp" = "1" ]; then
        status="available"
        if [ -n "$dl" ]; then
            avail=1
            msg="发现新版本 $latest"
        else
            msg="发现新版本 $latest，但该 Release 暂无安装包"
        fi
    elif [ "$cmp" = "0" ]; then
        status="current"; msg="已是最新版本"
    else
        status="current"; msg="当前版本较新"
    fi
    update_check_emit true "$status" "$cur" "$latest" "$avail" "$dl" "$name" "$digest" "$msg"
    if [ "$avail" = "1" ]; then
        _tmp="$UPDATE_INFO_FILE.tmp.$$"
        if printf 'URL=%s\nTAG=%s\nNAME=%s\nDIGEST=%s\n' "$dl" "$latest" "$name" "$digest" > "$_tmp" 2>/dev/null; then
            mv -f "$_tmp" "$UPDATE_INFO_FILE" 2>/dev/null || rm -f "$_tmp" 2>/dev/null
        else
            rm -f "$_tmp" 2>/dev/null
        fi
    else
        rm -f "$UPDATE_INFO_FILE" 2>/dev/null
    fi
}

update_status() {
    local _cur="" _body=""
    if [ -s "$UPDATE_FILE" ]; then
        _body=$(cat "$UPDATE_FILE" 2>/dev/null)
        _cur=$(update_first_field "$_body" current)
        if [ -n "$_cur" ] && [ "$_cur" != "$VER" ]; then
            printf '{"ok":false,"status":"not_checked","current":"%s","latest":"","available":0,"download_url":"","name":"","digest":"","msg":"版本已变化，请重新检查更新"}\n' "$VER"
            return 0
        fi
        printf '%s\n' "$_body"
    else
        printf '{"ok":false,"status":"not_checked","current":"%s","latest":"","available":0,"download_url":"","name":"","digest":"","msg":"尚未检查更新"}\n' "$VER"
    fi
}

update_download() {
    local urldata url tag name digest tag_safe path dest tmp _body _cur _cmp
    urldata=$(cat "$UPDATE_INFO_FILE" 2>/dev/null)
    url=$(printf '%s\n' "$urldata" | sed -n 's/^URL=//p' | head -n 1)
    tag=$(printf '%s\n' "$urldata" | sed -n 's/^TAG=//p' | head -n 1)
    name=$(printf '%s\n' "$urldata" | sed -n 's/^NAME=//p' | head -n 1)
    digest=$(printf '%s\n' "$urldata" | sed -n 's/^DIGEST=//p' | head -n 1)
    if [ -z "$url" ]; then
        update_download_emit false no_update "" "$tag" "" "" "没有可下载的新版本"
        return 0
    fi
    # 下载前校验：缓存里的 current 必须是当前版本，且 update.info 的 TAG 必须比当前版本新，
    # 避免升级后或旧缓存仍下载到旧包。
    if [ -s "$UPDATE_FILE" ]; then
        _body=$(cat "$UPDATE_FILE" 2>/dev/null)
        _cur=$(update_first_field "$_body" current)
        if [ -n "$_cur" ] && [ "$_cur" != "$VER" ]; then
            update_download_emit false version_changed "$name" "$tag" "" "" "版本已变化，请重新检查更新后再下载"
            return 0
        fi
    fi
    if [ -n "$tag" ]; then
        _cmp=$(update_ver_cmp "$tag" "$VER")
        if [ "$_cmp" != "1" ]; then
            update_download_emit false not_current "$name" "$tag" "" "" "缓存中的更新包不是更新版本，请重新检查更新后再下载"
            return 0
        fi
    fi
    tag_safe=${tag#v}
    case "$tag_safe" in
        ''|*[!A-Za-z0-9._-]*) tag_safe="unknown" ;;
    esac
    case "$name" in
        *.zip) ;;
        *) name="userspace_cpu_thermal_wall-$tag_safe.zip" ;;
    esac
    case "$name" in
        *[!A-Za-z0-9._-]*|/*|*..*) name="userspace_cpu_thermal_wall-$tag_safe.zip" ;;
    esac
    tmp="$UPDATE_ZIP.part"
    rm -f "$tmp" 2>/dev/null
    if ! update_net_download "$url" "$tmp" || [ ! -s "$tmp" ]; then
        rm -f "$tmp" 2>/dev/null
        update_download_emit false download_failed "$name" "$tag" "" "" "下载失败，请检查网络后重试"
        return 0
    fi
    if [ -n "$digest" ] && command -v sha256sum >/dev/null 2>&1; then
        local got want
        want=${digest#sha256:}
        got=$(sha256sum "$tmp" 2>/dev/null | awk '{print $1}')
        if [ -z "$got" ] || [ "$got" != "$want" ]; then
            rm -f "$tmp" 2>/dev/null
            update_download_emit false checksum_failed "$name" "$tag" "" "" "下载包校验失败，已删除；请重试"
            return 0
        fi
    fi
    if command -v unzip >/dev/null 2>&1; then
        if ! unzip -tq "$tmp" >/dev/null 2>&1; then
            rm -f "$tmp" 2>/dev/null
            update_download_emit false invalid_zip "$name" "$tag" "" "" "下载包损坏或不是有效的模块包"
            return 0
        fi
    fi
    mv -f "$tmp" "$UPDATE_ZIP" 2>/dev/null || {
        rm -f "$tmp" 2>/dev/null
        update_download_emit false save_failed "$name" "$tag" "" "" "保存更新包失败"
        return 0
    }
    printf '%s' "$url" > "$UPDATE_ZIP_URL.tmp.$$" 2>/dev/null && \
        mv -f "$UPDATE_ZIP_URL.tmp.$$" "$UPDATE_ZIP_URL" 2>/dev/null
    rm -f "$UPDATE_ZIP_URL.tmp.$$" 2>/dev/null
    local sha
    sha=$(sha256sum "$UPDATE_ZIP" 2>/dev/null | awk '{print $1}')
    path="$UPDATE_ZIP"
    if [ -d "$UPDATE_DEST_DIR" ] && [ -w "$UPDATE_DEST_DIR" ]; then
        dest="$UPDATE_DEST_DIR/$name"
        if cp -f "$UPDATE_ZIP" "$dest" 2>/dev/null; then
            path=$dest
        fi
    fi
    update_download_emit true "" "$name" "$tag" "$path" "$sha" "下载完成，已保存到 $path；到 KernelSU/SukiSU 模块页选择安装本地模块并重启"
}

# =====================================================================
# 设备信息 / 预检 / 外部进程
# =====================================================================

device_info() {
    local k v
    DEV_SOC="unknown"
    DEV_MODEL="unknown"
    DEV_VENDOR="unknown"
    DEV_BRAND="unknown"
    DEV_MANUFACTURER="unknown"
    DEV_PRODUCT_MODEL="unknown"
    DEV_BOOT_HASH="unknown"
    if [ -f "$DEVICE_INFO" ]; then
        while IFS='=' read -r k v || [ -n "$k" ]; do
            case "$k" in
                SOC) sanitize "$v"; DEV_SOC=$OUT_STR ;;
                MODEL) sanitize "$v"; DEV_MODEL=$OUT_STR ;;
                VENDOR) sanitize "$v"; DEV_VENDOR=$OUT_STR ;;
                BRAND) sanitize "$v"; DEV_BRAND=$OUT_STR ;;
                MANUFACTURER) sanitize "$v"; DEV_MANUFACTURER=$OUT_STR ;;
                PRODUCT_MODEL) sanitize "$v"; DEV_PRODUCT_MODEL=$OUT_STR ;;
                BOOT_HASH) sanitize "$v"; DEV_BOOT_HASH=$OUT_STR ;;
            esac
        done < "$DEVICE_INFO"
    fi
}

# WebUI 自动语言：读取系统 locale（persist.sys.locale 优先，其次 ro.product.locale）。
# TW_LOCALE 供无 getprop 的仿真测试使用；结果只保留安全字符并输出到 LOCALE。
read_locale() {
    local _l="${TW_LOCALE:-}"
    if [ -z "$_l" ] && command -v getprop >/dev/null 2>&1; then
        _l=$(getprop persist.sys.locale 2>/dev/null)
        [ -n "$_l" ] || _l=$(getprop ro.product.locale 2>/dev/null)
        [ -n "$_l" ] || _l=$(getprop ro.product.locale.language 2>/dev/null)
    fi
    case "$_l" in
        *[+@]*) _l=${_l%%[+@]*} ;;
    esac
    sanitize "$_l"
    case "$OUT_STR" in
        unknown) LOCALE="" ;;
        *) LOCALE=$OUT_STR ;;
    esac
}

read_runtime_attrs() {
    PROP_MANUFACTURER="unknown"
    PROP_BRAND="unknown"
    PROP_MODEL="unknown"
    PROP_SOC="unknown"
    PROP_INCREMENTAL="unknown"
    PROP_BOOT_FINGERPRINT="unknown"
    PROP_BUILD_FINGERPRINT="unknown"
    PROP_BOOT_HARDWARE="unknown"
    PROP_BOOT_SKU="unknown"
    PROP_VENDOR_INCREMENTAL="unknown"
    if command -v getprop >/dev/null 2>&1; then
        sanitize "$(getprop ro.product.manufacturer 2>/dev/null)"; PROP_MANUFACTURER=$OUT_STR
        sanitize "$(getprop ro.product.brand 2>/dev/null)"; PROP_BRAND=$OUT_STR
        sanitize "$(getprop ro.product.model 2>/dev/null)"; PROP_MODEL=$OUT_STR
        sanitize "$(getprop ro.soc.model 2>/dev/null)"; PROP_SOC=$OUT_STR
        sanitize "$(getprop ro.build.version.incremental 2>/dev/null)"; PROP_INCREMENTAL=$OUT_STR
        sanitize "$(getprop ro.boot.fingerprint 2>/dev/null)"; PROP_BOOT_FINGERPRINT=$OUT_STR
        sanitize "$(getprop ro.build.fingerprint 2>/dev/null)"; PROP_BUILD_FINGERPRINT=$OUT_STR
        sanitize "$(getprop ro.boot.hardware 2>/dev/null)"; PROP_BOOT_HARDWARE=$OUT_STR
        sanitize "$(getprop ro.boot.sku 2>/dev/null)"; PROP_BOOT_SKU=$OUT_STR
        sanitize "$(getprop ro.vendor.build.version.incremental 2>/dev/null)"; PROP_VENDOR_INCREMENTAL=$OUT_STR
    fi
    KERNEL_VER="unknown"
    if [ -r /proc/version ]; then
        KERNEL_VER=""
        IFS= read -r KERNEL_VER < /proc/version 2>/dev/null || :
        KERNEL_VER=$(printf '%s' "$KERNEL_VER" | sed 's/[^A-Za-z0-9_.:@\/ ()+~#-]/ /g; s/  */ /g' | cut -c1-180)
        [ -n "$KERNEL_VER" ] || KERNEL_VER="unknown"
    fi
    KERNEL_CMD="unknown"
    if [ -r /proc/cmdline ]; then
        KERNEL_CMD=""
        IFS= read -r KERNEL_CMD < /proc/cmdline 2>/dev/null || :
        KERNEL_CMD=$(printf '%s' "$KERNEL_CMD" | sed 's/[^A-Za-z0-9_=,.:\/+~ -]/ /g; s/  */ /g' | cut -c1-220)
        [ -n "$KERNEL_CMD" ] || KERNEL_CMD="unknown"
    fi
}

# 从 JSON 字符串中取一个字符串字段；找不到时 OUT_JS 为空。
extract_json_str() {
    local _j=$1 _pat
    _pat="\"$2\":\""
    case "$_j" in
        *"$_pat"*)
            OUT_JS=${_j#*"$_pat"}
            OUT_JS=${OUT_JS%%\"*}
            ;;
        *) OUT_JS="" ;;
    esac
}

# 从单行 JSON 中取一个数字字段（允许负号）；找不到/非数字为空。
json_num_field() {
    local _j=$1 _kk="\"$2\":" _rest
    OUT_JN=""
    case "$_j" in
        *"$_kk"*)
            _rest=${_j#*"$_kk"}
            _rest=${_rest%%,*}
            case "$_rest" in
                ''|*[!0-9-]*) ;;
                *) OUT_JN=$_rest ;;
            esac
            ;;
    esac
}

# 从单行 JSON 中取一个数字数组字段，OUT_JA 为方括号内内容（空则 ""）。
json_arr_field() {
    local _j=$1 _kk="\"$2\":[" _rest
    OUT_JA=""
    case "$_j" in
        *"$_kk"*)
            _rest=${_j#*"$_kk"}
            _rest=${_rest%%]*}
            case "$_rest" in
                *[!0-9,\ -]*) OUT_JA="" ;;
                *) OUT_JA=$_rest ;;
            esac
            ;;
    esac
}

# 运行期实时预检：只写 preflight-live.json，绝不覆盖开机安全快照 preflight.json。
run_preflight_now() {
    local out="" safe=0 reason="" detail=""
    if [ -f "$PREFLIGHT_SCRIPT" ]; then
        out=$(sh "$PREFLIGHT_SCRIPT" 2>/dev/null)
    fi
    case "$out" in
        *'"safe":1'*) safe=1 ;;
        *) safe=0 ;;
    esac
    reason=$(extract_json_str "$out" reason; printf '%s' "$OUT_JS")
    detail=$(extract_json_str "$out" reason_detail; printf '%s' "$OUT_JS")
    if [ -z "$detail" ]; then
        detail=$(extract_json_str "$out" unknown_zone_names; printf '%s' "$OUT_JS")
    fi
    [ -n "$reason" ] || reason="unknown"
    PREFLIGHT_CURRENT_REASON=$reason
    PREFLIGHT_CURRENT_DETAIL=$detail
    extract_json_str "$out" unexpected_zones; PREFLIGHT_UNEXPECTED_ZONES=$OUT_JS
    extract_json_str "$out" unexpected_cooling; PREFLIGHT_UNEXPECTED_COOLING=$OUT_JS
    extract_json_str "$out" unexpected_limiters; PREFLIGHT_UNEXPECTED_LIMITERS=$OUT_JS
    extract_json_str "$out" warnings; PREFLIGHT_WARNINGS=$OUT_JS
    extract_json_str "$out" profile; PREFLIGHT_PROFILE=$OUT_JS
    if [ -n "$out" ]; then
        local _tmp="$PREFLIGHT_LIVE_FILE.tmp.$$"
        if printf '%s\n' "$out" > "$_tmp" 2>/dev/null; then
            mv -f "$_tmp" "$PREFLIGHT_LIVE_FILE" 2>/dev/null || rm -f "$_tmp" 2>/dev/null
        else
            rm -f "$_tmp" 2>/dev/null
        fi
    fi
}

read_preflight() {
    local _p="" _detail=""
    PREFLIGHT_SAFE=0
    PREFLIGHT_REASON="unknown"
    PREFLIGHT_DETAIL=""
    PREFLIGHT_UNEXPECTED_ZONES=""
    PREFLIGHT_UNEXPECTED_COOLING=""
    PREFLIGHT_UNEXPECTED_LIMITERS=""
    PREFLIGHT_WARNINGS=""
    PREFLIGHT_PROFILE="unknown"
    LAST_PREFLIGHT=0
    if [ -s "$PREFLIGHT_FILE" ]; then
        IFS= read -r _p < "$PREFLIGHT_FILE" 2>/dev/null || :
        case "$_p" in *'"safe":1'*) PREFLIGHT_SAFE=1 ;; *) PREFLIGHT_SAFE=0 ;; esac
        extract_json_str "$_p" reason; PREFLIGHT_REASON=$OUT_JS
        extract_json_str "$_p" reason_detail; _detail=$OUT_JS
        if [ -z "$_detail" ]; then
            extract_json_str "$_p" unknown_zone_names; _detail=$OUT_JS
        fi
        extract_json_str "$_p" unexpected_zones; PREFLIGHT_UNEXPECTED_ZONES=$OUT_JS
        extract_json_str "$_p" unexpected_cooling; PREFLIGHT_UNEXPECTED_COOLING=$OUT_JS
        extract_json_str "$_p" unexpected_limiters; PREFLIGHT_UNEXPECTED_LIMITERS=$OUT_JS
        extract_json_str "$_p" warnings; PREFLIGHT_WARNINGS=$OUT_JS
        extract_json_str "$_p" profile; PREFLIGHT_PROFILE=$OUT_JS
        PREFLIGHT_DETAIL=$_detail
        LAST_PREFLIGHT=$(stat -c '%Y' "$PREFLIGHT_FILE" 2>/dev/null)
        ts_ok "$LAST_PREFLIGHT" || LAST_PREFLIGHT=0
        [ -n "$PREFLIGHT_REASON" ] || PREFLIGHT_REASON="unknown"
    fi
}

refresh_watchdog_state() {
    WATCHDOG_LOOP=0
    [ -e "$LOOP_FILE" ] && WATCHDOG_LOOP=1
    DAEMON_EXIT_REASON="none"
    if [ -s "$DAEMON_EXIT_FILE" ]; then
        DAEMON_EXIT_REASON=""
        IFS= read -r DAEMON_EXIT_REASON < "$DAEMON_EXIT_FILE" 2>/dev/null || :
        [ -n "$DAEMON_EXIT_REASON" ] || DAEMON_EXIT_REASON="unknown"
        sanitize "$DAEMON_EXIT_REASON"; DAEMON_EXIT_REASON=$OUT_STR
    fi
}

# 进程列表快照（"PID ARGS" 行）。不同 toybox/主机 ps 的字段名大小写支持不同，
# 依次尝试 PID,ARGS -> pid,args -> pid,cmd -> 默认输出。
ps_dump() {
    local _o=""
    _o=$(ps -A -o PID,ARGS 2>/dev/null)
    if [ -z "$_o" ]; then _o=$(ps -A -o pid,args 2>/dev/null); fi
    if [ -z "$_o" ]; then _o=$(ps -A -o pid,cmd 2>/dev/null); fi
    if [ -z "$_o" ]; then _o=$(ps -A 2>/dev/null); fi
    printf '%s\n' "$_o"
}

# 外部温控进程扫描（实时）。不写临时文件，全部用命令替换收集。
scan_external_thermal() {
    local _out
    PROC_EXTERNAL=0
    PROC_NAMES=""
    COMP_PROC_NAMES=""
    COMP_PROC_STATE=""
    if command -v ps >/dev/null 2>&1; then
        _out=$(ps_dump | awk '
            $0 ~ /thermal-engine|thermal-service|mi_thermald|thermal_hal|mi_thermal/ &&
            $0 !~ /grep|thermal_ctl\.sh|thermal_preflight\.sh/ { print }')
        if [ -n "$_out" ]; then
            PROC_EXTERNAL=1
            COMP_PROC_STATE=$(printf '%s\n' "$_out" | awk '{print $1}' 2>/dev/null | tr '\n' ',' | sed 's/,$//')
        fi
        _out=$(ps_dump | awk '
            $0 ~ /thermal-engine|thermal-service|mi_thermald|thermal_hal|mi_thermal|perfservice|msm_performance|joyose/ &&
            $0 !~ /grep|thermal_ctl\.sh|thermal_preflight\.sh/ { print }')
        if [ -n "$_out" ]; then
            PROC_NAMES=$(printf '%s\n' "$_out" | awk '{n=$2; sub(".*/", "", n); print n}' 2>/dev/null | sort -u | tr '\n' ' ')
            COMP_PROC_NAMES=$(printf '%s\n' "$_out" | awk '{print $1}' 2>/dev/null | tr '\n' ',' | sed 's/,$//')
        fi
    fi
}

# external.cache：单行 "<epoch> <0|1>"，30 秒内复用（status 热路径）。
write_external_cache() {
    local _now=$1 _val=$2 _tmp="$EXTERNAL_CACHE.tmp.$$"
    if printf '%s %s\n' "$_now" "$_val" > "$_tmp" 2>/dev/null; then
        mv -f "$_tmp" "$EXTERNAL_CACHE" 2>/dev/null || rm -f "$_tmp" 2>/dev/null
    else
        rm -f "$_tmp" 2>/dev/null
    fi
}

# 读取 30 秒内的 external.cache；命中返回 0 并设置 PROC_EXTERNAL。
read_external_cached() {
    local _now=$1 _ets="" _ev=""
    [ -f "$EXTERNAL_CACHE" ] || return 1
    IFS=' ' read -r _ets _ev _ < "$EXTERNAL_CACHE" 2>/dev/null
    ts_ok "$_ets" || return 1
    case "$_ev" in 0|1) ;; *) return 1 ;; esac
    [ "$_now" -ge "$_ets" ] || return 1
    [ $(( _now - _ets )) -lt 30 ] || return 1
    PROC_EXTERNAL=$_ev
    return 0
}

# 兼容性补充数据。只在明确请求诊断时调用，不进入 status 热循环。
# 输出只包含可公开的接口与状态，不包含进程命令行/用户数据。
collect_compat_diag() {
    local _m _l _c _p _s _src _first _is_xiaomi _eco _cpu _node _cur _mx _mn _abs
    local _ty _tv _tg _z _sl_first _cty _ccur _d_now _w_now _ct
    _is_xiaomi=0
    _eco=""
    case "$PROP_BRAND $PROP_MANUFACTURER $DEV_BRAND $DEV_VENDOR $PROP_MODEL $PROP_SOC" in
        *[Xx][Ii][Aa][Oo][Mm][Ii]*|*[Rr][Ee][Dd][Mm][Ii]*|*[Pp][Oo][Cc][Oo]*) _is_xiaomi=1 ;;
    esac
    if [ "$_is_xiaomi" = 1 ]; then _eco=" ecosystem=Xiaomi"; fi
    echo "=== thermal compatibility diagnostic ==="
    echo "vendor=$DEV_VENDOR brand=$DEV_BRAND manufacturer=$PROP_MANUFACTURER product_brand=$PROP_BRAND product_model=$PROP_MODEL soc=$PROP_SOC$_eco"
    echo "thermal_zone_read: type+temp+governor"
    for _z in "$SYS"/class/thermal/thermal_zone*; do
        [ -d "$_z" ] || continue
        _ty=""
        _tv=""
        _tg="unknown"
        IFS= read -r _ty < "$_z/type" 2>/dev/null || _ty=unknown
        if [ -r "$_z/governor" ]; then
            IFS= read -r _tg < "$_z/governor" 2>/dev/null || _tg=unknown
        fi
        _tv=""
        IFS= read -r _tv < "$_z/temp" 2>/dev/null || _tv=?
        sanitize "$_ty"; _ty=$OUT_STR
        sanitize "$_tg"; _tg=$OUT_STR
        echo "zone=$(basename "$_z") type=$_ty temp_raw=${_tv:-?} governor=$_tg"
    done
    echo "external modules:"
    if [ -r /proc/modules ]; then
        grep -E 'thermal|cpufreq|perfservice|msm_performance|mi_thermal|mi_schedule|migt|walt|metis' /proc/modules 2>/dev/null | head -80
    else
        echo "(none)"
    fi
    echo "external related processes:"
    ps -A -o PID,PPID,ARGS 2>/dev/null | \
        grep -E 'thermal|mi_thermald|perfservice|joyose|msm_performance|mi_schedule|migt' | \
        grep -Ev 'grep|thermal_ctl\.sh|thermal_preflight\.sh|thermal_daemon\.sh|thermal_watchdog\.sh|PID +PPID' | head -40
    echo "vendor module parameters:"
    for _m in mi_thermal_interface migt msm_performance mi_schedule; do
        if [ -d "/sys/module/$_m/parameters" ]; then
            echo "module=$_m"
            for _p in /sys/module/$_m/parameters/*; do
                [ -f "$_p" ] || continue
                _l=""
                IFS= read -r _l < "$_p" 2>/dev/null || _l="?"
                echo "  $(basename "$_p")=${_l:-?}"
            done
        fi
    done
    echo "cpu frequency vs requested (all discovered clusters):"
    ci=0
    while [ "$ci" -lt "$CL_COUNT" ]; do
        eval "_cpu=\$CL_CPU_$ci"
        eval "_node=\$CL_NODE_$ci"
        _cur=""; _mx=""; _mn=""; _abs=""
        IFS= read -r _cur < "$_node/scaling_cur_freq" 2>/dev/null || _cur=0
        IFS= read -r _mx < "$_node/scaling_max_freq" 2>/dev/null || _mx=0
        IFS= read -r _mn < "$_node/scaling_min_freq" 2>/dev/null || _mn=0
        IFS= read -r _abs < "$_node/cpuinfo_max_freq" 2>/dev/null || _abs=$_mx
        is_uint "$_cur" || _cur=0
        is_uint "$_mx" || _mx=0
        is_uint "$_mn" || _mn=0
        is_uint "$_abs" || _abs=0
        echo "cluster=$ci cpu=$_cpu cur=$_cur max=$_mx min=$_mn abs_max=$_abs"
        ci=$(( ci + 1 ))
    done
    echo "system_limit_samples:"
    _sl_first=1
    ci=0
    while [ "$ci" -lt "$CL_COUNT" ]; do
        eval "_cpu=\$CL_CPU_$ci"
        eval "_node=\$CL_NODE_$ci"
        _mx=""; _abs=""
        IFS= read -r _mx < "$_node/scaling_max_freq" 2>/dev/null || _mx=0
        IFS= read -r _abs < "$_node/cpuinfo_max_freq" 2>/dev/null || _abs=$_mx
        is_uint "$_mx" || _mx=0
        is_uint "$_abs" || _abs=0
        if [ "$_abs" -gt 0 ] && [ "$_mx" -gt 0 ] && [ "$_mx" -lt $(( _abs / 100 * 95 )) ]; then
            echo "cluster=$ci cpu=$_cpu effective_max=$_mx cpuinfo_max=$_abs limited=1"
            _sl_first=0
        fi
        ci=$(( ci + 1 ))
    done
    [ "$_sl_first" = 1 ] && echo "(none)"
    echo "active thermal cooling:"
    _first=1
    for _c in "$SYS"/class/thermal/cooling_device*; do
        [ -d "$_c" ] || continue
        _ty=""; _cur=""; _mx=""
        IFS= read -r _ty < "$_c/type" 2>/dev/null || _ty=unknown
        IFS= read -r _cur < "$_c/cur_state" 2>/dev/null || _cur=?
        IFS= read -r _mx < "$_c/max_state" 2>/dev/null || _mx=?
        case "$_ty" in
            *cpu*|*cluster*|*pause*|*hotplug*)
                if [ "$_cur" != "0" ] && [ -n "$_cur" ] && [ "$_cur" != "?" ]; then
                    echo "cooling=$(basename "$_c") type=$_ty cur=$_cur max=$_mx"
                    _first=0
                fi
                ;;
        esac
    done
    [ "$_first" = 1 ] && echo "(none)"
    echo "thermal dump:"
    if [ -r /data/vendor/thermal/thermal.dump ]; then
        tail -n 30 /data/vendor/thermal/thermal.dump 2>/dev/null
    else
        echo "(none)"
    fi
    echo "thermal config paths:"
    for _p in /data/vendor/thermal /data/vendor/thermal/config /vendor/etc /odm/etc; do
        [ -e "$_p" ] && echo "$_p"
    done
    _d_now=0
    read_pid "$PIDFILE"
    pid_alive "$OUT_PID" "thermal_daemon.sh" && _d_now=1
    _w_now=0
    read_pid "$WDPID"
    pid_alive "$OUT_PID" "thermal_watchdog.sh" && _w_now=1
    echo "cpu load:"
    cat /proc/loadavg 2>/dev/null || echo "(none)"
    echo "top cpu tasks:"
    if command -v top >/dev/null 2>&1; then
        if command -v timeout >/dev/null 2>&1; then
            timeout 5 top -b -n 1 -m 12 2>/dev/null | head -n 20
        else
            top -b -n 1 -m 12 2>/dev/null | head -n 20
        fi
    else
        echo "(top unavailable)"
    fi
    if command -v dumpsys >/dev/null 2>&1; then
        echo "dumpsys cpuinfo (head):"
        dumpsys cpuinfo 2>/dev/null | head -n 25
    fi
    echo "module process leftovers:"
    ps -A -o PID,PPID,ARGS 2>/dev/null | \
        grep -E 'thermal_(daemon|watchdog|test)\.sh|thermal_wall_stress|kernelink' | \
        grep -v grep | head -n 20
    echo "summary: daemon=$_d_now watchdog=$_w_now daemon_exit=$DAEMON_EXIT_REASON preflight_safe=$PREFLIGHT_SAFE preflight_reason=$PREFLIGHT_REASON manual_enabled=$([ -e "$MANUAL_FILE" ] && echo 1 || echo 0) external_thermal=$PROC_EXTERNAL cpu_limit_detected=$CUR_OVER_REQUEST"
    echo "su_followup_candidates:"
    echo "  name=modules_command cat /proc/modules | grep -Ei \"thermal|cpufreq|perfservice|msm_performance|walt|metis\""
    echo "  name=processes_command ps -A -o PID,PPID,NAME,ARGS | grep -Ei \"thermal|perfservice|joyose|msm_performance\""
    echo "  name=thermal_dump_command tail -n 30 /data/vendor/thermal/thermal.dump"
    echo "  name=thermal_config_command ls -la /data/vendor/thermal/config /data/vendor/thermal 2>/dev/null"
    echo "  name=policy_command for p in /sys/devices/system/cpu/cpufreq/policy*; do echo \$p; cat \$p/scaling_governor \$p/scaling_cur_freq \$p/scaling_max_freq \$p/scaling_min_freq \$p/cpuinfo_max_freq; done"
    if [ "$_is_xiaomi" = 1 ]; then
        echo "  name=xiaomi_modules_command cat /proc/modules | grep -Ei \"mi_thermal|mi_schedule|migt|thermal|cpufreq\""
        echo "  name=xiaomi_processes_command ps -A -o PID,PPID,NAME,ARGS | grep -Ei \"mi_thermald|joyose|perfservice|msm_performance\""
        echo "  name=module_parameters_command for m in mi_thermal_interface migt msm_performance mi_schedule; do echo \$m; ls /sys/module/\$m/parameters; cat /sys/module/\$m/parameters/*; done"
    fi
}

# =====================================================================
# 运行时状态读取
# =====================================================================

# 30 秒缓存新鲜度：文件首两列是 <epoch> <value...>
cache_fresh() {
    local _f=$1 _now=$2 _ts=""
    [ -f "$_f" ] || return 1
    IFS=' ' read -r _ts _ < "$_f" 2>/dev/null
    ts_ok "$_ts" || return 1
    [ "$_now" -ge "$_ts" ] || return 1
    [ $(( _now - _ts )) -lt 30 ]
}

read_algo() {
    local a=""
    if [ -f "$ALGO_FILE" ]; then
        IFS= read -r a < "$ALGO_FILE" 2>/dev/null || :
    fi
    case "$a" in
        pid|legacy) ALGO=$a ;;
        *) ALGO=pid ;;
    esac
}

# 读取标记文件。wall_off 与 boost 互斥：wall_off 时有效 boost 强制 0。
# 同时把 test_boost 读成 0/1；test_wall 校验数值范围。
read_markers() {
    BOOST=0
    if [ -e "$BOOST_FILE" ] || [ -e "$LEGACY_UNLOCK_FILE" ]; then BOOST=1; fi
    WALL_OFF=0
    if [ -e "$WALL_OFF_FILE" ]; then WALL_OFF=1; fi
    TEST_BOOST=0
    if [ -e "$TEST_BOOST_FILE" ]; then TEST_BOOST=1; fi
    TEST_WALL=0
    if [ -e "$TEST_WALL_FILE" ]; then
        local _tw=""
        IFS= read -r _tw < "$TEST_WALL_FILE" 2>/dev/null || :
        if tw_parse_uint "$_tw"; then
            _tw=$OUT_NUM
            if [ "$_tw" -ge "$MIN_WALL" ] && [ "$_tw" -le "$MAX_WALL" ]; then TEST_WALL=$_tw; fi
        fi
    fi
    if [ "$WALL_OFF" = 1 ]; then BOOST=0; fi
}

target_temp() {
    if [ "$ALGO" = "pid" ]; then
        TARGET_C=$(( WALL_C - MARGIN_C ))
    else
        TARGET_C=$WALL_C
    fi
}

pid_alive() {
    local p="$1" pat="$2"
    is_uint "$p" || return 1
    [ "$p" -gt 1 ] || return 1
    kill -0 "$p" 2>/dev/null || return 1
    [ -r "/proc/$p/cmdline" ] || return 1
    grep -aq -- "$pat" "/proc/$p/cmdline" 2>/dev/null
}

read_pid() {
    local pf="$1"
    OUT_PID=""
    if [ -f "$pf" ]; then
        IFS= read -r OUT_PID < "$pf" 2>/dev/null || :
    fi
}

test_running() {
    read_pid "$TEST_PID"
    pid_alive "$OUT_PID" "thermal_test.sh"
}

daemon_running() {
    read_pid "$PIDFILE"
    pid_alive "$OUT_PID" "thermal_daemon.sh"
}

# 系统 cpufreq cooling 是否处于激活状态
cooling_limited() {
    tw_cpu_cooling_limited
}

# 读取/刷新 cool 缓存（30s），设置 CUR_COOL
read_cool_flag() {
    local _now=$1 _ct
    if cache_fresh "$COOL_CACHE" "$_now"; then
        CUR_COOL=""
        IFS=' ' read -r _ct CUR_COOL _ < "$COOL_CACHE" 2>/dev/null
        case "$CUR_COOL" in 0|1) ;; *) CUR_COOL=0 ;; esac
    else
        CUR_COOL=0
        cooling_limited && CUR_COOL=1
        _ctmp="$COOL_CACHE.tmp.$$"
        if printf '%s %s\n' "$_now" "$CUR_COOL" > "$_ctmp" 2>/dev/null; then
            mv -f "$_ctmp" "$COOL_CACHE" 2>/dev/null || rm -f "$_ctmp" 2>/dev/null
        else
            rm -f "$_ctmp" 2>/dev/null
        fi
    fi
}

# 优先使用守护写下的 CPU 区列表（省掉每次 status 扫描全部热区 type）。
load_cpu_zones() {
    local f ok=0
    CPU_ZONES=""
    CPU_ZONE_KIND="cpu"
    if [ -s "$ZONES_FILE" ]; then
        while IFS= read -r f || [ -n "$f" ]; do
            [ -n "$f" ] || continue
            CPU_ZONES="$CPU_ZONES $f"
            [ -e "$f" ] && ok=1
        done < "$ZONES_FILE"
        if [ -s "$ZONE_KIND_FILE" ]; then
            IFS= read -r CPU_ZONE_KIND < "$ZONE_KIND_FILE" 2>/dev/null || :
        fi
    fi
    if [ "$ok" = 0 ]; then
        tw_scan_cpu_zones
    fi
}

# 关闭温控墙时立刻释放本模块 max 请求；守护在下一轮也会做同样的事。
release_all_max() {
    tw_release_all_max
}

# 统一判定“检测到已有系统限频”（status/components/diagnostics 共用）。
# - 冷却已激活（$1=1）；
# - 任一集群：req（state target[]）>0 且 当前 max>0 且 max < min(req, 有效上限)；
# - 任一集群：req==0 且 max>0 且 abs>0 且 max < abs 的 95%。
# 有效上限：wall_off/boost/test_boost 时为 CL_MAX，否则 CL_CEIL。
compute_limit_flag() {
    local _cool=$1 _i _node _abs _ceil _eff _reqv _req _mx _tgts=""
    CUR_OVER_REQUEST=0
    [ "$_cool" = 1 ] && CUR_OVER_REQUEST=1
    if [ -s "$STATE" ]; then
        _tgts=$(sed -n 's/.*"target":\[\([^]]*\)\].*/\1/p' "$STATE" 2>/dev/null | head -n 1)
    fi
    _i=0
    while [ "$_i" -lt "$CL_COUNT" ]; do
        eval "_node=\$CL_NODE_$_i"
        eval "_abs=\$CL_MAX_$_i"
        eval "_ceil=\$CL_CEIL_$_i"
        is_uint "$_abs" || _abs=0
        is_uint "$_ceil" || _ceil=0
        _eff=$_ceil
        if [ "$WALL_OFF" = 1 ] || [ "$BOOST" = 1 ] || [ "$TEST_BOOST" = 1 ]; then _eff=$_abs; fi
        _req=$(printf '%s' "$_tgts" | cut -d, -f$(( _i + 1 )) 2>/dev/null)
        is_uint "$_req" || _req=0
        _mx=""
        IFS= read -r _mx < "$_node/scaling_max_freq" 2>/dev/null || :
        is_uint "$_mx" || _mx=0
        if [ "$_req" -gt 0 ]; then
            _reqv=$_req
            if [ "$_eff" -gt 0 ] && [ "$_reqv" -gt "$_eff" ]; then _reqv=$_eff; fi
            if [ "$_mx" -gt 0 ] && [ "$_mx" -lt "$_reqv" ]; then CUR_OVER_REQUEST=1; fi
        elif [ "$_mx" -gt 0 ] && [ "$_abs" -gt 0 ] && [ "$_mx" -lt $(( _abs / 100 * 95 )) ]; then
            CUR_OVER_REQUEST=1
        fi
        _i=$(( _i + 1 ))
    done
}

# 按 pid 文件 + cmdline 校验停止烤机负载（不再宽 pkill -f）。
kill_load_pids() {
    local _lp=""
    [ -f "$TEST_LOAD" ] || return 0
    while IFS= read -r _lp || [ -n "$_lp" ]; do
        case "$_lp" in ''|*[!0-9]*) continue ;; esac
        if kill -0 "$_lp" 2>/dev/null && grep -aq -- "$LOAD_MARK" "/proc/$_lp/cmdline" 2>/dev/null; then
            kill "$_lp" 2>/dev/null
        fi
    done < "$TEST_LOAD"
    sleep 0.2
    while IFS= read -r _lp || [ -n "$_lp" ]; do
        case "$_lp" in ''|*[!0-9]*) continue ;; esac
        if kill -0 "$_lp" 2>/dev/null && grep -aq -- "$LOAD_MARK" "/proc/$_lp/cmdline" 2>/dev/null; then
            kill -9 "$_lp" 2>/dev/null
        fi
    done < "$TEST_LOAD"
    rm -f "$TEST_LOAD" 2>/dev/null
    return 0
}

# =====================================================================
# 轻量快速路径：WebUI 轮询 update-* / test-status 时不加载完整配置与硬件发现
# =====================================================================

case "$1" in
update-status)
    version
    update_status
    exit 0
    ;;
update-check)
    version
    update_check
    exit 0
    ;;
update-download)
    version
    update_download
    exit 0
    ;;
test-status)
    _fast_test_alive=0
    if [ -f "$TEST_PID" ]; then
        _ftp=""
        IFS= read -r _ftp < "$TEST_PID" 2>/dev/null || :
        case "$_ftp" in
            ''|*[!0-9]*) ;;
            *)
                if kill -0 "$_ftp" 2>/dev/null && grep -aq -- "thermal_test.sh" "/proc/$_ftp/cmdline" 2>/dev/null; then
                    _fast_test_alive=1
                fi
                ;;
        esac
    fi
    if [ -s "$TEST_RESULT" ]; then
        cat "$TEST_RESULT" 2>/dev/null
    elif [ "$_fast_test_alive" = 1 ]; then
        if [ -s "$TEST_STATUS" ]; then
            cat "$TEST_STATUS" 2>/dev/null
        else
            echo '{"running":true,"phase":"starting"}'
        fi
    elif [ -f "$TEST_STATUS" ]; then
        echo '{"running":false,"verdict":"error","reason":"测试进程异常退出","advice":"请重新测试；把 test.log 发给开发者。"}'
    else
        echo '{"running":false,"verdict":"none"}'
    fi
    exit 0
    ;;
esac

read_runtime_attrs
read_preflight
refresh_watchdog_state
load_cfg
read_algo
read_markers
target_temp
version
device_info
read_locale
tw_discover_clusters
tw_validate_clusters
tw_load_ceilings "$CEIL_FILE"
load_cpu_zones

# =====================================================================
# 命令分发
# =====================================================================

case "$1" in
status)
    now=$(date +%s 2>/dev/null)
    ts_ok "$now" || now=0

    # CPU 温度区 JSON（只 CPU 区）
    zjson=""
    _valid=0
    if tw_read_cpu_temp; then
        _valid=1
        tc=$OUT_C
    else
        tc=0
    fi
    first=1
    for zf in $CPU_ZONES; do
        zd=${zf%/temp}
        ty=""
        IFS= read -r ty < "$zd/type" 2>/dev/null || :
        t=""
        IFS= read -r t < "$zf" 2>/dev/null || :
        to_c "$t" || continue
        sanitize "$ty"
        ty=$OUT_STR
        if [ "$first" = 1 ]; then
            first=0
            zjson="{\"type\":\"$ty\",\"temp\":$OUT_C}"
        else
            zjson="$zjson,{\"type\":\"$ty\",\"temp\":$OUT_C}"
        fi
    done

    state="unknown"
    _eff_wall=$WALL_C
    _eff_boost=$BOOST
    if [ "$WALL_OFF" = 0 ] && [ "$TEST_WALL" -gt 0 ]; then _eff_wall=$TEST_WALL; fi
    if [ "$WALL_OFF" = 0 ] && [ "$TEST_BOOST" = 1 ]; then _eff_boost=1; fi
    _eff_release=$RELEASE_C
    if [ "$_eff_release" -ge "$_eff_wall" ]; then
        _eff_release=$(( _eff_wall - 10 ))
        [ "$_eff_release" -lt 40 ] && _eff_release=40
    fi
    _eff_target=$_eff_wall
    if [ "$ALGO" = "pid" ]; then _eff_target=$(( _eff_wall - MARGIN_C )); fi
    if [ "$WALL_OFF" = 1 ]; then
        state="off"
    elif [ "$_valid" = 1 ]; then
        if [ "$tc" -ge "$_eff_wall" ]; then
            state="throttling"
        elif [ "$tc" -gt "$_eff_release" ]; then
            state="moderate"
        else
            state="released"
        fi
    fi

    read_pid "$PIDFILE"
    daemon=0
    pid_alive "$OUT_PID" "thermal_daemon.sh" && daemon=1
    read_pid "$WDPID"
    wd=0
    pid_alive "$OUT_PID" "thermal_watchdog.sh" && wd=1
    refresh_watchdog_state

    # external_thermal：30 秒缓存（external.cache），缓存缺失/过期时实时扫描并写回
    if ! read_external_cached "$now"; then
        scan_external_thermal
        write_external_cache "$now" "$PROC_EXTERNAL"
    fi

    read_cool_flag "$now"
    cool=$CUR_COOL

    if cache_fresh "$TRIP_CACHE" "$now"; then
        IFS=' ' read -r _ct kernel_trip KERNEL_TRIP_KIND KERNEL_TRIP_ZONE KERNEL_TRIP_INDEX < "$TRIP_CACHE" 2>/dev/null
        tw_is_uint "$kernel_trip" || kernel_trip=0
        [ -n "$KERNEL_TRIP_KIND" ] || KERNEL_TRIP_KIND=none
    else
        kernel_trip=0
        KERNEL_TRIP_KIND="none"
        KERNEL_TRIP_ZONE=""
        KERNEL_TRIP_INDEX=""
        if tw_read_kernel_trip_c 2>/dev/null; then
            kernel_trip=$OUT_TRIP_C
            KERNEL_TRIP_KIND=$OUT_TRIP_KIND
            KERNEL_TRIP_ZONE=$OUT_TRIP_ZONE
            KERNEL_TRIP_INDEX=$OUT_TRIP_INDEX
        fi
        _ttmp="$TRIP_CACHE.tmp.$$"
        if printf '%s %s %s %s %s\n' "$now" "$kernel_trip" "$KERNEL_TRIP_KIND" "$KERNEL_TRIP_ZONE" "$KERNEL_TRIP_INDEX" > "$_ttmp" 2>/dev/null; then
            mv -f "$_ttmp" "$TRIP_CACHE" 2>/dev/null || rm -f "$_ttmp" 2>/dev/null
        else
            rm -f "$_ttmp" 2>/dev/null
        fi
    fi

    cjson=""
    _gov_first=""
    _gov_same=1
    _targets=""
    if [ -s "$STATE" ]; then
        _targets=$(sed -n 's/.*"target":\[\([^]]*\)\].*/\1/p' "$STATE" 2>/dev/null | head -n 1)
    fi
    ci=0
    while [ "$ci" -lt "$CL_COUNT" ]; do
        eval "_cpu=\$CL_CPU_$ci"
        eval "_cpus=\$CL_CPUS_$ci"
        eval "_node=\$CL_NODE_$ci"
        eval "_absmax=\$CL_MAX_$ci"
        eval "_cceil=\$CL_CEIL_$ci"
        is_uint "$_absmax" || _absmax=0
        is_uint "$_cceil" || _cceil=0
        _eff=$_cceil
        if [ "$WALL_OFF" = 1 ]; then
            _eff=$_absmax
        elif [ "$_eff_boost" = 1 ]; then
            _eff=$_absmax
        fi
        s_cur=""; s_max=""; s_min=""; s_gov=""
        IFS= read -r s_cur < "$_node/scaling_cur_freq" 2>/dev/null || :
        IFS= read -r s_max < "$_node/scaling_max_freq" 2>/dev/null || :
        IFS= read -r s_min < "$_node/scaling_min_freq" 2>/dev/null || :
        IFS= read -r s_gov < "$_node/scaling_governor" 2>/dev/null || :
        is_uint "$s_cur" || s_cur=0
        is_uint "$s_max" || s_max=0
        is_uint "$s_min" || s_min=0
        sanitize "$s_gov"; s_gov=$OUT_STR
        if [ -z "$_gov_first" ]; then
            _gov_first=$s_gov
        elif [ "$s_gov" != "$_gov_first" ]; then
            _gov_same=0
        fi
        _cpus=$(printf '%s' "$_cpus" | tr ' ' ',')
        if [ "$ci" -gt 0 ]; then cjson="$cjson,"; fi
        _target_req=$(printf '%s' "$_targets" | cut -d, -f$(( ci + 1 )) 2>/dev/null)
        is_uint "$_target_req" || _target_req=0
        cjson="$cjson{\"cpu\":$_cpu,\"cpus\":\"$_cpus\",\"cur\":$s_cur,\"max\":$s_max,\"min\":$s_min,\"ceil\":$_eff,\"base_ceil\":$_cceil,\"abs_max\":$_absmax,\"requested\":$_target_req,\"gov\":\"$s_gov\"}"
        ci=$(( ci + 1 ))
    done

    # cpu_limit_detected：与 components/diagnostics 同一判定
    compute_limit_flag "$cool"

    _gov_lock=0
    if [ "$_gov_same" = 1 ] && [ "$_gov_first" = "powersave" ]; then _gov_lock=1; fi
    _auto_gov=1
    [ -e "$DIR/no_auto_gov" ] && _auto_gov=0
    _manual=0
    [ -e "$MANUAL_FILE" ] && _manual=1
    _user_off=0
    [ -e "$DIR/wall_off_user" ] && _user_off=1
    _off_reason=""
    if [ "$WALL_OFF" = 1 ]; then
        if [ "$_user_off" = 1 ] || [ "$_manual" = 1 ]; then
            _off_reason="user"
        else
            _off_reason="safety"
        fi
    fi
    _loop=0
    [ "$WATCHDOG_LOOP" = 1 ] && _loop=1
    _state_out="$state"
    if [ "$WALL_OFF" = 1 ] && [ "$_manual" = 0 ] && [ "$_user_off" = 0 ]; then _state_out="manual"; fi
    printf '{"ts":%s,"version":"%s","locale":"%s","wall":%s,"wall_min":%s,"wall_max":%s,"release":%s,"interval":%s,"interval_ms":%s,"strength":%s,"time_ms":%s,"kp":%s,"ki":%s,"kd":%s,"algo":"%s","margin":%s,"target":%s,"test_boost":%s,"test_wall":%s,"effective_wall":%s,"effective_target":%s,"boost":%s,"wall_off":%s,"manual_enabled":%s,"off_reason":"%s","user_off":%s,"preflight":{"safe":%s,"reason":"%s","detail":"%s","ts":%s,"profile":"%s","unexpected_zones":"%s","unexpected_cooling":"%s","unexpected_limiters":"%s","warnings":"%s"},"startup_loop":%s,"daemon_exit":"%s","external_thermal":%s,"cpu_limit_detected":%s,"daemon":%s,"watchdog":%s,"sensor":%s,"sensor_kind":"%s","cool":%s,"cpu_temp":%s,"kernel_trip_c":%s,"kernel_trip_kind":"%s","kernel_trip_zone":"%s","kernel_trip_index":"%s","state":"%s","governor":"%s","governor_locked":%s,"auto_gov":%s,"device":{"soc":"%s","model":"%s","vendor":"%s","brand":"%s"},"props":{"soc":"%s","manufacturer":"%s","brand":"%s","model":"%s","incremental":"%s"},"clusters":[%s],"zones":[%s]}\n' \
        "$now" "$VER" "$LOCALE" "$WALL_C" "$MIN_WALL" "$MAX_WALL" "$RELEASE_C" "$INTERVAL" "$INTERVAL_MS" "$STRENGTH" "$TIME_MS" "$KP" "$KI" "$KD" "$ALGO" "$MARGIN_C" "$TARGET_C" "$TEST_BOOST" "$TEST_WALL" "$_eff_wall" "$_eff_target" "$BOOST" "$WALL_OFF" "$_manual" "$_off_reason" "$_user_off" "$PREFLIGHT_SAFE" "$PREFLIGHT_REASON" "$PREFLIGHT_DETAIL" "$LAST_PREFLIGHT" "$PREFLIGHT_PROFILE" "$PREFLIGHT_UNEXPECTED_ZONES" "$PREFLIGHT_UNEXPECTED_COOLING" "$PREFLIGHT_UNEXPECTED_LIMITERS" "$PREFLIGHT_WARNINGS" "$_loop" "$DAEMON_EXIT_REASON" "$PROC_EXTERNAL" "$CUR_OVER_REQUEST" "$daemon" "$wd" "$_valid" "$CPU_ZONE_KIND" "$cool" "$tc" "$kernel_trip" "$KERNEL_TRIP_KIND" "$KERNEL_TRIP_ZONE" "$KERNEL_TRIP_INDEX" "$_state_out" "$_gov_first" "$_gov_lock" "$_auto_gov" "$DEV_SOC" "$DEV_MODEL" "$DEV_VENDOR" "$DEV_BRAND" "$PROP_SOC" "$PROP_MANUFACTURER" "$PROP_BRAND" "$PROP_MODEL" "$PROP_INCREMENTAL" "$cjson" "$zjson"
    ;;

set)
    wall=$2
    if ! tw_parse_uint "$wall"; then
        printf '{"ok":false,"err":"bad_wall","min":%s,"max":%s}\n' "$MIN_WALL" "$MAX_WALL"
        exit 0
    fi
    wall=$OUT_NUM
    if [ "$wall" -lt "$MIN_WALL" ] || [ "$wall" -gt "$MAX_WALL" ]; then
        printf '{"ok":false,"err":"out_of_range","min":%s,"max":%s}\n' "$MIN_WALL" "$MAX_WALL"
        exit 0
    fi
    rel=$(( wall - 10 ))
    [ "$rel" -lt 40 ] && rel=40
    WALL_C=$wall
    RELEASE_C=$rel
    if write_cfg; then
        target_temp
        printf '{"ok":true,"wall":%s,"release":%s,"target":%s}\n' "$wall" "$rel" "$TARGET_C"
    else
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

set-interval)
    ms=$2
    if ! tw_parse_uint "$ms"; then
        printf '{"ok":false,"err":"bad_interval","min":%s,"max":%s}\n' "$MIN_INTERVAL_MS" "$MAX_INTERVAL_MS"
        exit 0
    fi
    ms=$OUT_NUM
    if [ "$ms" -lt "$MIN_INTERVAL_MS" ] || [ "$ms" -gt "$MAX_INTERVAL_MS" ]; then
        printf '{"ok":false,"err":"out_of_range","min":%s,"max":%s}\n' "$MIN_INTERVAL_MS" "$MAX_INTERVAL_MS"
        exit 0
    fi
    INTERVAL_MS=$ms
    INTERVAL=$(( (ms + 999) / 1000 ))
    if write_cfg; then
        printf '{"ok":true,"interval_ms":%s}\n' "$ms"
    else
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

set-strength)
    st=$2
    if ! tw_parse_uint "$st"; then
        printf '{"ok":false,"err":"bad_strength","min":0,"max":100}\n'
        exit 0
    fi
    st=$OUT_NUM
    if [ "$st" -gt 100 ]; then
        echo '{"ok":false,"err":"out_of_range","min":0,"max":100}'
        exit 0
    fi
    STRENGTH=$st
    if write_cfg; then
        printf '{"ok":true,"strength":%s}\n' "$st"
    else
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

set-pid)
    key=$2
    val=$3
    if ! tw_parse_uint "$val"; then
        echo '{"ok":false,"err":"bad_pid_value"}'
        exit 0
    fi
    val=$OUT_NUM
    case "$key" in
        target)
            _tmin=$(( WALL_C - 10 ))
            _tmax=$(( WALL_C - 1 ))
            if [ "$val" -lt "$_tmin" ] || [ "$val" -gt "$_tmax" ]; then
                printf '{"ok":false,"err":"out_of_range","min":%s,"max":%s}\n' "$_tmin" "$_tmax"
                exit 0
            fi
            MARGIN_C=$(( WALL_C - val ))
            ;;
        kp)
            if [ "$val" -gt 300 ]; then echo '{"ok":false,"err":"out_of_range","min":0,"max":300}'; exit 0; fi
            KP=$val
            ;;
        ki)
            if [ "$val" -gt 200 ]; then echo '{"ok":false,"err":"out_of_range","min":0,"max":200}'; exit 0; fi
            KI=$val
            ;;
        kd)
            if [ "$val" -gt 200 ]; then echo '{"ok":false,"err":"out_of_range","min":0,"max":200}'; exit 0; fi
            KD=$val
            ;;
        strength)
            if [ "$val" -gt 100 ]; then echo '{"ok":false,"err":"out_of_range","min":0,"max":100}'; exit 0; fi
            STRENGTH=$val
            ;;
        time)
            if [ "$val" -gt 2000 ]; then echo '{"ok":false,"err":"out_of_range","min":0,"max":2000}'; exit 0; fi
            TIME_MS=$val
            ;;
        knee|floor)
            echo '{"ok":false,"err":"retired_param"}'
            exit 0
            ;;
        *)
            echo '{"ok":false,"err":"bad_pid_key"}'
            exit 0
            ;;
    esac
    if write_cfg; then
        target_temp
        printf '{"ok":true,"target":%s,"margin":%s,"kp":%s,"ki":%s,"kd":%s,"strength":%s,"time_ms":%s}\n' \
            "$TARGET_C" "$MARGIN_C" "$KP" "$KI" "$KD" "$STRENGTH" "$TIME_MS"
    else
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

reset-pid)
    MARGIN_C=$DEFAULT_MARGIN_C
    KP=$DEFAULT_KP
    KI=$DEFAULT_KI
    KD=$DEFAULT_KD
    STRENGTH=$DEFAULT_STRENGTH
    TIME_MS=$DEFAULT_TIME_MS
    if write_cfg; then
        target_temp
        printf '{"ok":true,"target":%s,"margin":%s,"kp":%s,"ki":%s,"kd":%s,"strength":%s,"time_ms":%s}\n' \
            "$TARGET_C" "$MARGIN_C" "$KP" "$KI" "$KD" "$STRENGTH" "$TIME_MS"
    else
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

reset-temps)
    MARGIN_C=$DEFAULT_MARGIN_C
    if write_cfg; then
        target_temp
        printf '{"ok":true,"target":%s,"margin":%s}\n' \
            "$TARGET_C" "$MARGIN_C"
    else
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

repair-governor)
    if tw_repair_governor; then
        printf '{"ok":true,"changed":%s,"governor":"%s","min_restored":%s,"max_restored":%s}\n' \
            "$OUT_GOV_CHANGED" "$OUT_GOV_NAME" "$OUT_GOV_MIN" "$OUT_GOV_MAX"
    else
        echo '{"ok":false,"err":"governor_repair_failed"}'
    fi
    ;;

set-autogov)
    v=$2
    case "$v" in
        on|1)
            rm -f "$DIR/no_auto_gov" 2>/dev/null
            if [ -e "$DIR/no_auto_gov" ]; then
                echo '{"ok":false,"err":"remove_failed"}'
            else
                wake_daemon
                echo '{"ok":true,"auto_gov":1}'
            fi
            ;;
        off|0)
            if : > "$DIR/no_auto_gov" 2>/dev/null; then
                wake_daemon
                echo '{"ok":true,"auto_gov":0}'
            else
                echo '{"ok":false,"err":"write_failed"}'
            fi
            ;;
        *)
            echo '{"ok":false,"err":"bad_autogov_switch"}'
            ;;
    esac
    ;;

set-wall)
    v=$2
    case "$v" in
        on|1)
            rm -f "$WALL_OFF_FILE" 2>/dev/null
            if [ -e "$WALL_OFF_FILE" ]; then
                echo '{"ok":false,"err":"remove_failed"}'
            else
                rm -f "$DIR/wall_off_user" "$DIR/wall_off_reason" 2>/dev/null
                : > "$MANUAL_FILE" 2>/dev/null
                rm -f "$LOOP_FILE" "$RECENT_FILE" 2>/dev/null
                wake_daemon
                echo '{"ok":true,"wall_off":0}'
            fi
            ;;
        off|0)
            if test_running; then
                echo '{"ok":false,"err":"test_running"}'
                exit 0
            fi
            if : > "$WALL_OFF_FILE" 2>/dev/null; then
                : > "$DIR/wall_off_user" 2>/dev/null
                printf 'user\n' > "$DIR/wall_off_reason" 2>/dev/null
                rm -f "$TEST_BOOST_FILE" "$TEST_WALL_FILE" 2>/dev/null
                # D5 互斥：关闭墙同时退出高性能模式（含遗留 unlock 标记）
                rm -f "$BOOST_FILE" "$LEGACY_UNLOCK_FILE" 2>/dev/null
                release_all_max
                wake_daemon
                echo '{"ok":true,"wall_off":1,"off_reason":"user","boost":0}'
            else
                echo '{"ok":false,"err":"write_failed"}'
            fi
            ;;
        *)
            echo '{"ok":false,"err":"bad_wall_switch"}'
            ;;
    esac
    ;;

set-boost|set-unlock)
    v=$2
    case "$v" in
        on|1)
            if [ -e "$WALL_OFF_FILE" ]; then
                echo '{"ok":false,"err":"wall_off"}'
                exit 0
            fi
            if : > "$BOOST_FILE" 2>/dev/null; then
                rm -f "$LEGACY_UNLOCK_FILE" 2>/dev/null
                wake_daemon
                printf '{"ok":true,"boost":1,"unlock":1}\n'
            else
                echo '{"ok":false,"err":"write_failed"}'
            fi
            ;;
        off|0)
            rm -f "$BOOST_FILE" "$LEGACY_UNLOCK_FILE" 2>/dev/null
            if [ -e "$BOOST_FILE" ] || [ -e "$LEGACY_UNLOCK_FILE" ]; then
                echo '{"ok":false,"err":"remove_failed"}'
            else
                wake_daemon
                echo '{"ok":true,"boost":0,"unlock":0}'
            fi
            ;;
        *)
            echo '{"ok":false,"err":"bad_boost"}'
            ;;
    esac
    ;;

set-algo)
    a=$2
    case "$a" in
        pid|legacy) ;;
        *) echo '{"ok":false,"err":"bad_algo"}'; exit 0 ;;
    esac
    _tmp="$ALGO_FILE.tmp.$$"
    if printf '%s\n' "$a" > "$_tmp" 2>/dev/null && \
       mv -f "$_tmp" "$ALGO_FILE" 2>/dev/null; then
        wake_daemon
        printf '{"ok":true,"algo":"%s"}\n' "$a"
    else
        rm -f "$_tmp" 2>/dev/null
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

test-start)
    if ! daemon_running; then
        echo '{"ok":false,"err":"daemon_down"}'
        exit 0
    fi
    if [ -e "$WALL_OFF_FILE" ]; then
        echo '{"ok":false,"err":"wall_off"}'
        exit 0
    fi
    if test_running; then
        echo '{"ok":false,"err":"already_running"}'
        exit 0
    fi
    if [ ! -f "$TEST_SCRIPT" ]; then
        echo '{"ok":false,"err":"no_test_script"}'
        exit 0
    fi
    # 清旧结果/标记/残留 pid
    rm -f "$TEST_RESULT" "$TEST_RESULT.tmp" "$TEST_STATUS" "$TEST_STATUS.tmp" "$TEST_LOAD" "$TEST_PID" \
          "$TEST_BOOST_FILE" "$TEST_WALL_FILE" 2>/dev/null
    # test.log 太大时截断，避免无限增长（正常由 thermal_test.sh 自身也会检查）
    if [ -f "$TEST_LOG" ]; then
        _lsz=$(wc -c < "$TEST_LOG" 2>/dev/null)
        case "$_lsz" in
            ''|*[!0-9]*) ;;
            *) [ "$_lsz" -gt 131072 ] && : > "$TEST_LOG" 2>/dev/null ;;
        esac
    fi
    if command -v nohup >/dev/null 2>&1; then
        nohup sh "$TEST_SCRIPT" >> "$TEST_LOG" 2>&1 &
    else
        sh "$TEST_SCRIPT" >> "$TEST_LOG" 2>&1 &
    fi
    tp=$!
    echo "$tp" > "$TEST_PID" 2>/dev/null
    printf '{"ok":true,"started":true,"pid":%s}\n' "$tp"
    ;;

test-stop)
    was=0
    _st=""
    if [ -s "$TEST_STATUS" ]; then _st=$(cat "$TEST_STATUS" 2>/dev/null); fi
    if test_running; then
        was=1
        kill "$OUT_PID" 2>/dev/null
        _i=0
        while [ "$_i" -lt 20 ]; do
            test_running || break
            sleep 0.2
            _i=$(( _i + 1 ))
        done
        if test_running; then kill -9 "$OUT_PID" 2>/dev/null; fi
    fi
    kill_load_pids
    if [ "$was" = 1 ] && [ ! -s "$TEST_RESULT" ]; then
        _epoch=$(date +%s 2>/dev/null)
        case "$_epoch" in ''|*[!0-9]*) _epoch=0 ;; esac
        # 从 test.status 尽力回收已采到的数据（缺失/非法用默认值）；取消结果与
        # write_result 保持同一 schema（40 个占位；boost_max/boost_abs/samples 原样保留）。
        _cw=""; _cow=""; _cpc=""; _cfc=""; _ccr=""; _cms=""; _cpy=""; _cfr=""; _cel=""; _csc=""
        _cbo=""; _cbr=""; _cgl=""; _cwr=""; _ckr=""; _csm=""; _wrr=""
        _cmax=""; _csamp=""; _cbmax=""; _cbabs=""; _catt=""; _ctemp=""; _cpcx=""; _cowc=""
        _cglock=""; _csc2=""
        if [ -n "$_st" ]; then
            json_num_field "$_st" wall; _cw=$OUT_JN
            json_num_field "$_st" original_wall; _cow=$OUT_JN
            json_num_field "$_st" peak_c; _cpc=$OUT_JN
            json_num_field "$_st" temp_c; _cfc=$OUT_JN
            json_num_field "$_st" crossed; _ccr=$OUT_JN
            json_num_field "$_st" control_ms; _cms=$OUT_JN
            json_num_field "$_st" recover_ms; _cpy=$OUT_JN
            json_num_field "$_st" freq_release_ms; _cfr=$OUT_JN
            json_num_field "$_st" elapsed_ms; _cel=$OUT_JN
            json_num_field "$_st" sample_count; _csc=$OUT_JN
            json_num_field "$_st" boost_ok; _cbo=$OUT_JN
            json_num_field "$_st" governor_locked; _cgl=$OUT_JN
            json_num_field "$_st" wall_reduced; _cwr=$OUT_JN
            json_num_field "$_st" kernel_trip_c; _ckr=$OUT_JN
            json_num_field "$_st" boost_attempts; _catt=$OUT_JN
            json_num_field "$_st" boost_temp; _ctemp=$OUT_JN
            json_num_field "$_st" post_control_max_c; _cpcx=$OUT_JN
            json_num_field "$_st" over_wall_after_control; _cowc=$OUT_JN
            json_arr_field "$_st" max; _cmax=$OUT_JA
            json_arr_field "$_st" boost_max; _cbmax=$OUT_JA
            json_arr_field "$_st" boost_abs; _cbabs=$OUT_JA
            # samples 是数组的数组且固定在对象末尾：取 "samples":[ 之后到末尾 ]} 之前
            _csamp=$(printf '%s' "$_st" | sed -n 's/.*"samples":\[\(.*\)\]}[ \t]*$/\1/p' 2>/dev/null)
            case "$_csamp" in
                *'"'*|*'}'*|*'{'*) _csamp="" ;;
            esac
            extract_json_str "$_st" boost_reason; _cbr=$OUT_JS
            extract_json_str "$_st" test_mode; _csm=$OUT_JS
            extract_json_str "$_st" wall_reduced_reason; _wrr=$OUT_JS
        fi
        [ -n "$_cw" ] || _cw=$WALL_C
        [ -n "$_cow" ] || _cow=$_cw
        [ -n "$_cpc" ] || _cpc=0
        [ -n "$_cfc" ] || _cfc=0
        [ -n "$_ccr" ] || _ccr=0
        [ -n "$_cms" ] || _cms=-1
        [ -n "$_cpy" ] || _cpy=-1
        [ -n "$_cfr" ] || _cfr=-1
        [ -n "$_cel" ] || _cel=0
        [ -n "$_csc" ] || _csc=0
        [ -n "$_cbo" ] || _cbo=0
        [ -n "$_cgl" ] || _cgl=0
        [ -n "$_cwr" ] || _cwr=0
        [ -n "$_ckr" ] || _ckr=0
        [ -n "$_catt" ] || _catt=0
        [ -n "$_ctemp" ] || _ctemp=0
        [ -n "$_cpcx" ] || _cpcx=0
        [ -n "$_cowc" ] || _cowc=0
        [ -n "$_csm" ] || _csm=independent
        _dnow=0
        daemon_running && _dnow=1
        if [ "$_cwr" = 1 ]; then _cscope="reduced_wall_70"; else _cscope="user_wall"; fi
        printf '{"running":false,"ts":%s,"verdict":"cancelled","reason":"用户停止测试","advice":"如需验证请重新开始测试。","wall":%s,"original_wall":%s,"controller":"test_wall","start_c":0,"peak_c":%s,"final_c":%s,"crossed":%s,"control_ms":%s,"recover_ms":%s,"freq_release_ms":%s,"recover_after_stop_ms":-1,"stop_ms":-1,"elapsed_ms":%s,"duration_target_ms":%s,"complete":0,"interrupted":1,"sample_count":%s,"daemon":%s,"already_min":0,"safety_abort":0,"cores":0,"boost_ok":%s,"boost_reason":"%s","governor_locked":%s,"test_mode":"%s","pid_active_during_test":0,"boost_attempts":%s,"boost_temp":%s,"boost_max":[%s],"boost_abs":[%s],"wall_reduced":%s,"wall_reduced_reason":"%s","kernel_trip_c":%s,"post_control_max_c":%s,"over_wall_after_control":%s,"verdict_scope":"%s","samples":[%s]}\n' \
            "$_epoch" "$_cw" "$_cow" "$_cpc" "$_cfc" "$_ccr" "$_cms" "$_cpy" "$_cfr" "$_cel" "$TEST_DURATION_MS" "$_csc" "$_dnow" "$_cbo" "$_cbr" "$_cgl" "$_csm" "$_catt" "$_ctemp" "$_cbmax" "$_cbabs" "$_cwr" "$_wrr" "$_ckr" "$_cpcx" "$_cowc" "$_cscope" "$_csamp" > "$TEST_RESULT.tmp.$$" 2>/dev/null && \
            mv -f "$TEST_RESULT.tmp.$$" "$TEST_RESULT" 2>/dev/null
        rm -f "$TEST_RESULT.tmp.$$" 2>/dev/null
    fi
    rm -f "$TEST_LOAD" "$TEST_PID" "$TEST_STATUS" "$TEST_STATUS.tmp" "$TEST_BOOST_FILE" "$TEST_WALL_FILE" 2>/dev/null
    printf '{"ok":true,"stopped":%s}\n' "$was"
    ;;

test-status)
    if [ -s "$TEST_RESULT" ]; then
        cat "$TEST_RESULT" 2>/dev/null
    elif test_running; then
        if [ -s "$TEST_STATUS" ]; then
            cat "$TEST_STATUS" 2>/dev/null
        else
            echo '{"running":true,"phase":"starting"}'
        fi
    elif [ -f "$TEST_STATUS" ]; then
        echo '{"running":false,"verdict":"error","reason":"测试进程异常退出","advice":"请重新测试；把 test.log 发给开发者。"}'
    else
        echo '{"running":false,"verdict":"none"}'
    fi
    ;;

components)
    now=$(date +%s 2>/dev/null)
    ts_ok "$now" || now=0
    # components 仍实时扫描外部进程（不读 external.cache）；cool 与 status 共用缓存
    scan_external_thermal
    read_cool_flag "$now"
    compute_limit_flag "$CUR_COOL"
    echo "=== 用户态安卓温控墙 v$VER ==="
    echo "wall=$WALL_C release=$RELEASE_C margin=$MARGIN_C target=$TARGET_C strength=$STRENGTH time_ms=$TIME_MS kp=$KP ki=$KI kd=$KD algo=$ALGO boost=$BOOST wall_off=$WALL_OFF interval_ms=$INTERVAL_MS test_boost=$TEST_BOOST test_wall=$TEST_WALL"
    echo "manual_enabled=$([ -e "$MANUAL_FILE" ] && echo 1 || echo 0) preflight_safe=$PREFLIGHT_SAFE preflight_reason=$PREFLIGHT_REASON startup_loop=$WATCHDOG_LOOP daemon_exit=$DAEMON_EXIT_REASON external_thermal=$PROC_EXTERNAL cpu_limit_detected=$CUR_OVER_REQUEST"
    echo "device=$DEV_SOC model=$DEV_MODEL vendor=$DEV_VENDOR brand=$DEV_BRAND clusters=$CL_COUNT zone_kind=$CPU_ZONE_KIND"
    echo "props: soc=$PROP_SOC manufacturer=$PROP_MANUFACTURER brand=$PROP_BRAND model=$PROP_MODEL incremental=$PROP_INCREMENTAL"
    echo "boot props: fingerprint=$PROP_BOOT_FINGERPRINT build_fingerprint=$PROP_BUILD_FINGERPRINT hardware=$PROP_BOOT_HARDWARE sku=$PROP_BOOT_SKU vendor_incremental=$PROP_VENDOR_INCREMENTAL"
    echo "device info attrs: manufacturer=$DEV_MANUFACTURER product_model=$DEV_PRODUCT_MODEL boot_hash=$DEV_BOOT_HASH"
    echo "kernel: version=$KERNEL_VER cmdline=$KERNEL_CMD"
    echo "preflight.json:"
    if [ -s "$PREFLIGHT_FILE" ]; then
        head -c 4000 "$PREFLIGHT_FILE" 2>/dev/null
        echo
    else
        echo "(none)"
    fi
    echo "preflight.stderr:"
    if [ -s "$DIR/preflight.stderr" ]; then
        tail -n 20 "$DIR/preflight.stderr" 2>/dev/null
    else
        echo "(none)"
    fi
    echo "external/related names:$PROC_NAMES"
    echo "external pids:$COMP_PROC_STATE related pids:$COMP_PROC_NAMES"
    read_pid "$PIDFILE"
    if pid_alive "$OUT_PID" "thermal_daemon.sh"; then
        echo "daemon=$OUT_PID (running)"
    else
        echo "daemon=${OUT_PID:-none} (not running)"
    fi
    read_pid "$WDPID"
    if pid_alive "$OUT_PID" "thermal_watchdog.sh"; then
        echo "watchdog=$OUT_PID (running)"
    else
        echo "watchdog=${OUT_PID:-none} (not running)"
    fi
    echo
    echo "=== clusters (auto-detected) ==="
    ci=0
    while [ "$ci" -lt "$CL_COUNT" ]; do
        eval "_cpu=\$CL_CPU_$ci"
        eval "_cpus=\$CL_CPUS_$ci"
        eval "_node=\$CL_NODE_$ci"
        eval "_absmax=\$CL_MAX_$ci"
        eval "_amin=\$CL_MIN_$ci"
        eval "_cceil=\$CL_CEIL_$ci"
        eval "_avalid=\$CL_ABS_VALID_$ci"
        # D6：与 status 同一口径（wall_off / boost / test_boost 都用 abs_max）
        if [ "$WALL_OFF" = 1 ] || [ "$BOOST" = 1 ] || [ "$TEST_BOOST" = 1 ]; then _eff=$_absmax; else _eff=$_cceil; fi
        echo "cluster$ci cpu=$_cpu cpus=[$_cpus] abs_max=$_absmax abs_valid=$_avalid abs_min=$_amin cfg_ceil=$_cceil eff_ceil=$_eff"
        ci=$(( ci + 1 ))
    done
    echo
    echo "=== cpufreq ==="
    ci=0
    while [ "$ci" -lt "$CL_COUNT" ]; do
        eval "_cpu=\$CL_CPU_$ci"
        eval "_node=\$CL_NODE_$ci"
        gov=""; cur=""; mx=""; mn=""; imax=""; imin=""
        IFS= read -r gov < "$_node/scaling_governor" 2>/dev/null || :
        IFS= read -r cur < "$_node/scaling_cur_freq" 2>/dev/null || :
        IFS= read -r mx < "$_node/scaling_max_freq" 2>/dev/null || :
        IFS= read -r mn < "$_node/scaling_min_freq" 2>/dev/null || :
        IFS= read -r imax < "$_node/cpuinfo_max_freq" 2>/dev/null || :
        IFS= read -r imin < "$_node/cpuinfo_min_freq" 2>/dev/null || :
        echo "cpu$_cpu gov=$gov cur=$cur max=$mx min=$mn cpuinfo_max=$imax cpuinfo_min=$imin"
        ci=$(( ci + 1 ))
    done
    echo

    echo "=== cooling devices ==="
    _cpu_cool=""
    for c in "$SYS"/class/thermal/cooling_device*; do
        [ -d "$c" ] || continue
        cn=${c##*/}
        ty=""
        cur=""
        mx=""
        IFS= read -r ty < "$c/type" 2>/dev/null || :
        IFS= read -r cur < "$c/cur_state" 2>/dev/null || :
        IFS= read -r mx < "$c/max_state" 2>/dev/null || :
        echo "$cn type=$ty cur=${cur:-?}/${mx:-?}"
        case "$ty" in
            cpufreq-cpu*|cpu-cluster*)
                case "$cur" in
                    ''|*[!0-9]*) ;;
                    *) [ "$cur" -gt 0 ] && _cpu_cool="$_cpu_cool ${ty}=${cur}/${mx}" ;;
                esac
                ;;
        esac
    done
    echo

    echo "=== CPU zones trips ==="
    _lows=0
    _lowex=""
    _seen_types=""
    for zf in $CPU_ZONES; do
        zd=${zf%/temp}
        ty=""
        IFS= read -r ty < "$zd/type" 2>/dev/null || :
        case " $_seen_types " in *" $ty "*) continue ;; esac
        _seen_types="$_seen_types $ty"
        t=""
        IFS= read -r t < "$zf" 2>/dev/null || :
        to_c "$t" && _tstr="${OUT_C}C" || _tstr="?"
        _zpath=${zd##*/thermal_zone}
        _zgov=""
        [ -r "$zd/governor" ] && IFS= read -r _zgov < "$zd/governor" 2>/dev/null
        echo "[$ty] zone=$_zpath governor=${_zgov:-unknown} temp=$_tstr"
        for tp in "$zd"/trip_point_*_temp; do
            [ -f "$tp" ] || continue
            _idx=${tp##*trip_point_}
            _idx=${_idx%_temp}
            _val=""
            IFS= read -r _val < "$tp" 2>/dev/null || :
            _tty=""
            IFS= read -r _tty < "${tp%_temp}_type" 2>/dev/null || :
            if to_c "$_val"; then
                echo "  trip$_idx=${OUT_C}C type=${_tty:-?}"
                tw_lower "$_tty"
                case "$OUT_LOWER" in
                    passive|*passive*)
                        if [ "$OUT_C" -lt "$WALL_C" ]; then
                            _lows=$(( _lows + 1 ))
                            [ -z "$_lowex" ] && _lowex="$ty=${OUT_C}C"
                        fi
                        ;;
                esac
            fi
        done
    done
    echo

    echo "=== kernel trip (selected) ==="
    if [ "$KERNEL_TRIP_KIND" != "none" ]; then
        echo "kernel_trip_c=$kernel_trip kind=$KERNEL_TRIP_KIND zone=thermal_zone$KERNEL_TRIP_ZONE trip$KERNEL_TRIP_INDEX (passive only; critical/reset ignored)"
    else
        echo "kernel_trip_c=0 kind=none (no passive trip found; critical/reset ignored)"
    fi
    echo

    echo "=== thermal related modules ==="
    if [ -r /proc/modules ]; then
        while IFS= read -r _l || [ -n "$_l" ]; do
            case "$_l" in
                *thermal*|*walt*|*cpufreq*|*msm_performance*)
                    echo "$_l"
                    ;;
            esac
        done < /proc/modules
    fi
    echo

    echo "=== related processes ==="
    ps -A -o PID,ARGS 2>/dev/null | \
        grep -E 'thermal-engine|thermal-service|mi_thermald|thermal_hal|perfservice|perf2-hal|performance-V1|sm8750\.tuner|thermal_daemon|thermal_watchdog' | \
        grep -v grep | head -20
    echo

    echo "=== thermal zone governor / class scan ==="
    for c in "$SYS"/class/thermal/cooling_device*; do
        [ -d "$c" ] || continue
        _cty=""
        _ccur=""
        IFS= read -r _cty < "$c/type" 2>/dev/null || :
        IFS= read -r _ccur < "$c/cur_state" 2>/dev/null || :
        case "$_cty" in
            *cpu*|*cluster*|*thermal-pause*|*hotplug*)
                echo "active-check $(basename "$c") type=$_cty state=${_ccur:-?}"
                ;;
        esac
    done
    echo

    echo "=== known performance / dangerous modules ==="
    for m in uperf encore thermal_restore_16; do
        if [ -d "${TW_MODS:-/data/adb/modules}/$m" ]; then
            if [ -e "${TW_MODS:-/data/adb/modules}/$m/disable" ]; then
                echo "$m: installed, disabled"
            else
                echo "$m: installed, ENABLED"
            fi
        else
            echo "$m: not installed"
        fi
    done
    echo

    echo "=== alerts ==="
    _alert=0
    if [ "$CL_COUNT" -eq 0 ]; then
        echo "[!] 未发现可用 cpufreq policy：请把本报告发给开发者以补充机型适配。"
        _alert=1
    fi
    if [ "$CPU_ZONE_KIND" = "none" ]; then
        echo "[!] 未发现 CPU 温度区（cpu-*/cpuN*/mtktscpu 或 cpuss 回退）：本模块不会写入频率。"
        _alert=1
    fi
    if [ "$_lows" -gt 0 ]; then
        echo "[!] $_lows 个 CPU passive trip 低于温度墙 ${WALL_C}C（例：$_lowex）。可能由系统或第三方调校程序动态写入；critical/reset trip 不计入。"
        _alert=1
    fi
    if [ -n "$_cpu_cool" ]; then
        echo "[!] 系统 cpufreq cooling 正在限频：$_cpu_cool（本模块会遵守，不会抬高）"
        _alert=1
    fi
    if [ "$WALL_OFF" = 1 ]; then
        echo "[!] 温控墙已关闭（wall_off）：本模块停止调节；系统自身温控仍生效。"
        _alert=1
    fi
    if [ "$BOOST" = 1 ]; then
        echo "[i] 高性能模式开启：请求各集群最高频，温度墙仍生效。"
    fi
    if [ "$CPU_ZONE_KIND" = "fallback" ]; then
        echo "[!] 未发现 CPU 专用结温区，正在使用 cpuss/soc 回退传感器；请把本报告发给开发者以补充机型支持。"
        _alert=1
    fi
    if [ -f "$DIR/web_server.sh" ]; then
        echo "[!] 旧版 web_server.sh 仍存在（将被 service.sh 清理）"
        _alert=1
    fi
    if [ -d "${TW_MODS:-/data/adb/modules}/thermal_restore_16" ] && [ ! -e "${TW_MODS:-/data/adb/modules}/thermal_restore_16/disable" ]; then
        echo "[!] thermal_restore_16 已启用：可能导致卡第二屏，请卸载后再测试本模块"
        _alert=1
    fi
    [ "$_alert" = 0 ] && echo "ok"
    echo
    ;;

update-check)
    update_check
    ;;

update-status)
    update_status
    ;;

update-download)
    update_download
    ;;

diagnostics)
    # 运行期实时预检：刷新 preflight-live.json，并让 fix guidance 用真实 reason/detail
    run_preflight_now
    echo "=== diagnostic single report v$VER ==="
    scan_external_thermal
    read_cool_flag "$(date +%s 2>/dev/null)"
    compute_limit_flag "$CUR_COOL"
    collect_compat_diag
    if [ -s "$PREFLIGHT_FILE" ]; then
        echo "### preflight ###"
        head -c 4000 "$PREFLIGHT_FILE" 2>/dev/null
        echo
    fi
    if [ -s "$PREFLIGHT_LIVE_FILE" ]; then
        echo "### preflight live ###"
        head -c 4000 "$PREFLIGHT_LIVE_FILE" 2>/dev/null
        echo
    fi
    echo "### status ###"
    sh "$0" status 2>/dev/null
    echo "### components ###"
    sh "$0" components 2>/dev/null
    echo "### log ###"
    sh "$0" log 2>/dev/null
    echo "### fix guidance ###"
    if [ "$PREFLIGHT_SAFE" = 0 ]; then
        _pr=$PREFLIGHT_CURRENT_REASON
        [ -z "$_pr" ] && _pr=$PREFLIGHT_REASON
        _pd=$PREFLIGHT_CURRENT_DETAIL
        if [ -z "$_pd" ]; then
            _pd=${PREFLIGHT_DETAIL:-see preflight.json}
        fi
        echo "preflight safe=0 reason=${_pr:-unknown} detail=$_pd; inspect preflight.json zones/clusters/cooling and fix discovery before auto-enable."
    fi
    if [ -e "$MANUAL_FILE" ]; then echo "manual_enabled=1 marker present; user confirmed safety mode."; fi
    if [ "$WATCHDOG_LOOP" = 1 ]; then echo "startup_loop=1 marker present; keep module wall_off and review daemon_recent.log/daemon.log before restart."; fi
    if [ "$DAEMON_EXIT_REASON" != "none" ]; then echo "last_daemon_exit=$DAEMON_EXIT_REASON; if signal/timeout was used by watchdog, verify timeout is not wrapping the long-running daemon."; fi
    echo "next: compare props/kernel with preflight cluster paths, zone types/cooling and cluster max-request observations."
    ;;

log)
    scan_external_thermal
    echo "=== preflight.json ==="
    if [ -s "$PREFLIGHT_FILE" ]; then cat "$PREFLIGHT_FILE" 2>/dev/null; else echo "(none)"; fi
    echo
    echo "=== daemon.log (last 60) ==="
    if [ -s "$LOG" ]; then
        tail -n 60 "$LOG" 2>/dev/null
    else
        echo "(empty)"
    fi
    echo
    echo "=== state.json ==="
    if [ -f "$STATE" ]; then
        cat "$STATE" 2>/dev/null
    else
        echo "(none)"
    fi
    echo
    echo "=== test.json ==="
    if [ -s "$TEST_RESULT" ]; then
        cat "$TEST_RESULT" 2>/dev/null
    else
        echo "(none)"
    fi
    echo
    echo "=== test.log (last 30) ==="
    if [ -s "$TEST_LOG" ]; then
        tail -n 30 "$TEST_LOG" 2>/dev/null
    else
        echo "(none)"
    fi
    echo
    echo "=== startup loop ==="
    if [ -e "$LOOP_FILE" ]; then echo "guard=1"; else echo "guard=0"; fi
    if [ -s "$RECENT_FILE" ]; then tail -n 12 "$RECENT_FILE" 2>/dev/null; else echo "(none)"; fi
    ;;

*)
    echo "usage: thermal_ctl.sh status|set <wall>|set-algo <pid|legacy>|set-boost <on|off>|set-wall <on|off>|set-interval <ms>|set-pid <target|kp|ki|kd|strength|time> <value>|reset-pid|reset-temps|repair-governor|set-autogov <on|off>|set-strength <0..100>|test-start|test-status|test-stop|components|log|diagnostics"
    ;;
esac
