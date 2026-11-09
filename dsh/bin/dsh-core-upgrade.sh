#!/bin/bash
# dsh 本体升级一次性作业：0.1.5-rc.3 → 0.1.7-rc.2（门禁 + 失败自动回滚 + 自清理）
# 由 com.user.dsh-core-upgrade.plist 拉起；延迟 90s 让先生的会话先收到回复。
set -uo pipefail
export PATH="/Users/lijc/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export HOME="/Users/lijc"
NEW="0.1.7-rc.2"; OLD="0.1.5-rc.3"
LOG=/tmp/dsh-core-upgrade.log; OUT=/tmp/dsh-core-upgrade.out
WEBLOG=/tmp/dsh-web.log; CACHE="$HOME/.npm-upgrade-cache"
LABEL="com.user.dsh-web"; PLIST="$HOME/Library/LaunchAgents/com.user.dsh-core-upgrade.plist"
log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" | tee -a "$LOG"; }
ver() { python3 -c "import json;print(json.load(open('/opt/homebrew/lib/node_modules/@deepseek-ai/dsh/package.json'))['version'])" 2>/dev/null; }

: > "$OUT"
log "=== 本体升级 $OLD → $NEW ==="
SNAP="$HOME/.dsh/plugin-update-snap/core-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$SNAP"
cp "$HOME/.dsh/profiles/web/package.json" "$HOME/.dsh/profiles/web/pnpm-lock.yaml" "$SNAP/" 2>/dev/null
log "快照: $SNAP"
PRE=$(wc -l < "$WEBLOG" 2>/dev/null | tr -dc '0-9'); PRE=${PRE:-0}
# 装配树快照（2026-09-25 加）：本体升级最容易「悄悄掉挂载」（memsearch 那次）
# 官方 --dump-config 给出权威合成树，取 bundle 层清单前后对比
asm() { (cd "$HOME/.dsh/profiles/web" && dsh web --dump-config 2>/dev/null | grep -a '^# == ' | sed 's/^# == //' | sort -u); }
asm > "$SNAP/assembly-before.txt" 2>/dev/null || true
echo "装配树(before): $(wc -l < "$SNAP/assembly-before.txt" 2>/dev/null | tr -dc '0-9') 层"

if ! npm install -g "@deepseek-ai/dsh@$NEW" --cache "$CACHE" >> "$LOG" 2>&1; then
    log "❌ npm 安装失败 → 保持旧版不动"
    echo "RESULT=INSTALL-FAIL" >> "$OUT"; echo "VERSION=$(ver)" >> "$OUT"
    bash "$HOME/.files/dsh/bin/lib/notify.sh" alert "DSH 本体升级安装失败" "$OLD → $NEW 的 npm 安装失败，保持旧版不动" --component dsh-core --persona kagemusha --advice "查看 /tmp/dsh-core-upgrade.log" >/dev/null 2>&1 || true
else
    V=$(ver); log "已安装: $V"
    launchctl kickstart -k "gui/$(id -u)/$LABEL"
    CODE=""
    for i in $(seq 1 20); do
        sleep 3
        CODE=$(curl -s -m 5 -o /dev/null -w "%{http_code}" http://127.0.0.1:3080 2>/dev/null)
        [[ "$CODE" =~ ^(200|302|401)$ ]] && break
    done
    HIT=$(tail -n +"$PRE" "$WEBLOG" 2>/dev/null | grep -aE 'plugin tree failed to load|not backed by a zod v4 schema|^Node\.js v|Error: dsh: |startup failed: [0-9]+ required plugins? did not activate|ctx\.settings\.register is not a function|settings scope|producer-owned source kind' | head -3)
    if [[ "$CODE" =~ ^(200|302|401)$ && -z "$HIT" && "$V" == "$NEW" ]]; then
        log "✅ 门禁通过（HTTP ${CODE}，版本 ${V}，日志无致命标记）"
        { echo "RESULT=OK"; echo "VERSION=$V"; echo "HTTP=$CODE"; } >> "$OUT"
        bash "$HOME/.files/dsh/bin/lib/notify.sh" warn "DSH 本体升级成功" "$OLD → ${V}（HTTP ${CODE}，快照 ${SNAP}）" --component dsh-core --persona anna >/dev/null 2>&1 || true
    else
        log "❌ 门禁失败（HTTP=${CODE}，版本=${V}）→ 回滚 $OLD"
        [[ -n "$HIT" ]] && printf '%s\n' "$HIT" | cut -c1-180 | tee -a "$LOG"
        npm install -g "@deepseek-ai/dsh@$OLD" --cache "$CACHE" >> "$LOG" 2>&1
        launchctl kickstart -k "gui/$(id -u)/$LABEL"
        sleep 15
        C2=$(curl -s -m 5 -o /dev/null -w "%{http_code}" http://127.0.0.1:3080 2>/dev/null)
        log "回滚完成：HTTP=$C2 版本=$(ver)"
        { echo "RESULT=ROLLED-BACK"; echo "VERSION=$(ver)"; echo "HTTP_AFTER=$C2"; } >> "$OUT"
        bash "$HOME/.files/dsh/bin/lib/notify.sh" alert "DSH 本体升级失败，已回滚" "门禁未过（HTTP=${CODE}）→ 已回滚到 ${OLD}（快照 ${SNAP}）" --component dsh-core --persona kagemusha --cause "升级后健康门禁失败" --advice "查看 /tmp/dsh-core-upgrade.log" >/dev/null 2>&1 || true
    fi
fi

python3 "$HOME/env/dsh/scripts/security/audit-log.py" \
  "本体升级 dsh $OLD → ${NEW}（经先生点名确认）" \
  "全局 /opt/homebrew/lib/node_modules/@deepseek-ai/dsh；com.user.dsh-web 重启" \
  "launchd 一次性作业：npm install -g → kickstart → 门禁(HTTP/致命标记) → 失败回滚 $OLD" \
  "$(tr '\n' ' ' < "$OUT")" \
  "干跑证据：0.1.7-rc.2 + 真实 profile 隔离启动 HTTP=401 无致命标记，仅 dsh-at-file 未激活（上游 ctx.settings.register 未适配）；wrapper 降级陷阱已修" \
  >> "$LOG" 2>&1 || log "WARN 审计留痕失败"

asm > "$SNAP/assembly-after.txt" 2>/dev/null || true
DROPPED=$(comm -23 "$SNAP/assembly-before.txt" "$SNAP/assembly-after.txt" 2>/dev/null | grep -v "^/Users" | tr '\n' ' ')
if [[ -n "$DROPPED" ]]; then
    log "⚠️ 装配树掉了挂载层：$DROPPED"
    echo "DROPPED=$DROPPED" >> "$OUT"
else
    log "✅ 装配树无掉层"
fi
log "=== 结束 ==="
rm -f "$PLIST"                                        # 必须先 rm 再 bootout（否则自杀，plist 残留）
launchctl bootout "gui/$(id -u)/com.user.dsh-core-upgrade" 2>/dev/null
