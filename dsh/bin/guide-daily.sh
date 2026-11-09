#!/bin/bash
# guide-daily.sh — 《高性价比人生指南》每日题单流水线（Daily Deck 指南侧，先生 2026-10-12 令建立）
#
# 做什么（一条命令跑完四件事）：
#   ① 同步书内容：~/env/life/guide/sync.py（GitHub raw → 本地快照 + 解析成条目；TTL 7 天，--force 强制重抓）
#   ② 出当日题单：~/env/life/guide/deck.py（先消费 App 写回的作答 → 推状态机 → 写 guide-today.json / .md）
#   ③ notify.sh 播报（Anna「日常·进度」）
#   ④ 带 --open 且今天有卡时，打开 Daily Deck.app
#
# 用法：
#   guide-daily.sh              # 同步（按 TTL）+ 出题单 + 播报
#   guide-daily.sh --open       # 同上，且今天有卡时弹窗
#   guide-daily.sh --prepare    # 静默：只刷新题单，不播报不弹窗（Daily Deck.app 启动时自调）
#   guide-daily.sh --audit      # 跑完流水线后做指南侧审计，写 guide/AUDIT.md
#   guide-daily.sh --dry        # 只读演练：不改任何文件
#   guide-daily.sh --force-sync # 强制重抓全部节文件
#
# 环境覆盖：GUIDE_DIR=<dir>（默认 ~/env/life/guide）  DAILY_DECK_APP=<path>  GUIDE_OPEN_APP=1  GUIDE_DUE=1
# 口径见 ~/env/life/guide/README.md：每日学习 5 条、复习上限 20 条、懂了进复习池、没懂留池明天再来。
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$HERE/lib/notify.sh" ]; then . "$HERE/lib/notify.sh"; fi
COMPONENT="guide-daily"
GD="${GUIDE_DIR:-$HOME/env/life/guide}"
APP="${DAILY_DECK_APP:-$HOME/Applications/Daily Deck.app}"

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
say() { [ "${QUIET:-0}" = "1" ] && return 0
        if declare -f notify >/dev/null 2>&1; then notify "$@" --component "$COMPONENT"; else log "notify: $*"; fi; }

OPEN="${GUIDE_OPEN_APP:-0}"
QUIET=0
DO_AUDIT=0
FORCE=""
case "${1:-}" in
  --open)       OPEN=1 ;;
  --prepare)    OPEN=0; QUIET=1 ;;
  --audit)      DO_AUDIT=1 ;;
  --dry)        export GUIDE_DRY=1 ;;
  --force-sync) FORCE="--force" ;;
  --help|-h)    sed -n '2,/^set -uo/p' "$0" | sed 's/^# \{0,1\}//' | sed '$d'; exit 0 ;;
esac

if [ ! -f "$GD/deck.py" ]; then
  say warn "指南题单脚本缺失" "$GD/deck.py 不存在" --persona anna
  exit 2
fi

# ---- ① 同步（TTL 由 sync.py 自己判断；失败不阻塞出题） -----------------------
SYNC_LINE=""
if [ "${GUIDE_DRY:-0}" != "1" ]; then
  SYNC_LINE="$(python3 "$GD/sync.py" $FORCE 2>&1 | tail -1)"
  log "sync: ${SYNC_LINE:-无输出}"
  case "$SYNC_LINE" in
    SYNC=fail*) say warn "指南书同步失败" "沿用本地快照继续出题（${SYNC_LINE}）" --persona anna ;;
  esac
fi

# ---- ② 出题单 ---------------------------------------------------------------
if [ "${GUIDE_DRY:-0}" = "1" ]; then
  out="$(python3 "$GD/deck.py" --dry 2>&1)"
else
  out="$(python3 "$GD/deck.py" 2>&1)"
fi
rc=$?
if [ "$rc" -ne 0 ]; then
  say warn "指南题单生成失败" "deck.py 退出码 $rc" --persona anna --points "$(printf '%s' "$out" | tail -3)"
  exit "$rc"
fi
LINE="$(printf '%s' "$out" | sed -n 's/^GUIDE_/GUIDE_/p' | tail -1)"
pick() { printf '%s' "$LINE" | sed -n "s/.*$1=\([0-9]*\).*/\1/p"; }
LEARN="$(pick GUIDE_LEARN)"; REVIEW="$(pick GUIDE_REVIEW)"; BACKLOG="$(pick GUIDE_BACKLOG)"
INTRO="$(pick GUIDE_INTRODUCED)"; GRAD="$(pick GUIDE_GRADUATED)"
KNOWN="$(pick RESULTS_KNOWN)"; UNKNOWN="$(pick RESULTS_UNKNOWN)"
for v in LEARN REVIEW BACKLOG INTRO GRAD KNOWN UNKNOWN; do eval "$v=\${$v:-0}"; done

