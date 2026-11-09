#!/bin/bash
# dsh web 延迟重启（一次性作业）：kickstart → HTTP + 日志门禁 → 结果留档 → 自清理
# 用法：由 com.user.dsh-web-restart.plist（sleep 60 后 exec 本脚本）拉起；可重复使用
set -uo pipefail
export PATH="/Users/lijc/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"; export HOME="/Users/lijc"
LOG=/tmp/dsh-web-restart.log; OUT=/tmp/dsh-web-restart.out; WEBLOG=/tmp/dsh-web.log
FATAL='plugin tree failed to load|not backed by a zod v4 schema|^Node\.js v|Error: dsh: |startup failed: [0-9]+ required plugins? did not activate|ctx\.settings\.register is not a function|settings scope|producer-owned source kind'
log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" | tee -a "$LOG"; }
: > "$OUT"
PRE=$(wc -l < "$WEBLOG" 2>/dev/null | tr -dc '0-9'); PRE=${PRE:-0}
log "=== 重启 dsh web（launchd kickstart）==="
# 根治方案 C（2026-10-16）：单例守卫会向「已在服务的宿主」让位，所以强制重启必须先
# 真正释放端口（否则 kickstart 起的新进程会被守卫挡回，重启变成空操作）。
WEBPORT=3080
for p in $(lsof -tiTCP:"$WEBPORT" -sTCP:LISTEN 2>/dev/null); do
    log "释放 ${WEBPORT}：终止持有者 pid=$p"
    kill "$p" 2>/dev/null
done
for i in $(seq 1 10); do lsof -tiTCP:"$WEBPORT" -sTCP:LISTEN >/dev/null 2>&1 || break; sleep 1; done
for p in $(lsof -tiTCP:"$WEBPORT" -sTCP:LISTEN 2>/dev/null); do kill -9 "$p" 2>/dev/null; done
launchctl kickstart -k "gui/$(id -u)/com.user.dsh-web"
CODE=""
for i in $(seq 1 20); do sleep 3; CODE=$(curl -s -m 5 -o /dev/null -w "%{http_code}" http://127.0.0.1:3080 2>/dev/null); [[ "$CODE" =~ ^(200|302|401)$ ]] && break; done
HIT=$(tail -n +"$PRE" "$WEBLOG" 2>/dev/null | grep -aE "$FATAL" | head -3)
if [[ "$CODE" =~ ^(200|302|401)$ && -z "$HIT" ]]; then
    log "✅ 重启健康（HTTP ${CODE}，无致命标记）"; { echo "RESULT=OK"; echo "HTTP=$CODE"; } >> "$OUT"
else
    log "❌ 重启后不健康（HTTP=${CODE}）"; [[ -n "$HIT" ]] && printf '%s\n' "$HIT" | cut -c1-180 | tee -a "$LOG"
    { echo "RESULT=UNHEALTHY"; echo "HTTP=$CODE"; } >> "$OUT"
fi
# 插件面证据：remote-web-ui 是否挂载 + 配对状态

(cd "$HOME/.dsh/profiles/web" && dsh web --dump-config 2>/dev/null | grep -a '^# == ' | sed 's/^# == //' | grep -v '^/' | sort -u) >> "$OUT" 2>/dev/null || true
echo >> "$OUT"
LABEL="${1:-排定的 dsh web 重启}"
python3 "$HOME/env/dsh/scripts/security/audit-log.py" \
  "dsh web 重启：$LABEL" \
  "launchd com.user.dsh-web" \
  "kickstart → HTTP + 启动日志门禁（含 startup failed / settings 破坏面判据）" \
  "$(tr '\n' ' ' < "$OUT" | cut -c1-400)" \
  "结果与装配树见 /tmp/dsh-web-restart.out" >> "$LOG" 2>&1 || log "WARN 审计失败"
log "=== 结束 ==="
rm -f "$HOME/Library/LaunchAgents/com.user.dsh-web-restart.plist"
launchctl bootout "gui/$(id -u)/com.user.dsh-web-restart" 2>/dev/null
