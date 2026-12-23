#!/bin/bash
#===============================================================================
#  memguard.sh —— 系统内存与进程优先级监控告警工具
#
#  功能:
#    1. 采集 /proc/meminfo 中 MemTotal / MemAvailable, 计算内存使用率;
#    2. 采集指定进程 /proc/[pid]/status 中 VmRSS / VmSize / State;
#    3. 用 ps 观察 nice / priority, 支持 renice 调整并输出前后对比;
#    4. 内存使用率超过阈值时屏幕告警(可写入日志文件);
#    5. 固定间隔循环采集、采集次数控制、awk 一行统计与汇总;
#    6. v1.1.0: 结果图形化 —— 使用率/进程内存柱状条 + 历史走势图,
#       图形与具体数值同时展示, 颜色随阈值分级(绿/黄/红);
#    7. v1.1.0: -P 全进程动态监控视图 —— 一次遍历 /proc 采集全部活跃进程,
#       实时计算相邻采样差值的 CPU%, 终端全屏动态刷新(类 top, q 退出);
#    8. v1.2.0: -P 默认持续刷新直到 q(修复默认单帧闪退); 退出后最后一帧
#       保留在终端屏幕(普通屏原地刷新, 不再使用备用屏幕缓冲);
#       新增 -N NUM 仅显示内存/CPU 占用最多的前 NUM 个进程;
#    9. v1.2.1: 走势图自适应量程(按最近采样的最小~最大值归一, 小幅波动
#       也呈阶梯变化)、每 10 个采样分组空格、改用青色与柱状图区分,
#       并随图展示数值区间; 修复使用率 <1% 时百分比串被当作八进制的隐患。
#
#  用法: ./memguard.sh [选项]
#    -p PID    指定被监控的进程 PID (可选, 不指定则只监控系统内存)
#    -m NUM    内存使用率告警阈值, 单位 %, 1~100, 默认 80
#    -i SEC    循环采集间隔秒数(正数), 默认 3
#    -n NUM    采集次数, 0 表示无限循环, 默认 1
#    -r DELTA  对目标进程执行一次 renice, DELTA 为 nice 增量(默认 +5)
#    -t MB     由本工具自动创建测试子进程, 占用约 MB MB 内存(演示用)
#    -l FILE   将每次采集结果追加写入日志文件
#    -P        进入全进程动态监控视图(默认间隔 2s, 持续刷新直到 q; 忽略 -p/-t/-r/-l)
#    -N NUM    -P 模式仅显示内存/CPU 占用最多的前 NUM 个进程(默认按屏幕高度截取)
#    -h        显示帮助
#
#  示例:
#    ./memguard.sh -p 1234                      # 单次采集
#    ./memguard.sh -p 1234 -m 70 -n 5 -i 2      # 循环采集并告警
#    ./memguard.sh -p 1234 -r 10                # renice 前后对比
#    ./memguard.sh -t 80 -m 85 -l demo.log      # 自建测试进程+日志
#    ./memguard.sh -P -i 2                      # 全进程动态监控
#===============================================================================

VERSION="1.2.1"

#---------------- 全局默认参数 ----------------
INTERVAL=3          # 采集间隔(秒)
COUNT=1             # 采集次数(0=无限)
THRESHOLD=80        # 内存使用率告警阈值(%)
TARGET_PID=""       # 被监控进程 PID
HOG_MB=""           # -t: 自动创建的测试子进程内存占用(MB)
RENICE_DELTA=""     # -r: renice 增量
LOGFILE=""          # 日志文件
HOG_PID=""          # 子进程 PID(用于退出时清理)
SAMPLE_NO=0         # 当前采样序号
ALARM_CNT=0         # 告警次数
PROCS_MODE=0        # -P: 全进程监控视图
SORT_BY="rss"       # 进程视图排序键: rss | cpu
TOP_N=""            # -N: 仅显示前 N 个进程(空=按屏幕高度自动截取)
I_SET=0             # 用户是否显式传入 -i
N_SET=0             # 用户是否显式传入 -n
TTY_IO=0            # 终端是否可用于全屏交互
SCREEN_ON=0         # -P 视图是否已隐藏光标(退出时需恢复)
REFRESH_CNT=0       # 进程视图已刷新帧数
MEM_TOTAL_KB=0      # 系统 MemTotal(kB), 供百分比计算
MEM_AVAIL_KB=0      # 系统 MemAvailable(kB)
MEM_PCT="0.0"       # 内存使用率(%)
HISTORY_PCT=()      # 使用率历史(走势图, 最多保留 40 次)
declare -A PREV_J=() # 关联数组: pid -> 上次采样 CPU jiffies(算 CPU%)
CPU_DENOM10=1       # CPU% 分母 = 间隔(0.1s单位)*CLK_TCK*核数
TERM_LINES=24       # 终端行数
TERM_COLS=80        # 终端列数

