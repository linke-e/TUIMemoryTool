#!/bin/bash
#===============================================================================
#  memhog.sh —— 辅助内存测试进程(纯 Shell 实现)
#  用法: ./memhog.sh [占用MB]     默认 50MB
#
#  原理: 用命令替换把一串 ASCII 字符读入 bash 变量 payload,
#        变量常驻进程内存, 从而使 VmRSS / VmSize 增长到指定规模。
#  配合 memguard.sh 使用:
#     ./memhog.sh 80 &      # 后台启动, $! 即其 PID
#     ./memguard.sh -p $! -m 85
#===============================================================================

SIZE_MB=${1:-50}

# 参数检查: 必须是 1~512 的整数
[[ "$SIZE_MB" =~ ^[0-9]+$ ]] && [ "$SIZE_MB" -ge 1 ] && [ "$SIZE_MB" -le 512 ] \
    || { echo "[memhog] 错误: 占用量必须是 1~512 的整数 MB, 当前为: $SIZE_MB" >&2; exit 1; }

# 信号处理: 收到 SIGINT/SIGTERM 时打印清理信息并退出(演示 trap 用法)
trap 'echo "[memhog $$] 收到信号, 清理并退出"; exit 0' INT TERM

echo "[memhog $$] 开始分配 ${SIZE_MB}MB 内存..."
payload=$(head -c "$((SIZE_MB * 1024 * 1024))" /dev/zero | tr '\0' 'a')
echo "[memhog $$] 已分配约 ${SIZE_MB}MB 常驻内存, 进入休眠等待监控 (Ctrl+C 或 kill 结束)"

# 后台 sleep + wait: 让 trap 能及时打断休眠
while :; do
    sleep 3600 &
    wait $!
done
