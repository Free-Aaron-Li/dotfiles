#!/bin/bash
# 手动实例 → launchd 托管交还（带 HTTP + 日志门禁、失败重试一次、自清理）
set -uo pipefail
export PATH="/Users/lijc/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export HOME="/Users/lijc"
LOG=/tmp/dsh-handover.log; OUT=/tmp/dsh-handover.out; WEBLOG=/tmp/dsh-web.log
HANDOVER_LABEL="${1:-双实例收拢：手动实例交还 launchd 托管}"
DETAIL="${2:-巡检发现 launchd 崩溃循环，交还托管并使其读取新配置}"
LABEL=com.user.dsh-web; PLIST="$HOME/Library/LaunchAgents/com.user.dsh-web.plist"
FATAL='plugin tree failed to load|not backed by a zod v4 schema|^Node\.js v|Error: dsh: |startup failed: [0-9]+ required plugins? did not activate|ctx\.settings\.register is not a function|settings scope|producer-owned source kind'
log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" | tee -a "$LOG"; }
: > "$OUT"
log "=== 交还 launchd 托管 ==="

# ① 只结束 127.0.0.1:3080 上的手动实例（不碰 10.10.10.22 的转发器）
PIDS=$(lsof -nP -iTCP:3080 -sTCP:LISTEN 2>/dev/null | awk '$9=="127.0.0.1:3080"{print $2}' | sort -u)
log "手动实例 PID: ${PIDS:-无}"
for p in $PIDS; do kill "$p" 2>/dev/null; done
LEFT=""
for i in $(seq 1 10); do
    sleep 2
    LEFT=$(lsof -nP -iTCP:3080 -sTCP:LISTEN 2>/dev/null | awk '$9=="127.0.0.1:3080"{print $2}' | sort -u)
    [[ -z "$LEFT" ]] && break
    [[ "$i" == "5" ]] && for p in $LEFT; do kill -9 "$p" 2>/dev/null; done
done
log "端口释放: $([[ -z "$LEFT" ]] && echo 是 || echo "否（${LEFT}）")"

# ② 交还 launchd
PRE=$(wc -l < "$WEBLOG" 2>/dev/null | tr -dc '0-9'); PRE=${PRE:-0}
launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>&1 | tail -2
launchctl kickstart -k "gui/$(id -u)/$LABEL" 2>/dev/null && log "已 kickstart 强制以新配置重启"
CODE=""
for i in $(seq 1 20); do
    sleep 3
    CODE=$(curl -s -m 5 -o /dev/null -w "%{http_code}" http://127.0.0.1:3080 2>/dev/null)
    [[ "$CODE" =~ ^(200|302|401)$ ]] && break
done
HIT=$(tail -n +"$PRE" "$WEBLOG" 2>/dev/null | grep -aE "$FATAL" | head -3)
if [[ "$CODE" =~ ^(200|302|401)$ && -z "$HIT" ]]; then
    log "✅ 交还成功（HTTP ${CODE}，日志无致命标记）"
    { echo "RESULT=OK"; echo "HTTP=$CODE"; } >> "$OUT"
else
    log "❌ 交还后不健康（HTTP=${CODE}）→ 重试一次"
    [[ -n "$HIT" ]] && printf '%s\n' "$HIT" | cut -c1-180 | tee -a "$LOG"
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null; sleep 5
    launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null; sleep 20
    C2=$(curl -s -m 5 -o /dev/null -w "%{http_code}" http://127.0.0.1:3080 2>/dev/null)
    log "重试后 HTTP=$C2"
    if [[ "$C2" =~ ^(200|302|401)$ ]]; then echo "RESULT=OK-RETRY" >> "$OUT"; else echo "RESULT=FAIL" >> "$OUT"; fi
    echo "HTTP=$C2" >> "$OUT"
fi

# ③ 记录重启后的装配树（掉挂载可追溯）
(cd "$HOME/.dsh/profiles/web" && dsh web --dump-config 2>/dev/null | grep -a '^# == ' | sed 's/^# == //' | sort -u) > "$OUT.assembly" 2>/dev/null || true
log "装配树已记录: $OUT.assembly（$(wc -l < "$OUT.assembly" 2>/dev/null | tr -dc '0-9') 层）"

# ④ 审计
python3 "$HOME/env/dsh/scripts/security/audit-log.py" \
  "$HANDOVER_LABEL" \
  "launchd com.user.dsh-web；127.0.0.1:3080（转发器 com.user.dsh-remote-fwd 未受影响）" \
  "SIGTERM→（必要时 SIGKILL）清手动实例 → bootstrap launchd → HTTP+日志门禁 → 失败重试一次" \
  "$(tr '\n' ' ' < "$OUT")" \
  "${DETAIL}（装配树见 $OUT.assembly）" >> "$LOG" 2>&1 || log "WARN 审计留痕失败"

log "=== 结束 ==="
rm -f "$HOME/Library/LaunchAgents/com.user.dsh-handover.plist"
launchctl bootout "gui/$(id -u)/com.user.dsh-handover" 2>/dev/null
