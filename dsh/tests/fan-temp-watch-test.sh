#!/bin/bash
# ~/.files/dsh/tests/fan-temp-watch-test.sh
# laptop-fan-temp-watch.sh 离线 fixture 回归（先生 2026-09-27 令：降温报告后不立刻停 FanBoost，
# 保持到降到 HANDOVER_TEMP(70℃) 附近才交还权限）。
# 全部在临时目录里跑：HOME 指向临时目录 ⇒ notify.sh 不存在 ⇒ 通知自动 no-op（不打扰先生）。
set -uo pipefail
WATCH="${WATCH:-$HOME/.files/dsh/bin/laptop-fan-temp-watch.sh}"
T=$(mktemp -d "${TMPDIR:-/tmp}/fanwatch-test.XXXXXX")
mkdir -p "$T/logs" "$T/home/.dsh"
export HOME="$T/home"                       # 让 $HOME/.../notify.sh 找不到 ⇒ nlog 空转
export FANWATCH_LOGDIR="$T/logs"
export FANWATCH_STATE="$T/state"
export FANWATCH_FAN_CMD="$T/fanstub.sh"
export FANWATCH_PROBE_CMD="$T/probe.sh"
export FANWATCH_RPM_FIXTURE="5310/5210"
export FANWATCH_751_FIXTURE="0x40"
export PROBE_FLAG="$T/boost.flag"
export FAN_STUB_LOG="$T/fancalls.log"
export TEMP=86
LOG="$T/logs/laptop-fan-temp-watch.log"
REPORT="$T/logs/fan-boost-report.log"

cat > "$T/probe.sh" <<'EOS'
#!/bin/bash
b=0x00; [ -f "$PROBE_FLAG" ] && b=0x40
echo "HB [$(date '+%F %T')] HEARTBEAT gpu_temp=${TEMP}C gpu_power=140W gpu_sm=2600MHz duty_0x75B=200 duty_0x75C=200 0x751=$b"
echo "PID 4242"
EOS
cat > "$T/fanstub.sh" <<'EOS'
#!/bin/bash
echo "FANCALL: $*" >> "$FAN_STUB_LOG"
case "$*" in
  *"boost on"*) touch "$PROBE_FLAG" ;;
  *"auto"*)     rm -f "$PROBE_FLAG" ;;
esac
exit 0
EOS
chmod +x "$T/probe.sh" "$T/fanstub.sh"

pass=0; fail=0
ck(){ if eval "$2"; then echo "  ✅ $1"; pass=$((pass+1)); else echo "  ❌ $1"; fail=$((fail+1)); fi; }
lk(){ grep -q -- "$1" "$LOG" 2>/dev/null; }
rk(){ grep -q -- "$1" "$REPORT" 2>/dev/null; }
fk(){ grep -q -- "$1" "$FAN_STUB_LOG" 2>/dev/null; }
sg(){ awk -F= -v k="$1" '$1==k{sub(/^[^=]*=/,"",$0); print; exit}' "$FANWATCH_STATE" 2>/dev/null; }
stamp_old(){ local new; new=$(( $(date +%s) - $1 )); sed -i '' "s/^t0=.*/t0=$new/" "$FANWATCH_STATE"; }
reset_state(){ rm -f "$FANWATCH_STATE" "$PROBE_FLAG" "$FAN_STUB_LOG"; }
mkstate(){ printf '%s\n' "$@" > "$FANWATCH_STATE"; }

echo "—— 用例 ——"
reset_state
echo "[1] 86℃ 首拍 ⇒ 高温预警 + 开 FanBoost（owner=us）"
TEMP=86 bash "$WATCH"; sleep 0.2
ck "落 phase=panic / peak=86"        '[ "$(sg phase)" = panic ] && [ "$(sg peak)" = 86 ]'
ck "调过 boost on"                    'fk "boost on"'
ck "reported=0 / hold70=0 已初始化"   '[ "$(sg reported)" = 0 ] && [ "$(sg hold70)" = 0 ]'
ck "记录高温预警"                     'lk "🔥 高温预警"'

echo "[2] 80℃（降 6℃ 第 1 拍）⇒ 还不报告、不交还（需连续 2 拍）"
TEMP=80 bash "$WATCH"; sleep 0.2
ck "cool_ticks=1"                     '[ "$(sg cool_ticks)" = 1 ]'
ck "尚无降温报告"                     '! lk "降温达标"'
ck "没有调 auto"                      '! fk "auto"'

