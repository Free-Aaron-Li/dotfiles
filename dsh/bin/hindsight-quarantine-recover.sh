#!/bin/bash
# ══════════════════════════════════════════════════════════════════════════════
# hindsight-quarantine-recover.sh — 把被 consolidation 永久隔离的记忆重新排队，
# 并盯住「重新排队后是否又失败」——这是判断 8192 输出上限够不够的唯一阳性对照。
#
# 立规背景（2026-10-25 复核）：10-22 之后日志不再报 Unterminated string，
# 看着像修好了；实际是 82 条记忆被 `marking consolidation_failed_at` 永久跳过，
# 日志自然不再提。要救回来走 POST /v1/default/banks/{bank}/consolidation/recover，
# 但那会真烧本地算力（单条约 300–600s），所以必须挑「游戏本空闲」的窗口。
#
# 用法：hindsight-quarantine-recover.sh [bank]        # 默认 learning
#   环境：QRN_WAIT_UNTIL=23:00  等到这个时刻且 GPU 空闲才开始
#         QRN_MAX_GPU=0         0=不等 GPU（默认）；>0 才要求 GPU 利用率低于该值。
#                               注意 hindsight 自己就会把游戏本 GPU 打到 98–100%，等空闲往往永远等不到
#         QRN_POLL=60           等待/监控的采样间隔（秒）
#         QRN_MONITOR_MIN=45    恢复后监控多久（分钟）
#         QRN_GAME=test_@10.10.10.13   游戏本 SSH 目标
# 行为：写 ~/.dsh/logs/hindsight-quarantine-recover.log；结束时 notify
#       （再次失败 ⇒ warn，未再失败 ⇒ info）。退出码恒为 0（作业外壳约定）。
# ══════════════════════════════════════════════════════════════════════════════
set -u

BANK="${1:-learning}"
WAIT_UNTIL="${QRN_WAIT_UNTIL:-23:00}"
MAX_GPU="${QRN_MAX_GPU:-0}"
POLL="${QRN_POLL:-60}"
MONITOR_MIN="${QRN_MONITOR_MIN:-45}"
GAME="${QRN_GAME:-test_@10.10.10.13}"
API="http://127.0.0.1:9077/v1/default/banks/coding-agent::${BANK}"   # 注意：recover 路由只认未编码的 bank id（encoded 会 404），/stats 两种都行
LOG="${QRN_LOG:-$HOME/.dsh/logs/hindsight-quarantine-recover.log}"
DLOG="$HOME/.hindsight/profiles/coding-agent.log"
NOTIFY="$HOME/.files/dsh/bin/lib/notify.sh"

log() { printf '%s %s\n' "[$(date '+%F %T')]" "$*" >>"$LOG"; echo "[$(date '+%F %T')] $*"; }
stats() {
  curl -s --max-time 5 "$API/stats" 2>/dev/null \
    | python3 -c 'import json,sys;d=json.load(sys.stdin);print("%s/%s"%(d.get("failed_consolidation"),d.get("pending_consolidation")))' 2>/dev/null \
    || echo "?/?"
}
gpu_util() {
  ssh -o ControlMaster=no -o ConnectTimeout=5 -o BatchMode=yes "$GAME" \
      "nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits" 2>/dev/null \
    | head -1 | tr -d ' %' | tr -cd '0-9'
}

mkdir -p "$(dirname "$LOG")"
log "=== 启动：bank=$BANK 等待窗口 ${WAIT_UNTIL} 且 GPU ≤ ${MAX_GPU}%（目标 ${GAME}）"
log "起始 隔离/待办 = $(stats)"