#---------------- 颜色与图形常量 ----------------
RED=$'\e[1;31m'; GREEN=$'\e[1;32m'; CYAN=$'\e[1;36m'
YELLOW=$'\e[1;33m'; BOLD=$'\e[1m'; RESET=$'\e[0m'
BAR_FILL_C="████████████████████████████████████████████"   # 40 格实心块
BAR_EMPTY_C="░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░" # 40 格空心块
SPARK_BLOCKS="▁▂▃▄▅▆▇█"                                     # 迷你走势图字符

#---------------- 错误处理 ----------------
# die: 统一的报错出口, 输出到 stderr 并以非 0 状态退出
die() { printf '%s[错误]%s %s\n' "$RED" "$RESET" "$*" >&2; usage; exit 1; }

err() { printf '%s[错误]%s %s\n' "$RED" "$RESET" "$*" >&2; }

msg() { printf '%s\n' "$*"; }

usage() {
    cat <<EOF
用法: $(basename "$0") [选项]
  -p PID    指定被监控的进程 PID (可选, 不指定则只监控系统内存)
  -m NUM    内存使用率告警阈值, 单位 %, 取值 1~100, 默认 80
  -i SEC    循环采集间隔秒数, 默认 3
  -n NUM    采集次数, 0 表示无限循环, 默认 1
  -r DELTA  对目标进程执行一次 renice, DELTA 为 nice 增量(默认 +5)
  -t MB     自动创建测试子进程并占用约 MB MB 内存(演示用)
  -l FILE   将采集结果追加写入日志文件
  -P        全进程动态监控视图: 全屏类 top, 持续刷新直到按 q, 退出后
            最后一帧保留在终端; [s]切换按CPU排序 [r]立即刷新 (忽略 -p/-t/-r/-l)
  -N NUM    -P 模式仅显示内存/CPU 占用最多的前 NUM 个进程
            (默认按屏幕高度自动截取, 终端下最多为可容纳行数)
  -h        显示本帮助
示例: ./memguard.sh -p \$! -m 70 -n 3 -i 2 -r 10 -l demo.log
      ./memguard.sh -P -i 2
      ./memguard.sh -P -N 10 -i 1
EOF
}

#---------------- 子进程清理 ----------------
# cleanup: 由 trap 在退出/中断时调用, 负责:
#   1) 杀掉自动创建的测试子进程(-t 模式), 避免遗留后台进程;
#   2) 恢复终端(重新显示被隐藏的光标; 最后一帧保留在普通屏幕上);
#   3) 删除临时文件并给出结束提示。
cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    if [ -n "$HOG_PID" ] && kill -0 "$HOG_PID" 2>/dev/null; then
        kill "$HOG_PID" 2>/dev/null
        wait "$HOG_PID" 2>/dev/null
        msg "${CYAN}[清理]${RESET} 测试子进程 $HOG_PID 已终止"
    fi
    if [ "$SCREEN_ON" = 1 ]; then
        printf '\e[?25h'            # 重新显示光标(画面保留在普通屏幕)
        SCREEN_ON=0
    fi
    [ -f "$TMPFILE" ] && rm -f "$TMPFILE"
    [ $rc -eq 130 ] && msg "${YELLOW}[中断]${RESET} 收到 Ctrl+C, 采样已中止"
    exit $rc
}
trap cleanup EXIT INT TERM

