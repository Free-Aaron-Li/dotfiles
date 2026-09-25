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
launchctl kickstart -k "gui/$(id -u)/com.user.dsh-web"
CODE=""
for i in $(seq 1 20); do sleep 3; CODE=$(curl -s -m 5 -o /dev/null -w "%{http_code}" http://127.0.0.1:3080 2>/dev/null); [[ "$CODE" =~ ^(200|302|401)$ ]] && break; done
HIT=$(tail -n +"$PRE" "$WEBLOG" 2>/dev/null | grep -aE "$FATAL" | head -3)
if [[ "$CODE" =~ ^(200|302|401)$ && -z "$HIT" ]]; then
    log "✅ 重启健康（HTTP $CODE，无致命标记）"; { echo "RESULT=OK"; echo "HTTP=$CODE"; } >> "$OUT"
else
    log "❌ 重启后不健康（HTTP=$CODE）"; [[ -n "$HIT" ]] && printf '%s\n' "$HIT" | cut -c1-180 | tee -a "$LOG"
    { echo "RESULT=UNHEALTHY"; echo "HTTP=$CODE"; } >> "$OUT"
fi
# 插件面证据：remote-web-ui 是否挂载 + 配对状态
(cd "$HOME/.dsh/profiles/web" && dsh web --dump-config 2>/dev/null | grep -a -A4 'id: remote-web-ui' | head -6) >> "$OUT" 2>/dev/null || true
curl -s -m 6 http://127.0.0.1:3080/api/pair/status >> "$OUT" 2>/dev/null || echo "pair/status 未响应" >> "$OUT"
echo >> "$OUT"
python3 "$HOME/env/dsh/scripts/security/audit-log.py" "装回 dsh-remote-web-ui@0.4.2 并重启生效（手机远程恢复）" "~/.dsh/profiles/web（bundles 16）+ launchd com.user.dsh-web" "闸门预检→官方通道 add→回填 publicBaseUrl→延迟 kickstart+门禁" "$(tr '\n' ' ' < "$OUT" | cut -c1-400)" "0.4.2 声明 dsh.engines.dsh>=0.1.7-rc.2，与本体 0.1.7-rc.2 兼容（闸门 rc=0）；0.3.24 因 settings scope 在 0.1.7 上不兼容，已于升级时删除" >> "$LOG" 2>&1 || log "WARN 审计失败"
log "=== 结束 ==="
rm -f "$HOME/Library/LaunchAgents/com.user.dsh-web-restart.plist"
launchctl bootout "gui/$(id -u)/com.user.dsh-web-restart" 2>/dev/null