echo "[3] 78℃（连续 2 拍）⇒ 发降温报告，但**不交还**"
TEMP=78 bash "$WATCH"; sleep 0.2
ck "写降温报告"                       'lk "降温达标"'
ck "报告写明继续保持"                 'lk "FanBoost 继续保持"'
ck "reported=1"                       '[ "$(sg reported)" = 1 ]'
ck "没有调 auto"                      '! fk "auto"'
TEMP=77 bash "$WATCH"; sleep 0.2
ck "不重复报告"                       '[ "$(grep -c "降温达标" "$LOG")" = 1 ]'

echo "[4] 72℃ ⇒ 未到交还线（70℃），保持"
TEMP=72 bash "$WATCH"; sleep 0.2
ck "hold70=0"                         '[ "$(sg hold70)" = 0 ]'
ck "无 auto"                          '! fk "auto"'

echo "[5] 70℃（交还线第 1 拍）⇒ 还不交还"
TEMP=70 bash "$WATCH"; sleep 0.2
ck "hold70=1"                         '[ "$(sg hold70)" = 1 ]'
ck "无 auto"                          '! fk "auto"'

echo "[6] 69℃（连续 2 拍 ≤70℃）⇒ 交还 EC/Windows"
TEMP=69 bash "$WATCH"; sleep 0.2
ck "调过 auto（交还）"                'fk "auto"'
ck "报告写入「交还 EC」"              'rk "交还 EC"'
ck "状态已清空"                       '[ ! -f "$FANWATCH_STATE" ]'

echo "[7] 卡在 86℃ 超过 GIVEUP ⇒ critical 只报一次，仍不交还"
reset_state
mkstate "phase=panic" "temp0=86" "peak=86" "t0=$(date +%s)" "owner=us" "rpm0=5310/5210" "cool_ticks=0" "reported=1" "hold70=0" "gaveup=0"
stamp_old 3000; touch "$PROBE_FLAG"
TEMP=86 bash "$WATCH"; sleep 0.2
ck "报警「温度未降」"                 'lk "温度未降"'
ck "gaveup=1"                         '[ "$(sg gaveup)" = 1 ]'
ck "无 auto（保持满速）"              '! fk "auto"'
TEMP=86 bash "$WATCH"; sleep 0.2
ck "第二次不重复 critical"            '[ "$(grep -c "温度未降" "$LOG")" = 1 ]'

echo "[8] 兜底：保持过久 + 已降 ≤ T_PANIC-10 ⇒ 交还"
reset_state
mkstate "phase=panic" "temp0=86" "peak=86" "t0=$(date +%s)" "owner=us" "rpm0=5310/5210" "cool_ticks=2" "reported=1" "hold70=0" "gaveup=1"
stamp_old 3000; touch "$PROBE_FLAG"
TEMP=75 FANWATCH_MAX_HOLD_SECS=1 bash "$WATCH"; sleep 0.2
ck "兜底交还（写「已保持」）"         'rk "已保持"'
ck "调过 auto"                        'fk "auto"'

echo "[9] owner=daemon ⇒ 交还时不碰守护进程（不调 auto）"
reset_state; rm -f "$FAN_STUB_LOG"
mkstate "phase=panic" "temp0=86" "peak=86" "t0=$(date +%s)" "owner=daemon" "rpm0=5310/5210" "cool_ticks=2" "reported=1" "hold70=1" "gaveup=0"
touch "$PROBE_FLAG"
TEMP=70 bash "$WATCH"; sleep 0.2
ck "记录了交还"                       'rk "交还 EC"'
ck "未调 auto"                        '! fk "auto"'
ck "状态已清空"                       '[ ! -f "$FANWATCH_STATE" ]'

echo "[10] 83℃ 空闲 ⇒ 只 warn，不进高温事件"
reset_state
TEMP=83 bash "$WATCH"; sleep 0.2
ck "写 warn 预警"                     'lk "预警：83℃"'
ck "未落状态文件"                     '[ ! -f "$FANWATCH_STATE" ]'

echo
echo "结果：通过 $pass / 失败 ${fail}（临时目录 ${T}）"
[ "$fail" = 0 ] || echo "⚠️ 有失败用例，日志见 $LOG"
exit 0
