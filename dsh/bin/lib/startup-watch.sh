#!/bin/bash
# ~/.files/dsh/bin/lib/startup-watch.sh — dsh 宿主反复重启预警 + 启动日志归档
set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/notify.sh"
LOGD="${DSH_LOG_DIR:-$HOME/.dsh/logs}"
n=$(find "$LOGD" -maxdepth 1 -name 'startup-*.log' -mmin -60 2>/dev/null | wc -l | tr -d ' ')
if [ "${n:-0}" -gt 8 ]; then
  notify alert "dsh-startup-watch" "过去 60 分钟 dsh 启动 $n 次（疑似宿主反复重启），请查看 $LOGD"
fi
if [ "${n:-0}" -gt 0 ]; then
  d="$LOGD/archive/startup-$(date +%Y%m%d-%H%M).tar.gz"
  if ( cd "$LOGD" && tar czf "$d" startup-*.log 2>/dev/null ); then rm -f "$LOGD"/startup-*.log; echo "$(date '+%F %T') 归档 $n 个启动日志 → $d"; fi
fi
find "$LOGD/archive" -name '*.tar.gz' -mtime +30 -delete 2>/dev/null
