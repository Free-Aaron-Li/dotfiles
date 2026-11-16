#!/bin/bash
# ~/.files/dsh/tests/laptop-link-restart-test.sh — 叠加网自愈（EasyTier 自动重启）离线回归
#   规则（2026-10-15 先生令「按推荐运行」）：看门判 Mac 侧叠加网故障（attr=mac/mac_noproc）时
#     ① 立刻执行一次免密 kickstart（ET_RESTART_CMD），不再只弹提示；成功后回探 → info；仍不通 → warn；
#     ② 限流：相邻两次 ≥ ET_RESTART_MIN_GAP(600s)；ET_RESTART_WINDOW(3600s) 内最多 ET_RESTART_MAX(3) 次；
#     ③ 免密授权缺失（命令 rc≠0）⇒ 降级为 warn 通知，并保留手工 RESTART_HINT；
#     ④ ET_RESTART=0 ⇒ 完全关闭自愈；
#     ⑤ 归因 offline（Mac 自己没外网）⇒ 一律不重启。
#   手法：纯离线——注入 LINKWATCH_* 测试钩子 + PATH 假 nc/curl（真网络探针不进测试）；
#         假 restart 脚本按 FAKE_HEAL 决定「重启是否修好链路」（写 heal 标记 → 探针脚本转 OK）。
set -uo pipefail
W="$HOME/.files/dsh/bin/laptop-link-watch.sh"
[ -f "$W" ] || { echo "找不到 $W"; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
RLOG="$TMP/restart.log"; NLOG="$TMP/notify.log"; WLOG="$TMP/laptop-link-watch.log"
HEAL="$TMP/heal.marker"
: > "$RLOG"; : > "$NLOG"; : > "$WLOG"

cat > "$TMP/bin/nc" <<'SH'
#!/bin/bash
exit 9
SH
cat > "$TMP/bin/curl" <<'SH'
#!/bin/bash
exit 9
SH
cat > "$TMP/bin/laptop-probe" <<'SH'
#!/bin/bash
[ -f "$HEAL_MARK" ] && exit 0 || exit 1
SH
cat > "$TMP/bin/etpid" <<'SH'
#!/bin/bash
echo 4242
SH
cat > "$TMP/bin/etpid-none" <<'SH'
#!/bin/bash
exit 1
SH
cat > "$TMP/bin/restart" <<'SH'
#!/bin/bash
echo "restart rc=${FAKE_RC:-0}" >> "$FAKE_RLOG"
[ "${FAKE_HEAL:-0}" = 1 ] && : > "$HEAL_MARK"
exit "${FAKE_RC:-0}"
SH
cat > "$TMP/bin/notify" <<'SH'
#!/bin/bash
echo "$1|$2" >> "$FAKE_NLOG"
SH
for f in nc curl laptop-probe etpid etpid-none restart notify; do chmod +x "$TMP/bin/$f"; done
printf 'HINDSIGHT_ROUTE_TIER=day\nHINDSIGHT_API_LLM_MODEL=qwen3:8b\nHINDSIGHT_API_LLM_BASE_URL=http://10.10.10.13:11434/v1\n' > "$TMP/tier.env"

PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✅ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ❌ $1"; }
chk(){ [ "$2" = "$3" ] && ok "$1（=$2）" || no "$1：期望 [$3] 实际 [$2]"; }
chkge(){ local v; v=$(num "$2"); if [ "$v" -ge "$3" ] 2>/dev/null; then ok "$1（=$v ≥ $3）"; else no "$1：期望 ≥$3 实际 [$2]"; fi; }
num(){ case "$1" in ''|*[!0-9]*) echo 0;; *) echo "$1";; esac; }
say(){ echo; echo "── $1"; }
stat(){ awk -F= -v k="$1" '$1==k{print $2; exit}' "$TMP/state" 2>/dev/null; }
nrestart(){ grep -c '^restart ' "$RLOG" 2>/dev/null; }
notified(){ grep -c "$1" "$NLOG" 2>/dev/null; }
wlogged(){ grep -c "$1" "$WLOG" 2>/dev/null; }
reset(){ rm -f "$TMP/state" "$HEAL"; }

# $1=NOW $2=link_up_before(0/1) $3=et_restart(0/1) $4=net_online(0/1) $5=restart_rc $6=restart_heals(0/1) $7=easytier_pid
tick(){ local now="$1" mv="$2" et="$3" net="$4" rc="$5" healf="$6" pid="${7:-4242}"
  [ "$pid" = none ] && pid=""          # 哨兵：空串会被 ${7:-默认} 吃掉
  if [ "$mv" = 1 ]; then : > "$HEAL"; else rm -f "$HEAL"; fi
  env PATH="$TMP/bin:$PATH" HEAL_MARK="$HEAL" FAKE_RLOG="$RLOG" FAKE_NLOG="$NLOG" FAKE_RC="$rc" FAKE_HEAL="$healf" \
    LINKWATCH_NOW="$now" LINKWATCH_ET_RESTART="$et" LINKWATCH_ET_RESTART_CMD="$TMP/bin/restart" \
    LINKWATCH_ET_RESTART_WAIT=0 LINKWATCH_FAIL_CONFIRM=1 \
    LINKWATCH_NOTIFY_CMD="$TMP/bin/notify" LINKWATCH_STATE="$TMP/state" LINKWATCH_LOGDIR="$TMP" \
    LINKWATCH_TIER_ENV="$TMP/tier.env" LINKWATCH_EASYTIER_LOG="$TMP/easytier.log" \
    LINKWATCH_EASYTIER_CMD="$( [ -n "$pid" ] && echo "$TMP/bin/etpid" || echo "$TMP/bin/etpid-none" )" \
    LINKWATCH_LAPTOP_CMD="$TMP/bin/laptop-probe" \
    LINKWATCH_LAPTOP_HOST_CMD="/usr/bin/false" \
    LINKWATCH_PEER_CMD="/usr/bin/false" \
    LINKWATCH_NET_ONLINE_CMD="$([ "$net" = 1 ] && echo /usr/bin/true || echo /usr/bin/false)" \
    /bin/bash "$W" tick >/dev/null 2>&1; }
