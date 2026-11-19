#!/bin/bash
# ~/.files/dsh/tests/ecas-health-watch-test.sh — ecas-health-watch.sh 离线回归
#   不 ssh、不弹真通知：用 fixture 文件 + 假 notify.sh，逐条断言「新事件该不该报、报成什么级别」。
#   跑法：bash ~/.files/dsh/tests/ecas-health-watch-test.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WATCH="${ECASW_WATCH:-$HERE/../bin/ecas-health-watch.sh}"
CORE="${ECASW_CORE:-$HERE/../bin/lib/ecas-health-core.py}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/ecaswtest.XXXXXX")"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
no(){ FAIL=$((FAIL+1)); printf '  \033[31m✗\033[0m %s\n' "$1"; }
chk(){ if [ "$2" = "$3" ]; then ok "$1（$2）"; else no "$1：期望 [$3] 实得 [$2]"; fi; }
has(){ if grep -qF -- "$2" "$NOTIFYLOG"; then ok "$1"; else no "$1：notify 里没有 [$2]"; fi; }
hasnt(){ if grep -qF -- "$2" "$NOTIFYLOG"; then no "$1：不该出现 [$2]"; else ok "$1"; fi; }

NOTIFYLOG="$TMP/notify.log"
: > "$NOTIFYLOG"
cat > "$TMP/fake-notify.sh" <<EOS
#!/bin/bash
printf '%s\n' "\$*" >> "$NOTIFYLOG"
EOS
chmod +x "$TMP/fake-notify.sh"

UB="$TMP/ub.jsonl"; CL="$TMP/cl.jsonl"
: > "$UB"; : > "$CL"

T=1000000
run_tick(){ # now [ub_fixture] [cl_fixture]
  T="$1"
  ECASW_NOW="$T" ECASW_STATE="$TMP/state" ECASW_LOGDIR="$TMP/logs" \
  ECASW_NOTIFY_CMD="$TMP/fake-notify.sh" ECASW_CORE="$CORE" ECASW_TESTDIR="$HERE" \
  ECASW_FIXTURE_UBUNTU="${2:-$UB}" ECASW_FIXTURE_CLOUD="${3:-$CL}" \
  ECASW_DISABLE_CLOUD="${ECASW_DISABLE_CLOUD:-0}" \
  bash "$WATCH" tick
}
count(){ wc -l < "$NOTIFYLOG" | tr -d ' '; }

echo "== A. 首次运行只建基线 =="
cat >> "$UB" <<'EOF'
{"ts":"2026-09-26T21:05:45+08:00","check":"fresh","status":"crit","event":"problem","detail":"最新数据 1 分钟前"}
{"ts":"2026-09-26T21:05:46+08:00","check":"fresh","status":"ok","event":"cleared","detail":"最新数据 1 分钟前"}
EOF
cat >> "$CL" <<'EOF'
{"ts":"2026-09-28 09:54:33+08:00","level":"警告","kind":"未知ClientId","detail":"账号 ecas-monitor 用了白名单外的 ClientId","ip":"10.10.10.123","client":"dpro66-collector-ubuntu","user":"ecas-monitor"}
EOF
run_tick $((T+300))
chk "基线阶段只发 2 条上线 info" "$(count)" "2"
has "建基线不补报历史 crit" "🛡 ECAS 健康看门已上线"
hasnt "建基线不补报历史 problem" "⚠️ ECAS 看门狗"

echo "== B. 新增 crit（fresh 属急件）→ critical =="
cat >> "$UB" <<'EOF'
{"ts":"2026-09-29T15:00:00+08:00","check":"fresh","status":"crit","event":"problem","detail":"最新数据 22 分钟前（2026-09-29 14:38），超过 10 分钟阈值"}
EOF
run_tick $((T+600))
chk "新增 1 条" "$(count)" "3"
has "fresh crit 升到 critical" "critical ⚠️ ECAS 看门狗：fresh 严重"
has "带原因" "超过 10 分钟阈值"
has "带处置建议" "数据停更：先看 DTU 与采集器"
chk "检查项状态已记来源" "$(grep -c '^chk.ubuntu.fresh=crit' "$TMP/state")" "1"

echo "== C. 同一行不重复播报 =="
run_tick $((T+900))
chk "重复 tick 不新增" "$(count)" "3"

echo "== D. cleared → alert（此前是 crit，正面回执） =="
cat >> "$UB" <<'EOF'
{"ts":"2026-09-29T15:05:00+08:00","check":"fresh","status":"ok","event":"cleared","detail":"最新数据 2026-09-29 15:04:40（0 分钟前）"}
EOF
run_tick $((T+1200))
chk "新增 1 条" "$(count)" "4"
has "恢复只入事件流（info）" "info ✅ ECAS 看门狗已恢复：fresh"
has "恢复归 Anna" "anna"

