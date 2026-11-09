#!/bin/bash
# ============================================================
# memsearch 维护任务固定触发（补插件「触发饥饿」）—— 2026-09-25
#
# 背景：@zilliz/memsearch-dsh 只挂两个维护触发点
#   ① index.js:63  MAINTENANCE_INTERVAL_MS = 6h 的 setInterval（:1388-1400）
#      —— 计时器随每次 dsh web 重启重置，而本机重启节奏很密 ⇒ 几乎跑不满 6h
#   ② ctx.on('session/disposed')（:1402-1410）—— web 会话长期不 dispose，很少响
# 结果：维护任务实际从未被调用，.maintenance-state.json 停在 2026-09-17（8 天）。
#   判据：due-state 只在任务真正执行后写 state（memsearch/maintenance.py:132-137），
#         skip 分支只 continue、不写 state（:96-99）⇒ 状态长期不动 = 从未被调用。
#
# 本脚本由 launchd com.user.memsearch-maintenance 每日 11:35 调用。
# runner 自带 24h due-state 门控：内容没变会直接 skip（不调云端），真有新内容才消耗。
# 用法：可手动跑；MEMSEARCH_MAINT_FORCE=1 可强制忽略 due-state。
#
# 审计口径（2026-09-25 先生定）：**成功也写审计链** —— 每次运行一条，OK / FAIL / SKIP 都留痕。
# ============================================================
set -uo pipefail
export PATH="/Users/lijc/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export HOME="/Users/lijc"

RUNNER="$HOME/.dsh/profiles/web/node_modules/@zilliz/memsearch-dsh/scripts/maintenance-runner.py"
LOGDIR="$HOME/.dsh/logs"
LOG="$LOGDIR/memsearch-maintenance.log"
AUDIT="$HOME/env/dsh/scripts/security/audit-log.py"
PROJECTS=("$HOME/env/harness" "$HOME/env/life" "$HOME/env/learning")

mkdir -p "$LOGDIR"; touch "$LOG"
log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }

# 每次运行都写审计链（先生 2026-09-25 决定：成功也留痕）
audit() {
    local result
    result=$(printf '%s' "$1" | tr '\n' ' ' | cut -c1-380)
    python3 "$AUDIT" \
        "定时作业：memsearch 维护" \
        "launchd com.user.memsearch-maintenance（每日 11:35）" \
        "maintenance-runner.py --platform dsh（harness/life/learning）${FORCE:+ --force}" \
        "${result:--}" \
        "日志 ~/.dsh/logs/memsearch-maintenance.log" >> "$LOG" 2>&1 || log "WARN 审计写入失败"
}

# 自锁：防止手动跑与 11:35 定时跑撞车。
# 实测教训（2026-09-25 首次试跑 + 定时跑同时发生）：runner 的 per-task 锁会让部分任务
# 变成 locked 被跳过，且两个实例对同一个 .maintenance-state.json 做读-改-写，会互相覆盖。
LOCKDIR="$LOGDIR/.memsearch-maintenance.lock"
if ! mkdir "$LOCKDIR" 2>/dev/null; then
    if [[ -n "$(find "$LOCKDIR" -maxdepth 0 -mmin +120 2>/dev/null)" ]]; then
        rm -rf "$LOCKDIR"
        mkdir "$LOCKDIR" 2>/dev/null || { log "另一实例在跑，跳过"; audit "SKIP：另一实例在跑"; exit 0; }
    else
        log "另一实例在跑，跳过"; audit "SKIP：另一实例在跑"; exit 0
    fi
fi
trap 'rmdir "$LOCKDIR" 2>/dev/null' EXIT

if [[ ! -f "$RUNNER" ]]; then
    log "跳过：插件 runner 不存在（memsearch-dsh 已卸载？）$RUNNER"
    audit "SKIP：插件 runner 不存在（memsearch-dsh 已卸载？）"
    exit 0
fi

FORCE=""
[[ "${MEMSEARCH_MAINT_FORCE:-0}" == "1" ]] && FORCE="--force"

RESULT="OK"; DETAIL=""; SUMMARY=""
for P in "${PROJECTS[@]}"; do
    MD="$P/.memsearch"
    [[ -d "$MD/memory" ]] || continue
    ERR=$(mktemp)
    OUT=$(cd "$P" && MEMSEARCH_NO_WATCH=1 python3 "$RUNNER" --platform dsh \
            --project-dir "$P" --memsearch-dir "$MD" --json-output $FORCE 2>"$ERR")
    RC=$?
    if [[ $RC -ne 0 ]]; then
        RESULT="FAIL"
        TAIL=$(tail -c 400 "$ERR" | tr '\n' ' ')
        log "❌ $P rc=$RC :: $TAIL"
        DETAIL="$DETAIL | $P rc=$RC: $TAIL"
        SUMMARY="$SUMMARY ${P##*/}:rc=$RC"
    else
        ACT=$(printf '%s' "$OUT" | python3 -c "
import sys, json
try:
    print(','.join('%s=%s' % (t.get('task'), t.get('action')) for t in json.load(sys.stdin)))
except Exception:
    print('(解析失败)')
" 2>/dev/null)
        log "✅ $P :: ${ACT:-（无输出）}"
        SUMMARY="$SUMMARY ${P##*/}:${ACT:-?}"
    fi
    rm -f "$ERR"
done

# 日志封顶（保留最近 1500 行）
if [[ $(wc -l < "$LOG" 2>/dev/null || echo 0) -gt 2000 ]]; then
    tail -n 1500 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi

log "=== 结束（${RESULT}）==="
if [[ "$RESULT" == "OK" ]]; then
    audit "OK$SUMMARY"
else
    audit "FAIL$SUMMARY |$DETAIL"
fi
exit 0
