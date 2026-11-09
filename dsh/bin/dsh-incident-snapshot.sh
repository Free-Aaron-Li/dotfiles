#!/bin/bash
# ~/.files/dsh/bin/dsh-incident-snapshot.sh — dsh web 重启/故障现场快照（证据保全）
#
# 为什么存在（2026-09-29 先生令「必须严肃处理」502）：
#   /tmp/dsh-web.log 每次 dsh web 启动都被截断（现仅 14 行）⇒ 重启窗口的现场证据当场消失，
#   2026-09-28 17:50 那次「DeepSeek Messages request failed (502)」差点无法取证。
#   dsh-web.sh 的日志路径与起停逻辑是 §4 红线（一律不动），因此快照放在 dp-stop/dp-restart 侧做。
#
# 纪律：只读复制，绝不修改任何被快照的文件；任何一步失败都不阻断调用方（恒 exit 0）。
# 用法：dsh-incident-snapshot.sh [reason]        # reason ∈ dp-stop / dp-restart / manual
# 保留：最近 DSH_INCIDENT_KEEP(默认 20) 份，更老的自动清理。
# 测试钩子：DSH_INCIDENT_DIR DSH_INCIDENT_KEEP DSH_INCIDENT_WEB_LOG DSH_INCIDENT_QUIET DSH_WEB_PORT
set -uo pipefail

REASON="${1:-manual}"
BASE="${DSH_INCIDENT_DIR:-$HOME/.dsh/logs/dsh-incidents}"
KEEP="${DSH_INCIDENT_KEEP:-20}"
WEBLOG="${DSH_INCIDENT_WEB_LOG:-/tmp/dsh-web.log}"
PORT="${DSH_WEB_PORT:-3080}"
TMPD="${TMPDIR:-/tmp}"
STAMP="$(date +%Y%m%d-%H%M%S)"
DIR="$BASE/${STAMP}-${REASON}"
LOG="$BASE/dsh-incident-snapshot.log"
QUIET="${DSH_INCIDENT_QUIET:-0}"

say() { [ "$QUIET" = "1" ] || echo "$@"; }

mkdir -p "$DIR" 2>/dev/null || { say "❌ 快照目录不可写: $DIR"; exit 0; }

# ── ① 宿主日志（必须在 dsh web 下次启动把它截断之前抓到）
if [ -f "$WEBLOG" ]; then
  if cp "$WEBLOG" "$DIR/dsh-web.log" 2>/dev/null; then
    say "  ✓ dsh-web.log（$(wc -l < "$DIR/dsh-web.log" | tr -d ' ') 行）"
  fi
fi

# ── ② bili 本地代理日志（会话级、随宿主退出；含上游 ECONNRESET 计数）
n=0
for f in "$TMPD"/bili-proxy-*.log /tmp/bili-proxy-*.log; do
  [ -f "$f" ] || continue
  if tail -c 262144 "$f" > "$DIR/$(basename "$f")" 2>/dev/null; then n=$((n + 1)); fi
done
say "  ✓ bili 代理日志 ${n} 份"

# ── ③ launchd 状态 / 监听态 / 相关进程
launchctl print "gui/$(id -u)/com.user.dsh-web" > "$DIR/launchd-dsh-web.txt" 2>&1
lsof -nP -iTCP:"$PORT" -sTCP:LISTEN > "$DIR/listener-${PORT}.txt" 2>&1
ps -Ao pid,ppid,etime,command 2>/dev/null \
  | grep -E 'bin/dsh|bili-proxy|billion-context' | grep -v grep > "$DIR/processes.txt" 2>&1

# ── ④ 近 60 分钟内新出现的「模型请求失败」证据（会话缓存里以 prompt 形式留痕）
SESS="$HOME/.dsh/storages/session_projcache/sessions"
find "$SESS" -name '*.json' -mmin -60 -print0 2>/dev/null \
  | xargs -0 grep -lE '"prompt"[[:space:]]*:[[:space:]]*"运行失败' 2>/dev/null \
  > "$DIR/llm-failures-60min.txt" 2>/dev/null
fails=$(wc -l < "$DIR/llm-failures-60min.txt" 2>/dev/null | tr -d ' ')

# ── ⑤ 清单
{
  echo "# dsh 故障现场快照"
  echo "时间: $(date '+%F %T %Z')"
  echo "原因: $REASON"
  echo "宿主日志: ${WEBLOG}（$(wc -l < "$WEBLOG" 2>/dev/null | tr -d ' ') 行）"
  echo "监听端口: $PORT"
  echo "近 60min 会话失败文件数: ${fails:-0}"
  echo
  echo "## launchd（com.user.dsh-web）"
  grep -E 'state =|pid =|runs =|last exit code' "$DIR/launchd-dsh-web.txt" 2>/dev/null
  echo
  echo "## 监听 ${PORT}"
  cat "$DIR/listener-${PORT}.txt" 2>/dev/null
  echo
  echo "## 相关进程"
  cat "$DIR/processes.txt" 2>/dev/null
  echo
  echo "## 近 60min 有失败留痕的会话"
  cat "$DIR/llm-failures-60min.txt" 2>/dev/null
} > "$DIR/MANIFEST.txt" 2>/dev/null

# ── ⑥ 轮转（只留最近 KEEP 份）
if [ "${KEEP:-0}" -gt 0 ] 2>/dev/null; then
  ls -1dt "$BASE"/*/ 2>/dev/null | tail -n +$((KEEP + 1)) | while read -r d; do rm -rf "$d" 2>/dev/null; done
fi

printf '%s  snapshot reason=%s dir=%s weblog_lines=%s llm_failures=%s\n' \
  "$(date '+%F %T')" "$REASON" "$DIR" \
  "$(wc -l < "$DIR/dsh-web.log" 2>/dev/null | tr -d ' ')" "${fails:-0}" >> "$LOG" 2>/dev/null
say "✅ 现场快照: $DIR"
exit 0