#---------------- 图形工具 ----------------
# pct_to_tenths: "百分比字符串" -> "百分数×10" 的整数(纯 bash 算术, 避免浮点)
#   用 10# 强制十进制, 避免 "0.8" -> "08" 被 bash 当作八进制
pct_to_tenths() {
    local digits="${1//./}"
    [[ "$digits" =~ ^[0-9]+$ ]] || digits=0
    if [[ "$1" == *.* ]]; then printf '%s' $((10#$digits)); else printf '%s' $((10#${digits}0)); fi
}

# level_color: 依据百分比与阈值返回颜色(绿 <70%阈值 / 黄 ≥70%阈值 / 红 ≥阈值)
level_color() {
    local pct10=$(pct_to_tenths "$1") th10=$(( THRESHOLD * 10 ))
    if   (( pct10 >= th10 )); then printf '%s' "$RED"
    elif (( pct10 * 10 >= th10 * 7 )); then printf '%s' "$YELLOW"
    else printf '%s' "$GREEN"; fi
}

# bar: 生成柱状条 bar <百分比> [宽度(默认30)] [颜色(缺省按阈值分级)]
#   输出"实心块+空心块"并染色, 数值由调用方紧跟其后展示
bar() {
    local pct="$1" width="${2:-30}" color="${3:-}" filled
    local pct10=$(pct_to_tenths "$pct")
    [ -z "$color" ] && color=$(level_color "$pct")
    filled=$(( pct10 * width / 1000 ))
    (( filled > width )) && filled=$width
    (( filled < 0 )) && filled=0
    (( filled == 0 && pct10 > 0 )) && filled=1   # 有值但不足一格时至少画 1 格
    printf '%s%s%s%s' "$color" "${BAR_FILL_C:0:$filled}" "$RESET" \
        "${BAR_EMPTY_C:0:$(( width - filled ))}"
}

# sparkline: 把使用率历史渲染成 ▁▂▃▄▅▆▇█ 迷你走势图(每格一次采样)
#   - 自适应量程: 按 [历史最小值, 历史最大值] 归一, 小幅波动也能拉开阶梯变化
#     (固定 0~100% 刻度时, 使用率在同一档位内波动会连成一条平带);
#   - 每 10 个采样插入一个空格分组, 避免整行连成一片;
#   - 结果写入全局 HISTORY_BLOCKS 与量程 SPARK_MIN / SPARK_MAX。
#     注意: 不经命令替换返回(子 shell 会丢失全局变量), 调用方直接引用全局变量。
sparkline() {
    local v v10 min10="" max10="" span idx out="" i=0
    for v in "${HISTORY_PCT[@]}"; do
        v10=$(pct_to_tenths "$v")
        if [ -z "$min10" ] || (( v10 < min10 )); then min10=$v10; fi
        if [ -z "$max10" ] || (( v10 > max10 )); then max10=$v10; fi
    done
    SPARK_MIN="$((min10/10)).$((min10%10))"
    SPARK_MAX="$((max10/10)).$((max10%10))"
    span=$(( max10 - min10 ))
    for v in "${HISTORY_PCT[@]}"; do
        v10=$(pct_to_tenths "$v")
        if (( span <= 0 )); then
            out+="▄"                                   # 完全无波动: 画一条中线
        else
            idx=$(( (v10 - min10) * 7 / span )); (( idx > 7 )) && idx=7
            out+="${SPARK_BLOCKS:$idx:1}"
        fi
        i=$((i + 1))
        (( i % 10 == 0 )) && out+=" "
    done
    HISTORY_BLOCKS="$out"
}

# push_history: 追加一次使用率, 最多保留 40 次
push_history() {
    HISTORY_PCT+=("$1")
    (( ${#HISTORY_PCT[@]} > 40 )) && HISTORY_PCT=("${HISTORY_PCT[@]: -40}")
}

#---------------- /proc 信息读取 ----------------
# get_mem_field: 从 /proc/meminfo 取指定字段(单位 kB)
get_mem_field() { awk -v f="$1" '$1 == f":" {print $2}' /proc/meminfo; }

# mem_summary: 输出系统内存概要(含柱状条), 并把使用率写入全局 MEM_PCT
MEM_PCT=0
show_mem() {
    local total avail used used10
    total=$(get_mem_field MemTotal)
    avail=$(get_mem_field MemAvailable)
    [ -n "$total" ] && [ -n "$avail" ] || { err "无法读取 /proc/meminfo"; return 1; }
    MEM_TOTAL_KB=$total
    MEM_AVAIL_KB=$avail
    used=$(( total - avail ))
    used10=$(( used * 1000 / total ))
    MEM_PCT="$((used10/10)).$((used10%10))"
    push_history "$MEM_PCT"
    msg "${CYAN}[系统内存]${RESET} 来源: /proc/meminfo"
    msg "  MemTotal     : ${total} kB ($(( total / 1024 )) MB)"
    msg "  MemAvailable : ${avail} kB ($(( avail / 1024 )) MB)"
    msg "  已用内存     : ${used} kB ($(( used / 1024 )) MB)"
    msg "  内存使用率   : $(bar "$MEM_PCT") ${BOLD}${MEM_PCT}%${RESET} (阈值 ${THRESHOLD}%)"
}

# state_desc: 把 /proc/[pid]/status 中的状态缩写翻译成中文
state_desc() {
    case "$1" in
        R) echo "R (运行/就绪)" ;;
        S) echo "S (可中断睡眠)" ;;
        D) echo "D (不可中断睡眠)" ;;
        Z) echo "Z (僵尸进程)" ;;
        T) echo "T (暂停/被跟踪)" ;;
        *) echo "$1" ;;
    esac
}

# get_status_field: 从 /proc/[pid]/status 取指定行字段(去掉冒号后的空白)
get_status_field() { sed -n "s/^$1:[[:space:]]*//p" "/proc/$2/status" 2>/dev/null; }

