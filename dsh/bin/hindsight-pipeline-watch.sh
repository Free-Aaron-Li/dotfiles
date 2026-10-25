#!/bin/bash
# ══════════════════════════════════════════════════════════════════════════════
# hindsight-pipeline-watch.sh — 记忆管线（consolidation / reflect）失败看护
#   立规背景 2026-09-27：daemon 日志出现「consolidation 持续 400 + 兜底成员已死」，
#   却没有被主动告警（当时 400 风暴由人工发现）⇒ 违反 §4「变化必须主动提示」。
#
#   判据（近 WINDOW 分钟，只看 coding-agent.log 的尾部）：
#     ① LLM batch call failed                    批次被 LLM 拒绝或超时
#     ② LLM member .* failed / no members left   所有 LLM 成员均失败（当前仅 1 个成员，无兜底）
#     ③ moved .* tasks to 'failed'               任务超过重试上限被丢弃
#     ④ Ollama HTTP error .. 400 Bad Request     上游 400（上下文超限 / 请求非法）
#     ⑤ 另注（2026-10-16）：consolidation 输出被 num_predict 硬截断会产生
#        「LLM batch call failed … non-retryable JSONDecodeError」，由判据①捕获；
#        该模式不会出现 400，别只盯 ④。详见技能 configure-hindsight-local-llm 的
#        references/2026-10-16-consolidation-输出截断-4096-JSON.md
#     ⑤ 永久隔离（2026-10-25 复核新增）：重试耗尽后记忆被标 consolidation_failed_at
#        永久跳过 —— 之后日志里**不再报错**，看起来「零错误」，实为静默丢记忆。
#        判据取 /stats 的 failed_consolidation 总和，只在该值「增长」时播报；首次运行
#        只记基线不播报。状态文件 ~/.dsh/hindsight-pipeline-watch.quarantine（HPW_QSTATE 可覆盖）
#   有命中 ⇒ notify warn（同一小时只播报一次，persona kagemusha）；退出码**恒为 0**
#   无命中 ⇒ 只写一行状态。原因：作业外壳 lib/job-run.sh 对非 0 退出会再发一条 alert，
#   故不靠退出码表达状态，只靠「命中即播报」。
#
#   用法：hindsight-pipeline-watch.sh [--dry]
#   环境：HPW_LOG（默认 ~/.hindsight/profiles/coding-agent.log）
#         HPW_WINDOW（分钟，默认 60）  HPW_STATE（去重状态文件）
# ══════════════════════════════════════════════════════════════════════════════
set -u
LOG="${HPW_LOG:-$HOME/.hindsight/profiles/coding-agent.log}"
WINDOW="${HPW_WINDOW:-60}"
STATE="${HPW_STATE:-$HOME/.dsh/hindsight-pipeline-watch.hour}"
SLOG="$HOME/.dsh/logs/hindsight-pipeline-watch.log"
DRY=0
[ "${1:-}" = "--dry" ] && DRY=1

[ -f "$LOG" ] || { echo "[$(date '+%F %T')] 跳过：日志不存在 $LOG"; exit 0; }

CUT="$(date -v-"${WINDOW}"M '+%Y-%m-%d %H:%M')"
TAIL="$(tail -40000 "$LOG" 2>/dev/null | awk -v c="$CUT" '$0 >= c')"
cnt(){ printf '%s\n' "$TAIL" | grep -acE "$1" || true; }

C_BATCH=$(cnt 'LLM batch call failed')
C_MEMBER=$(cnt 'LLM member .* failed|no members left')
C_FAILED=$(cnt "moved .* tasks to 'failed'")
C_400=$(cnt "Ollama HTTP error.*400 Bad Request")
TOTAL=$((C_BATCH + C_MEMBER + C_FAILED + C_400))

# 队列积压（仅供参考，不单独触发告警）
UNC=$(printf '%s\n' "$TAIL" | grep -a 'total_unconsolidated=' | tail -1 | sed -n 's/.*total_unconsolidated=\([0-9][0-9]*\).*/\1/p')
UNC=${UNC:-?}

# ── ⑤ 永久隔离计数（失败重试耗尽后被静默跳过的记忆）───────────────────────────
QSTATE="${HPW_QSTATE:-$HOME/.dsh/hindsight-pipeline-watch.quarantine}"
qbank(){ curl -s --max-time 3 "http://127.0.0.1:9077/v1/default/banks/coding-agent%3A%3A$1/stats" 2>/dev/null \
  | python3 -c 'import json,sys;print(int(json.load(sys.stdin).get("failed_consolidation") or 0))' 2>/dev/null || echo 0; }