sync_short="$(printf '%s' "$SYNC_LINE" | sed 's/^SYNC=//; s/ ITEMS=/ 条=/; s/ SECS=/ 节=/; s/ ADDED=/ 新增=/; s/ CHANGED=/ 变更=/; s/ REMOVED=/ 下架=/; s/ FETCHED=/ 抓取=/')"
POINTS="今日：学习 ${LEARN} 条 · 复习 ${REVIEW} 条；进度：已学 ${INTRO}/687 · 已毕业 ${GRAD}"
[ "$BACKLOG" -gt 0 ] && POINTS="${POINTS}；复习排队顺延 ${BACKLOG} 条"
[ "$KNOWN" != "0" ] || [ "$UNKNOWN" != "0" ] && POINTS="${POINTS}；本轮作答：懂 ${KNOWN} / 没懂 ${UNKNOWN}"
[ -n "$sync_short" ] && POINTS="${POINTS}；同步：${sync_short}"
POINTS="${POINTS}；题单：~/env/life/guide/guide-today.md"

if [ "${GUIDE_DRY:-0}" = "1" ]; then
  printf '%s\n' "$out"
  echo "[dry] 未写任何文件、未播报"
  exit 0
fi

if [ "$LEARN" -eq 0 ] && [ "$REVIEW" -eq 0 ]; then
  say info "指南打卡 · 今天没有要看的条目" "书已全部学完或今日无到期；Esc 关窗即可" --persona anna --points "$POINTS"
else
  say info "指南打卡 · ${LEARN} 学 + ${REVIEW} 复习" "先学习（Space 看答案，↑懂了 / ↓没懂），懂的条目明天起进入复习回顾" \
      --persona anna --points "$POINTS"
fi

# ---- ④ 弹窗 ----------------------------------------------------------------
if [ "$OPEN" = "1" ] && { [ "$LEARN" -gt 0 ] || [ "$REVIEW" -gt 0 ]; }; then
  if pgrep -f "Daily Deck.app/Contents/MacOS/DailyDeck" >/dev/null 2>&1; then
    echo "Daily Deck 已在运行，跳过重复打开"
  elif [ -d "$APP" ]; then
    open -a "$APP" && echo "已弹窗：$APP"
  else
    say warn "打卡弹窗缺失" "$APP 不存在，先看 ~/.files/dsh/apps/daily-deck/" --persona anna
  fi
fi

# ---- ⑤ 审计（guide/audit.py） ------------------------------------------------
AUDIT_PY="$GD/audit.py"
run_audit() {
  if [ ! -f "$AUDIT_PY" ]; then log "审计脚本缺失：$AUDIT_PY"; return 2; fi
  python3 "$AUDIT_PY" --write-report >/dev/null 2>&1; rc=$?
  line="$(python3 "$AUDIT_PY" 2>/dev/null | sed -n 's/^AUDIT=//p' | tail -1)"
  ae="$(printf '%s' "$line" | sed -n 's/^E\([0-9]*\).*/\1/p')"; ae="${ae:-?}"
  aw="$(printf '%s' "$line" | sed -n 's/.*|W\([0-9]*\)|.*/\1/p')"; aw="${aw:-?}"
  ai="$(printf '%s' "$line" | sed -n 's/.*|ITEMS=\([0-9]*\).*/\1/p')"; ai="${ai:-?}"
  if [ "$rc" -eq 0 ]; then
    log "指南审计：通过（0 错误 · ${aw} 提示 · ${ai} 条）"
    [ "$1" = "1" ] && say info "指南审计通过" "0 错误 · ${aw} 个提示 · 共 ${ai} 条" \
        --persona anna --points "报告：~/env/life/guide/AUDIT.md"
  else
    log "指南审计：${ae} 个错误 · ${aw} 个提示"
    [ "$1" = "1" ] && say warn "指南审计发现问题" "${ae} 个错误 · ${aw} 个提示，报告已写 ~/env/life/guide/AUDIT.md" \
        --persona anna --points "跑 python3 ~/env/life/guide/audit.py 看明细"
  fi
  return "$rc"
}

if [ "$DO_AUDIT" = "1" ]; then QUIET=0; run_audit 1; exit $?; fi
if [ "$QUIET" = "0" ] && [ "$(date '+%u')" = "7" ]; then log "周日自动审计"; run_audit 1; fi
exit 0