# ── ① 等窗口：到点 + GPU 空闲 ────────────────────────────────────────────────
DEADLINE=$(( $(date +%s) + 6 * 3600 ))
while :; do
  NOW="$(date '+%H:%M')"
  if [ "$NOW" \> "$WAIT_UNTIL" ] || [ "$NOW" = "$WAIT_UNTIL" ]; then
    U="$(gpu_util)"
    if [ "$MAX_GPU" = "0" ]; then
      log "窗口就绪：${NOW}（QRN_MAX_GPU=0，不做 GPU 门限；当前 GPU ${U:-?}%）"
      break
    fi
    if [ -z "$U" ]; then
      log "时间到但查不到 GPU（ssh 失败），按繁忙处理，继续等"
    elif [ "$U" -le "$MAX_GPU" ] 2>/dev/null; then
      log "窗口就绪：${NOW}，GPU ${U}%"
      break
    else
      log "时间到但 GPU 仍忙（${U}% > ${MAX_GPU}%），继续等"
    fi
  fi
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    log "等待超时（6h），放弃这次恢复"
    "$NOTIFY" info "隔离记忆未重排：等待窗口超时" \
      --component hindsight-daemon --persona anna \
      --cause "等到 ${WAIT_UNTIL} 之后游戏本 GPU 仍持续繁忙" \
      --advice "换一个空闲时段重跑 hindsight-quarantine-recover.sh $BANK" >/dev/null 2>&1 || true
    exit 0
  fi
  sleep "$POLL"
done

# ── ② 打点 → recover → 复核 ─────────────────────────────────────────────────
BEFORE="$(stats)"
MARK="$(wc -l <"$DLOG" 2>/dev/null || echo 0)"
RESP="$(curl -s -X POST --max-time 30 "$API/recover" 2>&1 | head -c 400)"
AFTER="$(stats)"
log "recover 响应：${RESP}"
log "隔离/待办 before=${BEFORE} after=${AFTER}"

# ── ③ 监控：重排后是否再次被隔离 ────────────────────────────────────────────
END=$(( $(date +%s) + MONITOR_MIN * 60 ))
while [ "$(date +%s)" -lt "$END" ]; do
  sleep 300
  CUR="$(stats)"
  NEW="$(tail -n +"$((MARK + 1))" "$DLOG" 2>/dev/null | grep -ac 'marking consolidation_failed_at' || true)"
  NEW="${NEW:-0}"
  log "监控中：隔离/待办=${CUR}，重排后新增隔离=${NEW}"
done

FINAL="$(stats)"
NEWT="$(tail -n +"$((MARK + 1))" "$DLOG" 2>/dev/null | grep -ac 'marking consolidation_failed_at' || true)"
NEWT="${NEWT:-0}"
log "=== 结束：bank=$BANK 最终 隔离/待办=${FINAL}，重排后新增隔离=${NEWT}"

if [ "$NEWT" -gt 0 ]; then
  "$NOTIFY" warn "隔离记忆重排后又失败（${BANK}）" \
    "重排后 ${MONITOR_MIN} 分钟内又有 ${NEWT} 条被永久隔离；最终 隔离/待办 = ${FINAL}" \
    --component hindsight-daemon --persona kagemusha \
    --points "这是阳性对照：说明 8192 输出上限对这类记忆确实不够" \
    --cause "单条记忆的 consolidation 输出需求 > HINDSIGHT_API_CONSOLIDATION_MAX_COMPLETION_TOKENS=8192，JSON 被硬截断" \
    --advice "下一步二选一：把 SOURCE_FACTS_MAX_TOKENS 1024→896 压需求，或在游戏本上抬 num_ctx 后再抬 8192→12288（当前 num_ctx=16384，直接抬会变 400）" \
    --detail "日志 ${LOG}；脚本 hindsight-quarantine-recover.sh" >/dev/null 2>&1 || true
else
  "$NOTIFY" info "隔离记忆已重排且未再失败（${BANK}）" \
    "重排后 ${MONITOR_MIN} 分钟无新增隔离；最终 隔离/待办 = ${FINAL}" \
    --component hindsight-daemon --persona anna \
    --points "8192 输出上限对这批记忆够用" \
    --detail "日志 ${LOG}；如需继续，可对 life/harness/im 逐个重排" >/dev/null 2>&1 || true
fi
exit 0
