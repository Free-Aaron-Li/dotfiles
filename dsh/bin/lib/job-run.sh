#!/bin/bash
# ~/.files/dsh/bin/lib/job-run.sh — launchd 作业统一外壳（Darth Vader 2026-09-26）
# 用法：job-run.sh [--quiet] [--heartbeat SECS] <component> <cmd> [args...]
#   --quiet      成功静默（只报失败）；适合 60s 级高频作业
#   --heartbeat  子进程超过 SECS 未结束则每 SECS 秒发一次 progress（默认 60）
# 纪律：退出码原样透传；非 0 → alert；stdout/stderr 仍由 launchd 写入 ~/.dsh/logs/<component>.log。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/notify.sh"

quiet=0; hb="${JOB_HEARTBEAT:-60}"
while [ $# -gt 0 ]; do
  case "$1" in
    --quiet) quiet=1; shift ;;
    --heartbeat) hb="${2:-60}"; shift 2 ;;
    --) shift; break ;;
    -*) shift ;;
    *) break ;;
  esac
done
comp="${1:-job}"; shift || true
if [ $# -eq 0 ]; then notify critical "作业外壳错误" "缺少要执行的命令" --component "$comp" >/dev/null 2>&1; exit 64; fi
LOGD="${DSH_LOG_DIR:-$HOME/.dsh/logs}"; logf="$LOGD/$comp.log"

t0=$(date +%s)
[ "$quiet" = "0" ] && notify progress "开始" "$*" --component "$comp"

"$@" &
child=$!
ticker=""
if [ "${hb:-0}" -gt 0 ] 2>/dev/null; then
  ( while kill -0 "$child" 2>/dev/null; do
      sleep "$hb"
      kill -0 "$child" 2>/dev/null || break
      notify progress "仍在运行（已 $(( $(date +%s) - t0 ))s）" "$*" --component "$comp"
    done ) &
  ticker=$!
fi
trap 'kill -TERM "$child" 2>/dev/null; [ -n "$ticker" ] && kill "$ticker" 2>/dev/null; exit 143' TERM INT
wait "$child"; rc=$?
[ -n "$ticker" ] && { kill "$ticker" 2>/dev/null; wait "$ticker" 2>/dev/null; }
dt=$(( $(date +%s) - t0 ))
if [ "$rc" -eq 0 ]; then
  [ "$quiet" = "0" ] && notify info "完成" "耗时 ${dt}s" --component "$comp"
else
  notify alert "失败" "exit=${rc}，耗时 ${dt}s；日志 $logf" --component "$comp"
fi
exit "$rc"