up(){ tick "$1" 1 1 1 0 0; }                     # 链路恢复拍（把 prev 从 down 拉回 up）
dn(){ tick "$1" 0 "${2:-1}" "${3:-1}" "${4:-0}" "${5:-1}" "${6:-4242}"; }
flap(){ up "$1"; dn "$(( $1 + 1 ))"; }            # 一次「先恢复再断」→ 必走自愈挂接的转移分支

say "① 首次判 Mac 侧故障 → 立即自动重启；重启后链路修好 → info「已自动重启并恢复」"
flap 1000000
chk "重启命令执行次数" "$(nrestart)" "1"
chk "状态 et_restarts" "$(stat et_restarts)" "1"
chk "状态 et_last_restart" "$(stat et_last_restart)" "1000001"
chk "日志『自动重启 EasyTier：执行』" "$(wlogged '自动重启 EasyTier：执行')" "1"
chk "发过 info『叠加网已自动重启并恢复』" "$(notified '本地算力链路·叠加网已自动重启并恢复')" "1"
chk "未发『仍未恢复』warn" "$(notified '本地算力链路·叠加网重启后仍未恢复')" "0"

say "② 限流：< 600s 内不再重启，且记『跳过』"
flap 1000060
chk "重启次数仍为 1" "$(nrestart)" "1"
chk "日志『自动重启 EasyTier：跳过』" "$(wlogged '自动重启 EasyTier：跳过')" "1"
chk "et_restarts 未变" "$(stat et_restarts)" "1"

say "③ 超过 600s → 允许第二次"
flap 1001000
chk "重启次数 2" "$(nrestart)" "2"
chk "et_restarts=2" "$(stat et_restarts)" "2"

say "④ 本窗口第 3 次后触顶（MAX=3）"
flap 1002000
chk "重启次数 3" "$(nrestart)" "3"
flap 1003000
chk "触顶后仍为 3" "$(nrestart)" "3"
chk "日志『本窗口已 3 次』" "$(wlogged '本窗口已 3 次')" "1"

say "⑤ 窗口滚动（>3600s）→ 计数复位，可再自愈"
flap 1007000
chk "重启次数 4" "$(nrestart)" "4"
chk "et_restarts 复位后为 1" "$(stat et_restarts)" "1"

say "⑥ 免密授权缺失（rc=1）→ 不静默：warn + 日志记失败"
reset; B=$(nrestart)
dn 1010000 1 1 1 0
chk "命令被执行（B+1）" "$(nrestart)" "$((B + 1))"
chk "日志『命令失败 rc=1』" "$(wlogged '命令失败 rc=1')" "1"
chk "发过 warn『本地算力链路·叠加网自动重启被拒』" "$(notified '本地算力链路·叠加网自动重启被拒')" "1"

say "⑦ 重启未修好链路（rc=0 但探针仍不通）→ warn『仍未恢复』"
reset; B=$(nrestart)
dn 1020000 1 1 0 0
chk "命令被执行（B+1）" "$(nrestart)" "$((B + 1))"
chk "发过 warn『仍未恢复』" "$(notified '本地算力链路·叠加网重启后仍未恢复')" "1"

say "⑧ ET_RESTART=0 → 完全关闭自愈"
reset; B=$(nrestart)
tick 1030000 0 0 1 0 1
chk "未执行重启" "$(nrestart)" "$B"
chk "日志『已关闭』" "$(wlogged '自动重启 EasyTier：已关闭')" "1"

say "⑨ Mac 自己没外网（归因 offline）→ 绝不重启"
reset; B=$(nrestart)
dn 1040000 1 0 0 1
chk "未执行重启" "$(nrestart)" "$B"
chkge "日志『属预期』" "$(wlogged '属预期')" "1"

say "⑩ easytier-core 不在（attr=mac_noproc）→ 同样自愈"
reset; B=$(nrestart)
dn 1050000 1 1 0 1 none
chk "重启次数 +1" "$(nrestart)" "$((B + 1))"
chkge "日志 attr=mac_noproc" "$(wlogged 'attr=mac_noproc')" "1"

echo
echo "==== 结果：PASS=$PASS FAIL=$FAIL ===="
[ "$FAIL" -eq 0 ] || exit 1
exit 0