# show_process: 输出目标进程的 VmRSS / VmSize / State 等信息(含柱状条)
show_process() {
    local pid=$1 name state rss vsz rp10 vp10
    [ -r "/proc/$pid/status" ] || { err "无法读取 /proc/$pid/status (进程不存在或无权限)"; return 1; }
    name=$(get_status_field Name "$pid"); name=${name// /}
    state=$(get_status_field State "$pid"); state=${state%% *}
    rss=$(get_status_field VmRSS "$pid" | awk '{print $1}')
    vsz=$(get_status_field VmSize "$pid" | awk '{print $1}')
    msg "${CYAN}[进程 $pid]${RESET} 来源: /proc/$pid/status"
    msg "  Name  : $name"
    msg "  State : $(state_desc "$state")"
    # 柱状条按"占系统总内存比例"绘制, 数值同时给出 kB 与 MB
    if [ -n "$rss" ]; then
        rp10=$(( rss * 1000 / ( MEM_TOTAL_KB > 0 ? MEM_TOTAL_KB : 1 ) ))
        msg "  VmRSS : $(bar "$((rp10/10)).$((rp10%10))" 30 "$CYAN") ${rss} kB ($(( rss / 1024 )) MB, 占内存 $((rp10/10)).$((rp10%10))%)  ← 常驻内存 RSS"
    else
        msg "  VmRSS : -(内核线程无用户态内存)"
    fi
    if [ -n "$vsz" ]; then
        vp10=$(( vsz * 1000 / ( MEM_TOTAL_KB > 0 ? MEM_TOTAL_KB : 1 ) ))
        msg "  VmSize: $(bar "$((vp10/10)).$((vp10%10))" 30 "$CYAN") ${vsz} kB ($(( vsz / 1024 )) MB, 占内存 $((vp10/10)).$((vp10%10))%)  ← 虚拟内存 VSZ"
    else
        msg "  VmSize: -"
    fi
}

# show_sched: 用 ps 观察进程的 nice / priority / 状态
show_sched() {
    local pid=$1 ni pri
    msg "${CYAN}[调度信息]${RESET} ps -o pid,ni,pri,stat,cmd -p $pid"
    ps -o pid,ni,pri,stat,cmd -p "$pid" || { err "ps 查询失败"; return 1; }
    ni=$(ps -o ni= -p "$pid" 2>/dev/null | tr -d ' ')
    pri=$(ps -o pri= -p "$pid" 2>/dev/null | tr -d ' ')
    PS_NI=$ni PS_PRI=$pri
}

# do_renice: 对目标进程执行一次 renice, 输出调整前后 nice/priority 对比
do_renice() {
    local pid=$1 delta=${2:-5} before_ni before_pri after_ni after_pri
    [ -n "$pid" ] || { err "renice 需要先指定 -p PID 或 -t MB"; return 1; }
    before_ni=$(ps -o ni= -p "$pid" 2>/dev/null | tr -d ' ')
    before_pri=$(ps -o pri= -p "$pid" 2>/dev/null | tr -d ' ')
    [ -n "$before_ni" ] || { err "进程 $pid 不存在, 无法 renice"; return 1; }
    msg "${CYAN}[renice 调整]${RESET} renice -n ${delta:+$delta} -p $pid"
    local out
    if ! out=$(renice -n ${delta:-5} -p "$pid" 2>&1); then
        err "renice 失败: $out"
        err "(普通用户只能调高 nice 值即降低优先级; 降低 nice 需 root)"
        return 1
    fi
    msg "  系统返回: $out"
    after_ni=$(ps -o ni= -p "$pid" 2>/dev/null | tr -d ' ')
    after_pri=$(ps -o pri= -p "$pid" 2>/dev/null | tr -d ' ')
    msg "  调整前: NI=${before_ni}  PRI=${before_pri}"
    msg "  调整后: NI=${after_ni}  PRI=${after_pri}"
    msg "  说明: nice 增加 $((${after_ni:-0} - ${before_ni:-0})), \
priority 相应由 ${before_pri} 变为 ${after_pri}, 获得CPU时间片的机会降低。"
}

# one_line: 用 awk 生成一行统计
one_line() {
    local pid=$1
    awk -v ts="$(date '+%F %T')" -v pct="$MEM_PCT" -v th="$THRESHOLD" \
        'BEGIN { printf "%s | 内存使用率=%s%% (阈值%s%%)", ts, pct, th }'
    [ -n "$pid" ] && ps -o ni=,pri=,stat=,rss= -p "$pid" 2>/dev/null \
        | awk '{printf " | ni=%s pri=%s stat=%s rss=%skB", $1, $2, $3, $4}'
    echo
}

# alarm: 超阈值告警(屏幕 + 可选日志)
alarm() {
    local pct=$1
    printf '%s[⚠ 告警]%s 内存使用率 %s%% 已超过阈值 %s%%, 请及时处理!\a\n' \
        "$RED" "$RESET" "$pct" "$THRESHOLD"
    ALARM_CNT=$((ALARM_CNT + 1))
}

# log_write: 写一条采集记录(纯文本, 便于 awk 汇总)
log_write() {
    # 格式: 时间|使用率|MemAvailable_kB|RSS_kB|nice|pri|state|是否告警
    printf '%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$(date '+%F %T')" "$MEM_PCT" "$(get_mem_field MemAvailable)" \
        "$1" "$2" "$3" "$4" "$5" >> "$LOGFILE"
}

# summary: 用 awk 对日志做一次汇总统计
summary() {
    [ -n "$LOGFILE" ] && [ -s "$LOGFILE" ] || return 0
    msg "${CYAN}[日志汇总]${RESET} awk 统计 $LOGFILE"
    awk -F'|' '!/^#/ && NF>=8 {
        n++
        used += $2; if ($2 > max) max = $2
        alarm += $8
        if ($2 > th_max || NR == 1) { th_max = $2; t_peak = $1 }
    }
    END {
        if (n == 0) { print "  (无有效记录)"; exit }
        printf "  采集 %d 次 | 平均使用率 %.1f%% | 峰值 %.1f%% (%s) | 告警 %d 次\n", \
            n, used / n, max, t_peak, alarm
    }' "$LOGFILE"
}

