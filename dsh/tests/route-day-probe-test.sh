#!/bin/bash
# ~/.files/dsh/tests/route-day-probe-test.sh — 游戏本 11434 探活 + 档位粘性（先生 2026-09-29 令）离线回归
#   规则（先生令：「游戏本离线时别再切到死端点」⇒ 给出 A/B 两案，先生选 B「端点探活 + 粘性」）：
#     ⇒ 切 day 前必须探活游戏本 ollama（http://10.10.10.13:11434/api/version）
#     ⇒ 需**连续** DAY_PROBE_STICKY(2) 拍成功才放行；任何一次失败清零成功计数
#     ⇒ 连续失败 DAY_PROBE_WARN_FAILS(3) 拍只提示一次（避免刷屏）
#     ⇒ night 档（也用游戏本）与 promote_to_day（游戏结束回 day）同样设门；wake_up 探活不通则不切 day
#   背景：2026-09-29 09:13 游戏本关机后，旧实现「窗口外 → 归一 day」不检查端点死活 ⇒ 一拍内
#         「切 day → 停按需拉起的 Mac ollama → 显存被占 → 降级 mac」反复横跳（当日「已停」16 次）。
# 手法：抽 route.sh 函数区 source；假 curl（FAKE_PROBE_OK 决定成败、记数）；临时 HOME/档位文件；
#       并**原样抽出脚本里 watch「窗口外」day 分支的文本**用 eval 跑（不写副本，杜绝测到假代码）。
set -uo pipefail
ROUTE="$HOME/.files/dsh/bin/hindsight-route.sh"
[ -f "$ROUTE" ] || { echo "找不到 $ROUTE"; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
HOME_T="$TMP/home"; mkdir -p "$HOME_T/.dsh" "$TMP/bin" "$HOME_T/.hindsight/profiles/routes"
N=$(grep -n '^case "\$MODE" in' "$ROUTE" | head -1 | cut -d: -f1)
if [ -z "$N" ] || [ "$N" -lt 100 ]; then echo "抽不到函数区边界（N=${N}）"; exit 2; fi
sed -n "1,$((N-1))p" "$ROUTE" > "$TMP/funcs.sh" || exit 2
cat > "$TMP/bin/curl" <<'SH'
#!/bin/bash
echo "curl $*" >> "$FAKE_CURL_LOG"
[ "${FAKE_PROBE_OK:-0}" = "1" ] && exit 0 || exit 7
SH
chmod +x "$TMP/bin/curl"
export HOME="$HOME_T" PATH="$TMP/bin:$PATH"
export FAKE_CURL_LOG="$TMP/curl.log"; : > "$FAKE_CURL_LOG"
export DAY_PROBE_STATE="$HOME_T/.dsh/laptop-day-probe.state"
export DAY_PROBE_WARN_MARK="$HOME_T/.dsh/laptop-day-probe.warned"
ENV_FILE="$HOME_T/.hindsight/profiles/coding-agent.env"
mkdir -p "$(dirname "$ENV_FILE")"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✅ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ❌ $1"; }
chk(){ [ "$2" = "$3" ] && ok "$1（=$2）" || no "$1：期望 [$3] 实际 [$2]"; }
say(){ echo; echo "── $1"; }
state(){ cat "$DAY_PROBE_STATE" 2>/dev/null || echo none; }
tier(){ printf 'HINDSIGHT_ROUTE_TIER=%s\nHINDSIGHT_API_LLM_MODEL=m\nHINDSIGHT_API_LLM_BASE_URL=u\n' "$1" > "$ENV_FILE"; }
BRANCH=$(awk '/^            if is_day_route; then :$/{f=1} f{print} f&&/^            fi$/{exit}' "$ROUTE")
[ -n "$BRANCH" ] || { echo "抓不到 watch 的 day 分支文本"; exit 2; }
run_branch(){   # $1=本拍探活(0/1)  $2=当前档位  $3=是否接管 nlog
  ( set -u
    tier "$2"
    source "$TMP/funcs.sh" >/dev/null 2>&1
    up="$1"; BRLOG="$TMP/branch.log"; : > "$BRLOG"
    : > "$HOME_T/.dsh/hindsight-route.log"
    FAKE_PROBE_OK="$1" export FAKE_PROBE_OK
    apply_route(){ echo "APPLY:$1" >> "$BRLOG"; }
    route_switch_ok(){ return 0; }
    [ "$3" = "1" ] && nlog(){ echo "NLOG:$*" >> "$BRLOG"; }
    eval "$BRANCH" ) >/dev/null 2>&1
}
ac(){ local n; n=$(grep -c -e "$1" "$TMP/branch.log" 2>/dev/null); echo "${n:-0}"; }
lg(){ local n; n=$(grep -c -e "$1" "$HOME_T/.dsh/hindsight-route.log" 2>/dev/null); echo "${n:-0}"; }

echo "== route.sh 游戏本探活 + 档位粘性回归（先生 2026-09-29 令「切 day 前探活 + 粘性」） =="

say "T1 粘性：连续成功 2 拍才放行（第 1 拍成功也不切）"
rm -f "$DAY_PROBE_STATE" "$DAY_PROBE_WARN_MARK"; tier night
run_branch 1 night 1
chk "第 1 拍成功仍不切 day（粘性）" "$(ac 'APPLY')" "0"
chk "状态 = 连续成功 1 / 失败 0" "$(state)" "1 0"
run_branch 1 night 1
chk "第 2 拍成功 ⇒ 切 day" "$(ac 'APPLY:day')" "1"
chk "切 day 日志已记" "$(lg '已切回 day 档')" "1"
chk "状态 = 连续成功 2 / 失败 0" "$(state)" "2 0"

say "T2 探活失败：不切 day、清零成功计数、写明日志"
run_branch 0 night 1
chk "失败拍不切 day" "$(ac 'APPLY')" "0"
chk "失败拍清零成功计数" "$(state)" "0 1"
chk "日志写明探活未通过" "$(lg '探活未通过')" "1"

say "T3 成功后被打断 ⇒ 重新从头连续（一次侥幸成功不足以回档）"
run_branch 1 night 1
run_branch 0 night 1            # 打断：清零
run_branch 1 night 1            # 只 1 拍成功
chk "打断后 1 拍成功仍不放行" "$(ac 'APPLY')" "0"
chk "状态 = 连续成功 1 / 失败 0" "$(state)" "1 0"

say "T4 已在该档 ⇒ 什么都不做（不切换、不告警）"
run_branch 0 day 1
chk "已在 day 档 ⇒ 无动作" "$(ac 'APPLY')$(ac '探活未通过')" "00"

say "T5 连续失败达阈值 ⇒ 只提示一次"
rm -f "$DAY_PROBE_STATE" "$DAY_PROBE_WARN_MARK"; : > "$TMP/nlog.log"
( source "$TMP/funcs.sh" >/dev/null 2>&1
  nlog(){ echo "$*" >> "$TMP/nlog.log"; }
  day_probe_tick 0; day_probe_tick 0
  echo "m2=$( [ -f "$DAY_PROBE_WARN_MARK" ] && echo yes || echo no )"
  day_probe_tick 0; day_probe_warn_once; day_probe_warn_once ) > "$TMP/t5.out" 2>&1
chk "失败 2 拍不提示（标记未落）" "$(grep -o 'm2=[a-z]*' "$TMP/t5.out")" "m2=no"
chk "失败 3 拍落提示标记" "$([ -f "$DAY_PROBE_WARN_MARK" ] && echo yes || echo no)" "yes"
chk "提示只发一次" "$(wc -l < "$TMP/nlog.log" | tr -d ' ')" "1"

say "T6 探活恢复 ⇒ 清提示标记（下次离线可再提示）」"
rm -f "$DAY_PROBE_STATE"; tier night
run_branch 1 night 0; run_branch 1 night 0
chk "恢复并切 day" "$(ac 'APPLY:day')" "1"
chk "提示标记已清" "$([ -f "$DAY_PROBE_WARN_MARK" ] && echo yes || echo no)" "no"

say "T7 静态断言（门槛钉在脚本里）"
chk "默认粘性 2 拍" "$(grep -c 'DAY_PROBE_STICKY:-2' "$ROUTE")" "1"
chk "默认提示阈值 3 拍" "$(grep -c 'DAY_PROBE_WARN_FAILS:-3' "$ROUTE")" "1"
chk "day 分支走 day_probe_tick" "$(grep -c 'elif day_probe_tick "\$up"; then' "$ROUTE")" "1"
chk "night 分支有探活门" "$(grep -c 'elif \[ "\$up" != "1" \]; then' "$ROUTE")" "1"
chk "promote_to_day 有探活门" "$(grep -c 'day_probe_tick ||' "$ROUTE")" "1"
chk "旧的无条件切 day 行已消失" "$(grep -c 'is_day_route || { route_switch_ok && apply_route day' "$ROUTE")" "0"
chk "wake_up 探活门存在" "$([ "$(grep -c 'laptop_llm_up && up=1' "$ROUTE")" -ge 1 ] && echo yes || echo no)" "yes"
chk "状态文件默认名" "$(grep -c 'laptop-day-probe.state' "$ROUTE")" "1"

echo
echo "== 结果：通过 $PASS / 失败 $FAIL =="
[ "$FAIL" = "0" ] || exit 1
