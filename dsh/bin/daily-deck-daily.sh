#!/usr/bin/env bash
# Daily Deck 每日定时（launchd 21:40 用）：
#   ① 静默刷新单词题单  english-daily.sh --prepare
#   ② 静默刷新指南题单  guide-daily.sh --prepare
#   ③ 合并成一条通知（避免两侧各播一次）
#   ④ 任一侧有卡就弹出 Daily Deck（已在运行则不重复打开）
# 用法：
#   daily-deck-daily.sh              # 正常：刷新 + 播报 + 有卡弹窗
#   daily-deck-daily.sh --no-open    # 只刷新 + 播报
#   daily-deck-daily.sh --dry        # 只刷新 + 打印，不播报不弹窗
#   daily-deck-daily.sh --audit      # 额外跑两侧审计
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$HERE/lib/notify.sh" ]; then . "$HERE/lib/notify.sh"; fi
COMPONENT="daily-deck"
APP="${DAILY_DECK_APP:-$HOME/Applications/Daily Deck.app}"
VA="$HOME/env/learning/vocab"
GD="${GUIDE_DIR:-$HOME/env/life/guide}"
DRY=0; OPEN=1; AUDIT=0
for a in "$@"; do
  case "$a" in
    --dry)     DRY=1 ;;
    --no-open) OPEN=0 ;;
    --audit)   AUDIT=1 ;;
    -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
    *) echo "未知参数：$a" >&2; exit 2 ;;
  esac
done
say() { if declare -f notify >/dev/null 2>&1; then notify "$@" --component "$COMPONENT"; else echo "notify: $*"; fi; }
log() { echo "[$(date '+%F %T')] $*"; }

bash "$HERE/english-daily.sh" --prepare || log "单词侧刷新失败（不阻塞）"
bash "$HERE/guide-daily.sh"   --prepare || log "指南侧刷新失败（不阻塞）"

STATS="$(python3 - "$VA/review-today.json" "$GD/guide-today.json" <<'PY'
import json, sys
def load(p):
    try:
        return json.load(open(p, encoding="utf-8"))
    except Exception:
        return {}
w = load(sys.argv[1]); g = load(sys.argv[2]); st = g.get("stats") or {}
print("W=%d GL=%d GR=%d TOTAL=%d LEARNED=%d GRAD=%d" % (
    len(w.get("cards") or []), g.get("learn", 0), g.get("review", 0),
    st.get("total", 0), st.get("introduced", 0), st.get("graduated", 0)))
PY
)"
eval "$STATS"
HAS=0
[ "$W" -gt 0 ] && HAS=1
[ $((GL + GR)) -gt 0 ] && HAS=1
POINTS="📚 单词复习 ${W} 张；🧭 指南 学习 ${GL} · 复习 ${GR}（累计已学 ${LEARNED}/${TOTAL} · 毕业 ${GRAD}）"

if [ "$DRY" = 0 ]; then
  if [ "$HAS" = 1 ]; then
    say progress "Daily Deck 今日题单" "两侧题单已刷新" \
        --points "$POINTS" --advice "空格翻页 · ↑(k) 懂了/认识 · ↓(j) 没懂/不认识 · Esc 返回上一层"
  else
    say info "Daily Deck 今日无卡" "两侧都没有到期的卡，今晚不用复习" --points "$POINTS"
  fi
fi
if [ "$OPEN" = 1 ] && [ "$HAS" = 1 ] && [ "$DRY" = 0 ]; then
  if pgrep -f "Daily Deck.app/Contents/MacOS/DailyDeck" >/dev/null 2>&1; then
    log "Daily Deck 已在运行，跳过重复打开"
  else
    open -a "$APP" || log "打开 App 失败：$APP"
  fi
fi
if [ "$AUDIT" = 1 ]; then
  bash "$HERE/english-daily.sh" --audit || log "单词侧审计失败"
  bash "$HERE/guide-daily.sh"   --audit || log "指南侧审计失败"
fi
echo "DAILY_DECK=ok W=$W GL=$GL GR=$GR HAS=$HAS OPEN=$OPEN DRY=$DRY"
exit 0