# spawn_hog: -t 模式——创建占内存的测试子进程并跟踪其 PID
spawn_hog() {
    local script_dir
    script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    [ -x "$script_dir/memhog.sh" ] || { err "未找到辅助程序 memhog.sh"; exit 1; }
    "$script_dir/memhog.sh" "$HOG_MB" >/dev/null 2>&1 &
    HOG_PID=$!
    msg "${GREEN}[子进程]${RESET} 已创建测试进程 memhog(占用约 ${HOG_MB}MB), PID=$HOG_PID"
    TARGET_PID=$HOG_PID
    # 等待其完成内存分配, 保证首次采集即可看到 RSS
    sleep 2
}

#---------------- -P: 全进程动态监控视图 ----------------
# term_size: 获取终端行列数, 非终端或异常时退回 80x24
term_size() {
    TERM_LINES=24 TERM_COLS=80
    local l c
    if read -r l c < <(stty size 2>/dev/null) \
        && [[ "$l" =~ ^[0-9]+$ && "$c" =~ ^[0-9]+$ ]] \
        && (( l > 0 && c > 0 )); then
        TERM_LINES=$l TERM_COLS=$c
    fi
    (( TERM_LINES < 10 )) && TERM_LINES=10
    (( TERM_COLS < 60 )) && TERM_COLS=60
}

# procs_snapshot: 单个 awk 一次遍历全部 /proc/[pid]/stat 与 status,
#   输出 "pid state cpu_jiffies nice rss_kb user" 行(stat 无命令行, 命令行由 ps 补充)
#   /proc/pid/stat 字段(括号后): 1=state 12=utime 13=stime 17=nice 22=rss(页)
procs_snapshot() {
    awk -v page_kb="$PAGE_KB" '
        BEGIN {
            while ((getline l < "/etc/passwd") > 0) {
                split(l, a, ":"); if (a[3] != "") uname[a[3]] = a[1]
            }
        }
        FILENAME ~ /\/stat$/ {
            split(FILENAME, p, "/"); pid = p[3]
            # comm 可能含空格/括号, 定位最后一个")"之后取剩余字段
            if (match($0, /\)[^)]*$/)) {
                m = split(substr($0, RSTART + 1), f, " ")
                if (m >= 22)
                    st[pid] = f[1] " " (f[12] + f[13]) " " f[17] " " int(f[22] * page_kb)
            }
        }
        FILENAME ~ /\/status$/ {
            split(FILENAME, p, "/"); pid = p[3]
            if ($1 == "Uid:") {
                u = $2
                su[pid] = (u in uname) ? uname[u] : u
            }
        }
        END {
            for (pid in st) print pid, st[pid], (pid in su) ? su[pid] : "?"
        }
    ' /proc/[0-9]*/stat /proc/[0-9]*/status 2>/dev/null
}

