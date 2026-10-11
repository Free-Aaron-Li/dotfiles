#!/bin/bash
# ~/.files/dsh/tests/route-pool-clear-test.sh — 清池判据（先生 2026-10-11 B2 令）离线回归
#
#   规则（先生 2026-10-11 裁定 B2）：清池＝kickstart -k 会掐死在跑 retain（当日实测 6 次清池／
#   76 次连接错误，其中一次掐断在跑任务并把整批 retain 烧成 failed）⇒ 只有**真卡死**才清：
#     (1) 错误距今 ≥ POOL_CLEAR_STUCK_SECS(180s)；(2) 错误后 daemon 无推进；
#     (3) 当前无槽占用（最后一条 WORKER_STATS ≤180s 且 `slots=0/`、无 consolidation/retain 计数）；
#     并连续 POOL_CLEAR_STUCK_TICKS(2) 拍确认；POOL_CLEAR_AUTO=0 则彻底关闭自动清池。
#
# 手法：把 hindsight-route.sh 的 pool_clear_if_new_error 函数整段抽到临时文件 source，
#       PATH 前置假 launchctl / nc，$PROF 指向临时日志，$HOME 指向临时目录隔离状态文件。
set -uo pipefail

ROUTE="$HOME/.files/dsh/bin/hindsight-route.sh"
[ -f "$ROUTE" ] || { echo "找不到 $ROUTE"; exit 2; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
HOME_T="$TMP/home"; PROF_T="$TMP/prof"; BIN_T="$TMP/bin"
mkdir -p "$HOME_T/.dsh" "$PROF_T" "$BIN_T"
export FAKE_KICK_LOG="$TMP/kick.log"; : > "$FAKE_KICK_LOG"
cat > "$BIN_T/launchctl" <<'SH'
#!/bin/bash
echo "$*" >> "$FAKE_KICK_LOG"; exit 0
SH
cat > "$BIN_T/nc" <<'SH'
#!/bin/bash
exit "${FAKE_NC_RC:-0}"
SH
chmod +x "$BIN_T/launchctl" "$BIN_T/nc"
export PATH="$BIN_T:$PATH"

awk '/^pool_clear_if_new_error\(\)/{f=1} /^apply_route\(\)/{f=0} f' "$ROUTE" > "$TMP/func.sh"
grep -q 'pool_clear_if_new_error()' "$TMP/func.sh" || { echo "抽函数失败"; exit 2; }
# shellcheck disable=SC1090
source "$TMP/func.sh"

PROF="$PROF_T"; export HOME="$HOME_T"
LOG="$PROF_T/coding-agent.log"
log(){ echo "$*" >> "$TMP/log.txt"; }
nlog(){ echo "NLOG:$*" >> "$TMP/log.txt"; }

PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  ✓ %s\n' "$1"; }
no(){ FAIL=$((FAIL+1)); printf '  ✗ %s\n' "$1"; }
ts_ago(){ date -v-"$1"S +'%Y-%m-%d %H:%M:%S'; }
put(){ printf '%s,%s - %s\n' "$(ts_ago "$1")" "${2:-000}" "${3:-}" >> "$LOG"; }
reset_state(){ : > "$TMP/log.txt"; : > "$FAKE_KICK_LOG"; : > "$LOG"; rm -f "$HOME_T/.dsh/".hindsight-*; }
kicks(){ wc -l < "$FAKE_KICK_LOG" | tr -d ' '; }
said(){ grep -q "$1" "$TMP/log.txt"; }
STATS_IDLE='hindsight_api.worker.poller - [WORKER_STATS] worker=oppc.local slots=0/10 | reserved: [consolidation=0/2(avail=2)] | shared=0/8(avail=8) | global: pending=3'
STATS_BUSY='hindsight_api.worker.poller - [WORKER_STATS] worker=oppc.local slots=1/10 | reserved: [consolidation=0/2(avail=2)] | shared=1/8(avail=7) | global: pending=3'
ERR='hindsight_api.engine.providers.openai_compatible_llm - Ollama connection error (attempt 1/2): '

echo "T1 错误太新（30s）⇒ 不清池"
reset_state; put 30 000 ""; put 30 196 "$ERR"; put 10 000 "$STATS_BUSY"; pool_clear_if_new_error
[ "$(kicks)" = 0 ] && ok "未 kickstart" || no "错误地 kickstart 了 $(kicks) 次"

echo "T2 错误旧但仍有槽占用（slots=1/10）⇒ 不清池"
reset_state; put 400 196 "$ERR"; put 20 000 "$STATS_BUSY"; pool_clear_if_new_error
[ "$(kicks)" = 0 ] && ok "未 kickstart（不掐死在跑槽）" || no "错误地 kickstart 了 $(kicks) 次"

echo "T3 错误旧、槽空闲，但错误之后 daemon 仍在派活 ⇒ 不清池"
reset_state; put 400 196 "$ERR"; put 60 000 "hindsight_api.worker.poller - [WORKER_TASK] op=abc type=batch_retain"; put 20 000 "$STATS_IDLE"; pool_clear_if_new_error
[ "$(kicks)" = 0 ] && ok "未 kickstart（有推进）" || no "错误地 kickstart 了 $(kicks) 次"

echo "T4 真卡死第 1 拍 ⇒ 只计数、不清池"
reset_state; put 400 196 "$ERR"; put 20 000 "$STATS_IDLE"; pool_clear_if_new_error
[ "$(kicks)" = 0 ] && ok "第 1 拍未 kickstart" || no "第 1 拍就 kickstart 了"
[ "$(cat "$HOME_T/.dsh/.hindsight-pool-clear-stuck" 2>/dev/null)" != "" ] && ok "已记卡死计数" || no "未记卡死计数"
said '第 1/2 拍确认中' && ok "日志写明确认中" || no "日志缺少确认说明"

echo "T5 真卡死第 2 拍（同 ts）⇒ 清池 1 次"
pool_clear_if_new_error
[ "$(kicks)" = 1 ] && ok "第 2 拍 kickstart 1 次" || no "kickstart 次数=$(kicks)"
said '确认卡死' && ok "日志写明确认卡死" || no "日志缺少确认卡死"
[ "$(cat "$HOME_T/.dsh/.hindsight-pool-clear-stuck" 2>/dev/null)" = "" ] && ok "计数已清零" || no "计数未清零"

echo "T6 300s 防抖：清池后立刻换新 ts 再卡死 2 拍 ⇒ 不清池；把 last-kick 拨回 400s 前 ⇒ 清池"
reset_state; ts_new=$(ts_ago 400); put 400 196 "$ERR"; put 20 000 "$STATS_IDLE"
echo "$(date +%s)" > "$HOME_T/.dsh/.hindsight-last-kick"
pool_clear_if_new_error; pool_clear_if_new_error
[ "$(kicks)" = 0 ] && ok "防抖窗口内未 kickstart" || no "防抖失效，kickstart 了 $(kicks) 次"
printf '%s\n' "$(( $(date +%s) - 400 ))" > "$HOME_T/.dsh/.hindsight-last-kick"
pool_clear_if_new_error
[ "$(kicks)" = 1 ] && ok "窗口外 kickstart 1 次" || no "窗口外未 kickstart（$(kicks)）"

echo "T7 连接错误是 HTTP 错误的级联（前 5 行有 LLM member failed）⇒ 不清池"
reset_state; put 400 000 "x - ERROR - LLM member 1 failed: HTTP 500"; put 400 196 "$ERR"; put 20 000 "$STATS_IDLE"
pool_clear_if_new_error; pool_clear_if_new_error
[ "$(kicks)" = 0 ] && ok "未 kickstart" || no "错误地 kickstart 了"
said '级联' && ok "日志写明级联" || no "日志缺少级联说明"

echo "T8 POOL_CLEAR_AUTO=0 ⇒ 自动清池彻底关闭"
reset_state; put 400 196 "$ERR"; put 20 000 "$STATS_IDLE"
POOL_CLEAR_AUTO=0 pool_clear_if_new_error; POOL_CLEAR_AUTO=0 pool_clear_if_new_error
[ "$(kicks)" = 0 ] && ok "未 kickstart" || no "关闭开关失效"
said '自动清池已关闭' && ok "日志写明已关闭" || no "日志缺少关闭说明"

echo "T9 真卡死但 9077 不监听（nc 失败）⇒ 不清池"
reset_state; put 400 196 "$ERR"; put 20 000 "$STATS_IDLE"
FAKE_NC_RC=1 pool_clear_if_new_error; FAKE_NC_RC=1 pool_clear_if_new_error
[ "$(kicks)" = 0 ] && ok "未 kickstart" || no "端口不通仍 kickstart"

echo "T10 日志里没有连接错误 ⇒ 直接返回"
reset_state; put 20 000 "$STATS_IDLE"; pool_clear_if_new_error
[ "$(kicks)" = 0 ] && ok "未 kickstart" || no "无错误却 kickstart"

echo "T11 坏时间戳 ⇒ 不清池"
reset_state; printf '不是时间戳 - Ollama connection error (attempt 1/2): \n' >> "$LOG"; put 20 000 "$STATS_IDLE"
pool_clear_if_new_error
[ "$(kicks)" = 0 ] && ok "未 kickstart" || no "坏时间戳仍 kickstart"

echo
printf 'route-pool-clear-test：%s 通过 / %s 失败\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