QLEARN=$(qbank learning); QLIFE=$(qbank life); QHARN=$(qbank harness); QIM=$(qbank im)
QNOW=$((QLEARN + QLIFE + QHARN + QIM))
QPREV="$(cat "$QSTATE" 2>/dev/null || true)"
case "$QPREV" in ''|*[!0-9]*) QDELTA=0; QPREV="";; *) QDELTA=$((QNOW - QPREV));; esac
QNOTE="隔离=$QNOW(learning $QLEARN/life $QLIFE/harness $QHARN/im $QIM)"
[ "$QDELTA" -gt 0 ] && QNOTE="$QNOTE 新增=$QDELTA"

LINE="[$(date '+%F %T')] 近 ${WINDOW} 分钟：batch失败=$C_BATCH 成员失败=$C_MEMBER 任务丢弃=$C_FAILED 上游400=$C_400 ｜ 未合并=$UNC ｜ $QNOTE"
echo "$LINE"

[ -n "$QPREV" ] || [ "$DRY" = "1" ] || echo "$QNOW" > "$QSTATE" 2>/dev/null

if [ "$TOTAL" -eq 0 ]; then
  printf '%s\n' "$LINE" >> "$SLOG" 2>/dev/null || true
  if [ "$QDELTA" -gt 0 ] && [ "$DRY" != "1" ]; then
    QHOUR="$(date '+%Y%m%d%H')"
    if [ "$(cat "$QSTATE.hour" 2>/dev/null)" != "$QHOUR" ]; then
      "$HOME/.files/dsh/bin/lib/notify.sh" warn "记忆被静默隔离" \
        "又有 ${QDELTA} 条记忆在 consolidation 失败重试耗尽后被永久跳过（累计 ${QNOW} 条：learning ${QLEARN}、life ${QLIFE}、harness ${QHARN}、im ${QIM}）" \
        --component hindsight-daemon --persona kagemusha \
        --points "隔离后日志不再报错 ⇒ 单看日志会误判为「零错误」；这些记忆不会生成 observation" \
        --cause "单条记忆的 consolidation 输出需求超过 HINDSIGHT_API_CONSOLIDATION_MAX_COMPLETION_TOKENS=8192，JSON 被硬截断 ⇒ 判 non-retryable，重试与二分拆分都救不回来" \
        --advice "先看 ~/.dsh/logs/hindsight-pipeline-watch.log 与 coding-agent.log 的 CONSOLIDATION 段；改配置后可用 POST /v1/default/banks/{bank}/consolidation/recover 让它们重新排队（会再次消耗本地算力）" \
        --detail "看护脚本 hindsight-pipeline-watch.sh 的 ⑤ 判据（2026-10-25 复核新增，取 /stats 的 failed_consolidation）" \
        >/dev/null 2>&1 || true
      echo "$QHOUR" > "$QSTATE.hour" 2>/dev/null || true
    fi
    echo "$QNOW" > "$QSTATE" 2>/dev/null || true
  fi
  exit 0
fi

HOUR="$(date '+%Y%m%d%H')"
if [ "$(cat "$STATE" 2>/dev/null)" = "$HOUR" ]; then
  echo "（本小时已播报过，不重复）"
  exit 0
fi
if [ "$DRY" = "1" ]; then
  echo "（--dry：跳过播报，状态文件未更新）"
  exit 0
fi

"$HOME/.files/dsh/bin/lib/notify.sh" warn "记忆管线失败" \
  "近 ${WINDOW} 分钟 consolidation/反射调用失败：批次失败 ${C_BATCH}、LLM 成员失败 ${C_MEMBER}、任务丢弃 ${C_FAILED}、上游 400 ${C_400}（当前只有 1 个 LLM 成员，无兜底 ⇒ 重试耗尽即丢任务）" \
  --component hindsight-daemon --persona kagemusha \
  --points "未合并记忆 ${UNC} 条；游戏本 ollama qwen3:8b（num_ctx=16384）为唯一成员；未合并数取自日志末次 total_unconsolidated，可能陈旧" \
  --cause "批次超出本地上下文上限（400）、**输出被 num_predict 硬截断致 JSON 未闭合**，或游戏本不可达；失败重试 3 次后任务转 failed" \
  --advice "查 ~/.hindsight/profiles/coding-agent.log 的 CONSOLIDATION 段；必要时下调 HINDSIGHT_API_CONSOLIDATION_LLM_BATCH_SIZE（当前 1）或恢复兜底成员" \
  --detail "看护脚本 hindsight-pipeline-watch.sh（2026-09-27 立；每 5 分钟跑一次，同小时只播报一次）" \
  >/dev/null 2>&1 || echo "⚠️ 播报失败（notify.sh 返回非零）"

echo "$HOUR" > "$STATE" 2>/dev/null || true
printf '%s 已播报：batch=%s member=%s failed=%s 400=%s\n' "[$(date '+%F %T')]" "$C_BATCH" "$C_MEMBER" "$C_FAILED" "$C_400" >> "$SLOG" 2>/dev/null || true
exit 0