echo "== E. warn 级问题 → alert 但静音（只弹不响） =="
cat >> "$UB" <<'EOF'
{"ts":"2026-09-29T15:10:00+08:00","check":"disk","status":"warn","event":"problem","detail":"/data 86%；"}
EOF
run_tick $((T+1500))
has "warn 级只入事件流（warn）" "warn ⚠️ ECAS 看门狗：disk 警告"
has "带 --no-sound" "--no-sound"
has "带磁盘处置建议" "清理旧备份或扩容"

echo "== F. 非急件 crit（disk）→ alert；急件集合检查 =="
cat >> "$UB" <<'EOF'
{"ts":"2026-09-29T15:11:00+08:00","check":"disk","status":"crit","event":"problem","detail":"/ 93%；超过 92% 阈值"}
EOF
run_tick $((T+1800))
has "disk crit 停在 alert（非急件）" "alert ⚠️ ECAS 看门狗：disk 严重"
hasnt "disk crit 不该是 critical" "critical ⚠️ ECAS 看门狗：disk"

echo "== G. 云端 MQTT：普通类别静音、口令类出声 =="
cat >> "$CL" <<'EOF'
{"ts":"2026-09-29 15:12:00+08:00","level":"警告","kind":"未知ClientId","detail":"账号 ecas-monitor 用了白名单外的 ClientId","ip":"10.10.10.123","client":"x","user":"ecas-monitor"}
EOF
run_tick $((T+2100))
has "云端告警用 kagemusha" "kagemusha"
has "云端告警标题" "🔐 云端 MQTT 监控：未知ClientId"
N0="$(grep -c '未知ClientId' "$NOTIFYLOG")"
cat >> "$CL" <<'EOF'
{"ts":"2026-09-29 15:13:00+08:00","level":"警告","kind":"口令失败激增","detail":"本轮 3 次认证失败（阈值 3）—— 有人在试口令","ip":"","client":"","user":""}
EOF
run_tick $((T+2400))
has "口令类事件出现" "口令失败激增"
LASTLINE="$(tail -1 "$NOTIFYLOG")"
case "$LASTLINE" in
  *--no-sound*) no "口令类应带声音（不该有 --no-sound）";;
  *) ok "口令类事件带声音";;
esac

echo "== H. 非法 JSON 行 → 单条 warn =="
printf '%s\n' '{"ts":"2026-09-29T15:20:00+08:00","check":"db","status":"crit",' >> "$UB"
run_tick $((T+2700))
has "坏行被点名" "❓ ECAS 事件流有无法解析的行"

echo "== I. 源不可达：第 2 拍 warn（2026-11-10 起快报），持续 20 分钟升 alert，恢复回执 =="
run_tick $((T+3000)) "$TMP/nope.jsonl"
hasnt "第 1 拍不报（低于确认阈值）" "监控通道失联"
run_tick $((T+3300)) "$TMP/nope.jsonl"
has "第 2 拍 warn（FAIL_CONFIRM=2）" "📡 ECAS 监控通道失联（ubuntu-super）"
has "warn 明确「不是采集/入库」" "不是 ECAS 采集/入库"
run_tick $((T+3600)) "$TMP/nope.jsonl"
chk "第 3 拍不重复 warn（累计 1 条）" "$(grep -c '📡 ECAS 监控通道失联' "$NOTIFYLOG")" "1"
run_tick $((T+7200)) "$TMP/nope.jsonl"
has "持续 30 分钟升 alert" "📡 ECAS 监控通道中断"
has "alert 点明这是监控盲区" "监控盲区"
hasnt "旧误导读法已消失" "ECAS 数据源持续不可达"
run_tick $((T+7500))
has "恢复回执" "✅ ECAS 监控通道已恢复（ubuntu-super）"
chk "恢复后 fail 归零" "$(grep -c '^src.ubuntu.fail=0' "$TMP/state")" "1"

echo "== I2. 断流归因：本机无网 vs 服务器/叠加网（--down-class，2026-11-15 合理化纠正） =="
S2="$TMP/state-cls"; E2="$TMP/empty.jsonl"; : > "$E2"
cls_out(){ # now class
  "$CORE" --source ubuntu --label ubuntu-super --schema watchdog --file "$E2" \
    --state "$S2" --now "$1" --fetch-ok 0 --fail-confirm 1 --down-class "$2" \
    --down-note "旁证" 2>/dev/null | cut -f3,6
}
case "$(cls_out 3000000 no-route)" in
  *"监控通道失联"*"本机没有默认路由"*) ok "no-route：通道口径 + 本机归因";;
  *) no "no-route 归因不对：$(cls_out 3000000 no-route)";;
esac
rm -f "$S2"
case "$(cls_out 3000000 no-route; cls_out 3002000 no-route | tail -1)" in
  *"监控通道中断"*"本机没有默认路由"*) ok "no-route：持续够久给出中断时长 + 归因";;
  *) no "no-route 中断告警不对";;