# procs_render: 采集一轮数据并绘制一帧(内存概览 + 进程表 + 页脚)
procs_render() {
    # --- 1) 系统内存(一次读取 /proc/meminfo) ---
    local total=0 avail=0 used=0 used10=0
    read -r total avail < <(awk '$1=="MemTotal:"{t=$2}$1=="MemAvailable:"{a=$2}END{print t+0, a+0}' /proc/meminfo 2>/dev/null)
    total=${total:-0}; avail=${avail:-0}
    used=$(( total - avail )); (( used < 0 )) && used=0
    used10=$(( used * 1000 / ( total > 0 ? total : 1 ) ))
    MEM_TOTAL_KB=$total
    MEM_PCT="$((used10/10)).$((used10%10))"
    push_history "$MEM_PCT"

    # --- 2) 命令行映射(ps 一次调用, awk 快照不含 cmdline) ---
    local -A ARGS=()
    local p a
    while read -r p a; do ARGS[$p]=$a; done < <(ps -eo pid=,args= 2>/dev/null)

    # --- 3) 遍历快照, 计算相邻采样的 CPU% ---
    # WSL2 等环境在会话刚建立时首读 /proc 可能取到空结果, 这里空则重试(最多 3 次)
    local snap_txt="" tries=0
    while (( tries < 3 )); do
        snap_txt=$(procs_snapshot)
        [ -n "$snap_txt" ] && break
        tries=$((tries + 1))
        sleep 0.2
    done
    local -A CURJ=()
    local rows=() line pid state jf ni rss user dj cpu10 mem10 maxrss=0
    while read -r pid state jf ni rss user; do
        cpu10="x"
        if [[ -n "${PREV_J[$pid]+x}" ]]; then
            dj=$(( jf - PREV_J[$pid] )); (( dj < 0 )) && dj=0
            cpu10=$(( dj * 10000 / CPU_DENOM10 )); (( cpu10 > 9999 )) && cpu10=9999
        fi
        CURJ[$pid]=$jf
        mem10=$(( rss * 1000 / ( MEM_TOTAL_KB > 0 ? MEM_TOTAL_KB : 1 ) ))
        (( rss > maxrss )) && maxrss=$rss
        rows+=("${rss}"$'\t'"${pid}"$'\t'"${user}"$'\t'"${state}"$'\t'"${ni}"$'\t'"${cpu10}"$'\t'"${mem10}"$'\t'"${ARGS[$pid]-}")
    done <<< "$snap_txt"

    # --- 4) 更新上一帧 jiffies 表(剔除已退出进程) ---
    local k
    for k in "${!PREV_J[@]}"; do [[ -n "${CURJ[$k]+x}" ]] || unset "PREV_J[$k]"; done
    for k in "${!CURJ[@]}"; do PREV_J[$k]=${CURJ[$k]}; done

    # --- 5) 排序(默认按 RSS, 可切 CPU)并截取显示行数 ---
    local total_procs=${#rows[@]}
    # 普通屏原地刷新: 预留 1 行防止末行换行引发滚屏; 头部 5 行 + 页脚 1 行
    local maxrows=$(( TERM_LINES - 7 )); (( maxrows < 5 )) && maxrows=5
    # -N: 指定仅显示前 N 个; 终端下仍受屏幕可容纳行数限制
    local scrcap=$maxrows capnote=""
    if [ -n "$TOP_N" ]; then
        maxrows=$TOP_N
        if (( TTY_IO )) && (( maxrows > scrcap )); then
            maxrows=$scrcap
            capnote=" (屏幕仅能容纳 ${scrcap} 行)"
        fi
    fi
    local shown=()
    if (( total_procs > 0 )); then
        local sortkeys="-k1,1nr -k6,6rn"
        [ "$SORT_BY" = cpu ] && sortkeys="-k6,6rn -k1,1nr"
        # shellcheck disable=SC2086
        mapfile -t shown < <(printf '%s\n' "${rows[@]}" | sort -t$'\t' $sortkeys \
            | awk -v n="$maxrows" 'NR<=n')
    fi

    # --- 6) 绘制一帧 ---
    local now sortname="内存RSS"
    [ "$SORT_BY" = cpu ] && sortname="CPU%"
    now=$(date '+%F %T')
    local clr=""
    (( TTY_IO )) && clr=$'\e[K'
    (( TTY_IO )) && printf '\e[H' \
        || printf '%s\n' "──────── 第 $REFRESH_CNT 帧刷新  [$now] ────────"

    printf '%s%s\n' "${BOLD}${CYAN}memguard v${VERSION} [全进程监控]${RESET} ${now}  刷新:${INTERVAL}s  排序:${sortname}  ${CYAN}[q]退出 [s]换排序 [r]立即刷新${RESET}" "$clr"

    printf '%s%s\n' "  $(bar "$MEM_PCT" 30) ${BOLD}${MEM_PCT}%${RESET} (阈值 ${THRESHOLD}%)  已用 $(( used / 1024 )) MB / 共 $(( total / 1024 )) MB  可用 $(( avail / 1024 )) MB" "$clr"

    if (( ${#HISTORY_PCT[@]} > 1 )); then
        sparkline
        printf '%s%s\n' "  走势 ${CYAN}${HISTORY_BLOCKS}${RESET} ${SPARK_MIN}%~${SPARK_MAX}% (最近 ${#HISTORY_PCT[@]} 次)" "$clr"
    else
        printf '%s%s\n' "" "$clr"
    fi
    printf '%s%s\n' "" "$clr"

    printf -v line '%-7s %-9s %-4s %3s %8s %5s %6s  %-10s %s' \
        "PID" "USER" "STAT" "NI" "RSS(MB)" "MEM%" "CPU%" "USAGE" "COMMAND"
    printf '%s%s\n' "${BOLD}${line}${RESET}" "$clr"

    local cmdw=$(( TERM_COLS - 60 )); (( cmdw < 8 )) && cmdw=8
    local rss10 rssmb memd cpd bp10 sd
    for line in "${shown[@]}"; do
        IFS=$'\t' read -r rss pid user state ni cpu10 mem10 a <<< "$line"
        rss10=$(( rss * 10 / 1024 ))
        rssmb="$((rss10/10)).$((rss10%10))"
        memd="$((mem10/10)).$((mem10%10))"
        cpd="-"; [ "$cpu10" != "x" ] && cpd="$((cpu10/10)).$((cpu10%10))"
        bp10=$(( rss * 1000 / ( maxrss > 0 ? maxrss : 1 ) ))
        case $state in Z) sd=$RED;; D) sd=$YELLOW;; R) sd=$GREEN;; *) sd="";; esac
        (( ${#user} > 9 )) && user="${user:0:9}"
        (( ${#a} > cmdw )) && a="${a:0:cmdw-1}…"
        # 先按可见宽度补齐再染色, 避免转义符参与 %-4s 计宽导致列错位
        local statp; statp=$(printf '%-4s' "$state")
        # 列宽说明: USAGE 柱固定 10 格(与表头 %-10s 对齐), 数值随行内各列展示
        printf -v line '%-7s %-9s %s %3s %8s %5s %6s  %s %s' \
            "$pid" "$user" "${sd}${statp}${RESET}" "$ni" "$rssmb" "$memd" "$cpd" \
            "$(bar "$((bp10/10)).$((bp10%10))" 10 "$CYAN")" "${a:-(${state})}"
        printf '%s%s\n' "$line" "$clr"
    done

    local warn="" p10=$(pct_to_tenths "$MEM_PCT")
    (( p10 >= THRESHOLD * 10 )) && warn="  ${RED}⚠ 内存使用率已达阈值!${RESET}"
    printf '%s%s\n' "共 ${total_procs} 个进程, 按${sortname}降序显示前 ${#shown[@]}${capnote}${warn}" "$clr"
    (( TTY_IO )) && printf '\e[J'
    (( TTY_IO )) || printf '\n'
}

# procs_view: -P 模式主循环 —— 绘制一帧, 等待间隔或按键, 动态刷新
procs_view() {
    term_size
    TTY_IO=0; [ -t 0 ] && [ -t 1 ] && TTY_IO=1

    # CPU% 计算常量: 间隔(0.1s 单位) * CLK_TCK * 核数
    local i10 clk ncpu
    case $INTERVAL in *.* ) i10=${INTERVAL/./};; *) i10=$(( INTERVAL * 10 ));; esac
    clk=$(getconf CLK_TCK 2>/dev/null);  [[ "$clk"  =~ ^[0-9]+$ ]] || clk=100
    ncpu=$(getconf _NPROCESSORS_ONLN 2>/dev/null); [[ "$ncpu" =~ ^[0-9]+$ ]] || ncpu=1
    PAGE_KB=$(( $(getconf PAGESIZE 2>/dev/null || echo 4096) / 1024 ))
    CPU_DENOM10=$(( i10 * clk * ncpu )); (( CPU_DENOM10 < 1 )) && CPU_DENOM10=1

    # 普通屏原地刷新(类 watch): 不进备用屏幕缓冲, 退出后最后一帧保留在终端历史
    (( TTY_IO )) && { printf '\e[?25l'; SCREEN_ON=1; }

    local renders=0 key esc=$'\e'
    while :; do
        REFRESH_CNT=$((REFRESH_CNT + 1))
        procs_render
        renders=$((renders + 1))
        # -n 指定次数时到帧数即退出(默认 0 = 无限, 非终端环境同样无限)
        (( COUNT > 0 && renders >= COUNT )) && break
        if (( TTY_IO )); then
            key=""
            if read -t "$INTERVAL" -n 1 key; then
                case $key in
                    q|Q|"$esc") break ;;
                    s|S) [ "$SORT_BY" = rss ] && SORT_BY=cpu || SORT_BY=rss ;;
                    r|R) : ;;                     # 立即刷新
                    *)   : ;;
                esac
            else
                # read 超时(>128)属正常到点刷新; EOF 等异常睡一拍防止打转
                (( $? > 128 )) || sleep "$INTERVAL"
            fi
        else
            sleep "$INTERVAL"
        fi
    done

    if [ "$SCREEN_ON" = 1 ]; then
        printf '\e[?25h'
        SCREEN_ON=0
        msg "${GREEN}[完成]${RESET} 进程监控共刷新 $REFRESH_CNT 帧"
    fi
}

