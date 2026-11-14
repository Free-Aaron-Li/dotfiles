#!/bin/bash
# ~/.files/dsh/bin/ecas-weekly-note-remind.sh
# 周日 22:00 「写 ECAS 周记」提醒（launchd 作业 com.user.ecas-weekly-note）
# 依 开发计划/周记/README.md：周日 22:00 定稿，30–45 分钟；只写事实、偏差、决策。
# 2026-11-14 立项（先生令「解决它」：原先只能口头提醒，现落成系统级定时通知）。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$HERE/lib/notify.sh"

VAULT="${ECAS_VAULT:-$HOME/doc/obsidian/work/ECAS}"
NOTEDIR="$VAULT/开发计划/周记"
wk="$(date +%G-W%V)"
target="$NOTEDIR/${wk}.md"

if [ -f "$target" ]; then
  lines="$(wc -l < "$target" | tr -d ' ')"
  state="已建（${lines} 行）"
else
  state="还没建 —— 复制 _模板.md 起稿"
fi

dirty="$(git -C "$VAULT" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"

notify alert "写 ECAS 周记 · ${wk}" "周日 22:00 定稿窗口：30–45 分钟，只写事实、偏差与决策，不写流水账" \
  --component ecas-weekly-note \
  --persona anna \
  --points "两拍节奏：21:50 滴答预热（建文件、摊素材）→ 22:00 这一拍收口定稿" \
           "本周文件：开发计划/周记/${wk}.md — ${state}；仓库待提交改动：${dirty} 个文件" \
           "三步：完成情况（对照 W1 \u00a76 缺口只写状态变化）→ 偏差与卡点 → 下周候选" \
           "决策只引编号（D09 \u00a715.4 / W1 \u00a75），不复制缺口表" \
           "历史周记不改结论，更正写在本周文件里" \
  --advice "回 DSH 说「写本周周记」，我按 README 与 _模板.md 起草，你只改结论" \
  --detail "提醒来源：~/doc/obsidian/work/ECAS/开发计划/周记/README.md（每周日 22:00）。launchd 作业：com.user.ecas-weekly-note（/Users/lijc/Library/LaunchAgents/com.user.ecas-weekly-note.plist）。要改时间改该 plist 的 StartCalendarInterval 后 kickstart。"

echo "[$(date '+%F %T')] reminded week=${wk} target_exists=$([ -f "$target" ] && echo yes || echo no) dirty=${dirty}"
