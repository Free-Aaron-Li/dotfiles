#!/bin/bash
# ~/.files/dsh/bin/lib/log-maintain.sh — 日志轮转（>2MB → .1，保留一份）
set -uo pipefail
LOGD="${DSH_LOG_DIR:-$HOME/.dsh/logs}"
MAX=$((2*1024*1024))
mkdir -p "$LOGD"
n=0
for f in "$LOGD"/*.log; do
  [ -f "$f" ] || continue
  sz=$(stat -f%z "$f" 2>/dev/null || echo 0)
  if [ "$sz" -gt "$MAX" ]; then
    mv -f "$f" "$f.1"; : > "$f"; n=$((n+1))
    echo "$(date '+%F %T') rotated $(basename "$f") ($sz bytes) -> .1"
  fi
done
ev="$LOGD/notify-events.jsonl"
if [ -f "$ev" ] && [ "$(wc -l < "$ev")" -gt 5000 ]; then
  tail -4000 "$ev" > "$ev.tmp" && mv "$ev.tmp" "$ev" && echo "$(date '+%F %T') notify-events.jsonl 收敛至 4000 行"
fi
echo "$(date '+%F %T') log-maintain 完成，本轮轮转 $n 个文件"