esac
rm -f "$S2"
case "$(cls_out 3000000 overlay)" in
  *"本地服务器或叠加网"*) ok "overlay：归因指向本地服务器/叠加网";;
  *) no "overlay 归因不对：$(cls_out 3000000 overlay)";;
esac
rm -f "$S2"
case "$(cls_out 3000000 local-egress)" in
  *"本机有默认路由但出网不通"*) ok "local-egress：归因指向本机出网";;
  *) no "local-egress 归因不对";;
esac
"$CORE" --source ubuntu --schema watchdog --file "$E2" --state "$S2" \
  --fetch-ok 0 --down-class bogus >/dev/null 2>&1
chk "非法归因被 argparse 拒绝（退出码非 0）" "$([ $? -ne 0 ] && echo rejected || echo accepted)" "rejected"

echo "== L. 本机网络故障：两路源只报一次（不双横幅，2026-11-15） =="
cp "$TMP/state" "$TMP/state.keep"
: > "$NOTIFYLOG"
ECASW_DOWN_CLASS=no-route run_tick $((T+20000)) "$TMP/nope.jsonl" "$TMP/nope.jsonl"
ECASW_DOWN_CLASS=no-route run_tick $((T+20300)) "$TMP/nope.jsonl" "$TMP/nope.jsonl"
chk "ubuntu 源照常报 1 条" "$(grep -c '监控通道失联（ubuntu-super）' "$NOTIFYLOG")" "1"
chk "cloud 源被抑制（0 条）" "$(grep -c '监控通道失联（腾讯云）' "$NOTIFYLOG")" "0"
chk "归因写进告警" "$(grep -c '归因 no-route' "$NOTIFYLOG")" "1"
chk "cloud 源状态仍记账" "$(grep -c '^src.cloud.fail=2' "$TMP/state")" "1"
mv "$TMP/state.keep" "$TMP/state"

echo "== J. 状态文件与指纹上限 =="
chk "指纹按 h 行登记" "$([ "$(grep -c '^h ' "$TMP/state")" -ge 8 ] && echo yes || echo no)" "yes"
chk "cloud 源也已建基线" "$(grep -c '^src.cloud.base=1' "$TMP/state")" "1"
ECASW_STATE="$TMP/state" ECASW_LOGDIR="$TMP/logs" ECASW_NOTIFY_CMD="$TMP/fake-notify.sh" \
  bash "$WATCH" status > "$TMP/status.txt" 2>&1
chk "status 可运行" "$?" "0"
has_status(){ if grep -qF -- "$1" "$TMP/status.txt"; then ok "$2"; else no "$2"; fi; }
has_status "已登记事件指纹" "status 打印指纹计数"

echo "== M. 历史事件不复活 / 指纹窗口不旋转（2026-11-19 修复） =="
S3="$TMP/state-age"; F3="$TMP/age.jsonl"; : > "$F3"
NOW3=2000000000          # 2033-05-18 11:33 (+08:00)，远晚于 11-11 的老事件
for i in $(seq 0 11); do
  printf '{"ts":"2026-11-11T%02d:00:00+08:00","check":"fresh","status":"crit","event":"problem","detail":"老事件 %d"}\n' "$i" "$i" >> "$F3"
done
core_m(){ "$CORE" --source ubuntu --label ubuntu-super --schema watchdog --file "$F3" \
  --state "$S3" --now "$1" --hash-cap "${2:-5000}" 2>/dev/null; }
chk "首次只发 1 条上线 info（老事件全登记）" "$(core_m $NOW3 | wc -l | tr -d ' ')" "1"
chk "第二拍老事件不复活" "$(core_m $NOW3 | wc -l | tr -d ' ')" "0"
rm -f "$S3"
chk "hash-cap=3 首拍仍只上线 1 条" "$(core_m $NOW3 3 | wc -l | tr -d ' ')" "1"
chk "hash-cap=3 也不旋转（老事件 0 条）" "$(core_m $NOW3 3 | wc -l | tr -d ' ')" "0"
printf '{"ts":"2033-05-18T11:00:00+08:00","check":"fresh","status":"crit","event":"problem","detail":"实时新事件"}\n' >> "$F3"
OUT_M="$(core_m $NOW3 3)"
chk "实时新事件仍播报（1 条）" "$(printf '%s\n' "$OUT_M" | grep -c '实时新事件')" "1"
case "$OUT_M" in *critical*) ok "实时新事件仍是 critical";; *) no "实时新事件级别不对";; esac

echo "== K. 语法与幂等 =="
bash -n "$WATCH" && ok "watch 语法 OK" || no "watch 语法错"
"$CORE" --help >/dev/null 2>&1 && ok "core --help OK" || no "core --help 失败"
C_BEFORE="$(count)"
run_tick $((T+7800)); run_tick $((T+8100))
chk "空转两拍不产生新通知" "$(count)" "$C_BEFORE"

echo
echo "================ 结果：通过 $PASS / 失败 $FAIL ================"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