# parse_args: 参数解析与合法性检查(错误处理重点)
parse_args() {
    while getopts ":p:m:i:n:r:t:l:PN:h" opt; do
        case $opt in
            p) TARGET_PID=$OPTARG ;;
            m) THRESHOLD=$OPTARG ;;
            i) INTERVAL=$OPTARG; I_SET=1 ;;
            n) COUNT=$OPTARG; N_SET=1 ;;
            r) RENICE_DELTA=$OPTARG ;;
            t) HOG_MB=$OPTARG ;;
            l) LOGFILE=$OPTARG ;;
            P) PROCS_MODE=1 ;;
            N) TOP_N=$OPTARG ;;
            h) usage; exit 0 ;;
            \?) die "未知选项 -$OPTARG" ;;
            :)  die "选项 -$OPTARG 需要参数" ;;
        esac
    done
    shift $((OPTIND - 1))
    [ $# -eq 0 ] || die "不接受多余参数: $*"

    # -N: 显示条数, 正整数
    if [ -n "$TOP_N" ]; then
        [[ "$TOP_N" =~ ^[0-9]+$ ]] && [ "$TOP_N" -ge 1 ] \
            || die "显示条数 -N 必须是正整数, 当前为: $TOP_N"
    fi

    # 阈值: 1~100 的整数
    [[ "$THRESHOLD" =~ ^[0-9]+$ ]] && [ "$THRESHOLD" -ge 1 ] && [ "$THRESHOLD" -le 100 ] \
        || die "阈值 -m 必须是 1~100 的整数, 当前为: $THRESHOLD"
    # 间隔: 正数
    [[ "$INTERVAL" =~ ^[0-9]+(\.[0-9]+)?$ ]] && awk -v i="$INTERVAL" 'BEGIN{exit !(i>0)}' \
        || die "间隔 -i 必须是大于 0 的数字, 当前为: $INTERVAL"
    # 次数: >=0 整数
    [[ "$COUNT" =~ ^[0-9]+$ ]] || die "次数 -n 必须是非负整数, 当前为: $COUNT"
    # 目标进程存在性(排除内核线程 2 号也一并允许, 只要求可读)
    if [ -n "$TARGET_PID" ] && [ "$HOG_MB" = "" ]; then
        [[ "$TARGET_PID" =~ ^[0-9]+$ ]] || die "PID 必须是正整数, 当前为: $TARGET_PID"
        [ -d "/proc/$TARGET_PID" ] || die "进程 $TARGET_PID 不存在"
    fi
    # 日志文件可写
    if [ -n "$LOGFILE" ]; then
        touch "$LOGFILE" 2>/dev/null || die "日志文件不可写: $LOGFILE"
    fi
}

