#!/bin/bash
# install-clash-netfix.sh — 一次性安装：① Clash Verge TUN 栈 gvisor→system、关 prefer-h3
#                                    ② net-guard 探针 + launchd 作业
# 需要 danger-full-access 执行。任一步失败即回滚并报警。
set -uo pipefail

ME="$(cd "$(dirname "$0")" && pwd)"
CVD="$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
MERGE="$CVD/profiles/Merge.yaml"
SOCK="/var/run/clash-verge-service/users/$(id -u)/verge-mihomo.sock"
BIN="$HOME/.files/dsh/bin"
PLIST_SRC="$ME/com.user.net-guard.plist"
PLIST_DST="$HOME/Library/LaunchAgents/com.user.net-guard.plist"
LOGD="$HOME/.dsh/logs"
LOG="$LOGD/net-guard-install.log"
ok=0

mkdir -p "$LOGD" 2>/dev/null
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"; }

stack_now() { curl -s --max-time 4 --unix-socket "$SOCK" http://localhost/configs 2>/dev/null | tr ',' '\n' | grep -m1 '"stack"'; }
http_ok()   { [ "$(curl -s -m 6 -o /dev/null -w '%{http_code}' http://captive.apple.com/hotspot-detect.html 2>/dev/null)" = "200" ]; }
port_ok()   { nc -z -G 2 -w 2 127.0.0.1 7897 >/dev/null 2>&1; }

restart_verge() {
  perl -e 'alarm 10; exec @ARGV' osascript -e 'quit app "Clash Verge"' >/dev/null 2>&1
  n=0; while [ "$n" -lt 20 ]; do pgrep -f "Clash Verge.app/Contents/MacOS/clash-verge" >/dev/null 2>&1 || break; sleep 1; n=$((n+1)); done
  pgrep -f "Clash Verge.app/Contents/MacOS/clash-verge" >/dev/null 2>&1 && { pkill -f "Clash Verge.app/Contents/MacOS/clash-verge"; sleep 3; }
  open -a "Clash Verge" >/dev/null 2>&1
  n=0; while [ "$n" -lt 45 ]; do port_ok && http_ok && return 0; sleep 2; n=$((n+1)); done
  return 1
}

rollback() {
  log "⚠️ 回滚：恢复 Merge.yaml 备份"
  [ -n "${BAK:-}" ] && [ -f "$BAK" ] && cp -p "$BAK" "$MERGE"
  restart_verge && http_ok && log "回滚后可联网（stack=$(stack_now)）" || log "⚠️ 回滚后仍不通，需人工介入"
}

log "===== 开始安装 ====="
log "改前 stack: $(stack_now)"

# ---------- ① Merge.yaml 覆盖：dns.prefer-h3=false ----------
# 注：tun.stack 实测已经是 system（base config.yaml 里就是 system），无需改动。
h3_now() { grep -m1 -o 'prefer-h3: *[a-z]*' "$CVD/clash-verge.yaml" 2>/dev/null; }
log "运行时 $(h3_now)"

if grep -qs 'prefer-h3' "$MERGE"; then
  log "Merge.yaml 已含 prefer-h3，跳过写入"
  BAK=""
else
  BAK="$MERGE.bak-$(date +%Y%m%d-%H%M%S)"
  cp -p "$MERGE" "$BAK" || { log "❌ 备份失败，中止"; exit 1; }
  log "已备份 → $BAK"
  cat >>"$MERGE" <<'EOF'

# --- 2026-11-12 断网修正（net-guard）---
# 关掉 DoH3(prefer-h3)：QUIC/UDP 在 TUN 里一旦亚健康，DNS 会成片超时，
# 表现为「进程在、端口在听、公网全黑洞」。回落 DoH/DoT 更稳。
dns:
  prefer-h3: false
EOF
  log "已写入 dns.prefer-h3=false"
fi

log "重启 Clash Verge 使配置生效…"
if ! restart_verge; then
  log "❌ 重启后 60s 内未恢复联网"
  rollback; exit 1
fi
NEW_H3="$(h3_now)"
log "重启后 ${NEW_H3}"

if ! printf '%s' "$NEW_H3" | grep -q 'false'; then
  log "❌ 合并未生效（prefer-h3 仍不是 false）"
  rollback; exit 1
fi

# 三条腿复测
d1=$(curl -s -m 6 -o /dev/null -w '%{http_code}' http://captive.apple.com/hotspot-detect.html 2>/dev/null)
d2=$(curl -s -m 8 -x "http://127.0.0.1:7897" -o /dev/null -w '%{http_code}' https://api.telegram.org 2>/dev/null)
d3=$(dig +short +time=2 +tries=1 @127.0.0.1 -p 5335 www.baidu.com 2>/dev/null | head -1)
DV="$(ifconfig 2>/dev/null | awk '/^utun[0-9]+:/{d=$1; sub(":","",d)} /inet 198\.18\.0\.1 /{print d; exit}')"
log "复测：direct=$d1 proxy_tg=$d2 dns_mihomo=$d3 tun=${DV:-none} stack=$(stack_now)"
case "$d1" in 200) ;; *) log "❌ direct 复测未过"; rollback; exit 1 ;; esac
case "$d2" in 200|301|302|404) ;; *) log "⚠️ 代理复测异常（不致命，节点/订阅问题）" ;; esac
case "$d3" in '') log "⚠️ mihomo 内部 DNS 无应答" ;; esac

# ---------- ② net-guard 安装 ----------
log "安装 net-guard 脚本与 launchd 作业"
cp "$ME/net-guard.sh" "$BIN/net-guard.sh" && chmod 755 "$BIN/net-guard.sh" || { log "❌ 脚本安装失败"; exit 1; }
bash -n "$BIN/net-guard.sh" || { log "❌ 脚本语法错误"; exit 1; }
cp "$PLIST_SRC" "$PLIST_DST" || { log "❌ plist 安装失败"; exit 1; }
plutil -lint "$PLIST_DST" >/dev/null 2>&1 || { log "❌ plist 校验失败"; exit 1; }

UID_="$(id -u)"
case "$UID_" in ''|*[!0-9]*) log "❌ 取不到 uid，拒绝 bootout/bootstrap"; exit 1 ;; esac
launchctl bootout "gui/$UID_/com.user.net-guard" >/dev/null 2>&1
launchctl bootstrap "gui/$UID_" "$PLIST_DST" >/dev/null 2>&1
sleep 2
if launchctl print "gui/$UID_/com.user.net-guard" >/dev/null 2>&1; then
  log "✅ launchd 作业已加载"
else
  log "❌ launchd 作业加载失败"
  exit 1
fi

log "探针自检（--check）"
DSH_LOG_DIR="$LOGD" bash "$BIN/net-guard.sh" --check 2>&1 | tee -a "$LOG"

log "===== 安装完成 ====="
exit 0