# sample: 执行一次完整采集(内存 + 进程 + 调度 + 一行统计 + 告警判断)
sample() {
    SAMPLE_NO=$((SAMPLE_NO + 1))
    echo
    msg "${BOLD}──────── 第 $SAMPLE_NO 次采集  [$(date '+%F %T')] ────────${RESET}"
    show_mem || return 1
    # 图形化: 迷你走势图(自第 2 次采样起显示, 青色与上方柱状图区分)
    if (( ${#HISTORY_PCT[@]} > 1 )); then
        sparkline
        msg "  使用率走势   : ${CYAN}${HISTORY_BLOCKS}${RESET} ${SPARK_MIN}%~${SPARK_MAX}% (最近 ${#HISTORY_PCT[@]} 次)"
    fi
    local rss_kb="-" ni="-" pri="-" state="-" alarm_flag=0

    # 进程可能在中途退出, 每次采样前重新检查
    if [ -n "$TARGET_PID" ]; then
        if [ -d "/proc/$TARGET_PID" ]; then
            show_process "$TARGET_PID" || return 1
            show_sched "$TARGET_PID" || return 1
            rss_kb=$(get_status_field VmRSS "$TARGET_PID" | awk '{print $1}'); rss_kb=${rss_kb:--}
            state=$(get_status_field State "$TARGET_PID"); state=${state%% *}
            ni=$PS_NI; pri=$PS_PRI
        else
            err "进程 $TARGET_PID 已退出, 停止监控"
            return 2
        fi
    fi

    # awk 一行统计
    printf '%s[一行统计]%s ' "$CYAN" "$RESET"
    one_line "$TARGET_PID"

    # 告警判断
    if awk -v p="$MEM_PCT" -v t="$THRESHOLD" 'BEGIN{exit !(p>=t)}'; then
        alarm "$MEM_PCT"
        alarm_flag=1
    else
        msg "${GREEN}[正常]${RESET} 内存使用率 ${MEM_PCT}% 未超过阈值 ${THRESHOLD}%"
    fi

    [ -n "$LOGFILE" ] && log_write "$rss_kb" "$ni" "$pri" "$state" "$alarm_flag"
    return 0
}

#---------------- 主流程 ----------------
main() {
    parse_args "$@"

    # -P 模式: 全进程动态监控视图(其余采集类选项不适用)
    if (( PROCS_MODE )); then
        [ -z "$I_SET" ] && INTERVAL=30     # 视图默认 30s 刷新
        [ $N_SET -eq 0 ] && COUNT=0       # 视图默认持续刷新, 由 q/Ctrl+C 退出
        [ -n "$TARGET_PID" ]   && msg "${YELLOW}[提示]${RESET} -P 模式忽略 -p"
        [ -n "$HOG_MB" ]       && msg "${YELLOW}[提示]${RESET} -P 模式忽略 -t"
        [ -n "$RENICE_DELTA" ] && msg "${YELLOW}[提示]${RESET} -P 模式忽略 -r"
        [ -n "$LOGFILE" ]      && msg "${YELLOW}[提示]${RESET} -P 模式不写日志"
        procs_view
        exit 0
    fi

    msg "${BOLD}memguard v$VERSION —— 系统内存与进程优先级监控告警工具${RESET}"
    msg "参数: 阈值=${THRESHOLD}% 间隔=${INTERVAL}s 次数=${COUNT}$( [ -n "$TARGET_PID" ] && printf ' PID=%s' "$TARGET_PID")$( [ -n "$LOGFILE" ] && printf ' 日志=%s' "$LOGFILE")"

    # -t 模式: 创建测试子进程
    [ -n "$HOG_MB" ] && spawn_hog

    # 对测试进程执行一次 renice 并输出前后对比
    if [ -n "$RENICE_DELTA" ]; then
        [ -n "$TARGET_PID" ] || { err "-r 需要先指定 -p PID 或 -t MB"; exit 1; }
        do_renice "$TARGET_PID" "$RENICE_DELTA" || exit 1
    fi

    # 采集循环: COUNT=0 表示无限循环, 由 Ctrl+C 触发 trap 清理退出
    if [ "$COUNT" -gt 0 ]; then
        for (( i=1; i<=COUNT; i++ )); do
            sample || exit $?
            [ $i -lt $COUNT ] && sleep "$INTERVAL"
        done
    else
        while :; do
            sample || exit $?
            sleep "$INTERVAL"
        done
    fi

    echo
    msg "${GREEN}[完成]${RESET} 共采集 $SAMPLE_NO 次, 其中告警 $ALARM_CNT 次"
    summary
}

main "$@"
