#!/bin/bash
# ~/.files/dsh/tests/route-temp-cap-test.sh — 温度驱动限频（先生 2026-09-27 令）离线回归
#
#   规则（先生原话）：「限频是在温度连续跑超过30分钟后在执行降频，降温门槛为温度小于等于75摄氏度」
#     ⇒ GPU ≥76℃ **连续** 30 分钟 ⇒ 降一档（900→780→660→560，每再连续 30 分钟降一档）
#     ⇒ ≤75℃ 连续 2 拍 ⇒ 升回；阶梯回到 900 后窗口外才 -rgc 完全解锁（窗口内只回到安静档 900MHz）
#     ⇒ 温度掉到 76℃ 以下 ⇒「连续」计时清零；游戏模式一律不限频
#     ⇒ ★ 冷却观察窗（先生 2026-09-27 批准）：解锁后 CAP_RECOOL_SECS 内若又升到 ≥76℃
#        （实现默认 600→1200s；本套测试**固定 600** 以保住 T9–T11 的时间轴，另单独校验默认值字面量）
#        ⇒ 立刻回到刚解锁的档次（不必再等 30 分钟）；窗口过期则回到常规则
#     ⇒ ★ 白天快速档（先生 2026-09-28「可以，白天本身环境温度就高」）：白天（不在安静窗口且未强制安静）
#        ≥CAP_FAST_TEMP(83℃) **连续** CAP_FAST_AFTER_SECS(300s) ⇒ 不等 30 分钟直接降一档；夜里只走 30 分钟规则。
#        tick 第 5 参 = 白天档，缺省 0（= 夜里语义）以保住 T1–T12 的时间轴；T13–T16 显式传 1 验证白天通道。
#
# 手法：把 hindsight-route.sh 的函数区（主流程 `case "$MODE" in` 之前）抽到临时文件 source 进来，
#       PATH 前面塞一个假 ssh（读 FAKE_TEMP、把命令记入 FAKE_SSH_LOG），
#       用 LAPTOP_FAKE_NOW 做时间旅行，用临时 HOME / LAPTOP_CAP_STATE / LAPTOP_CAP_MARK 隔离状态。
set -uo pipefail

ROUTE="$HOME/.files/dsh/bin/hindsight-route.sh"
[ -f "$ROUTE" ] || { echo "找不到 $ROUTE"; exit 2; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
HOME_T="$TMP/home"; mkdir -p "$HOME_T/.dsh" "$TMP/bin"
export FAKE_SSH_LOG="$TMP/ssh.log"; : > "$FAKE_SSH_LOG"

cat > "$TMP/bin/ssh" <<'SH'
#!/bin/bash
cmd="$*"
echo "$cmd" >> "$FAKE_SSH_LOG"
case "$cmd" in
  *"--query-gpu=temperature.gpu"*) echo "${FAKE_TEMP:-0}" ;;
  *) exit 0 ;;
esac
SH
chmod +x "$TMP/bin/ssh"

# 抽函数区（到主流程 case 之前）
N=$(grep -n '^case "\$MODE" in' "$ROUTE" | head -1 | cut -d: -f1)
if [ -z "$N" ] || [ "$N" -lt 100 ]; then echo "抽不到函数区边界（N=$N）"; exit 2; fi
sed -n "1,$((N-1))p" "$ROUTE" > "$TMP/funcs.sh" || exit 2

export HOME="$HOME_T"
export LAPTOP_CAP_STATE="$HOME_T/.dsh/laptop-temp-cap-state"
export LAPTOP_CAP_MARK="$HOME_T/.dsh/laptop-temp-capped"
export PATH="$TMP/bin:$PATH"
export LAPTOP_CAP_RECOOL_SECS=600   # 固定 600：T9–T11 的时间轴按 10min 观察窗设计（默认值另有校验）
RECOOL="$LAPTOP_CAP_RECOOL_SECS"
RLOG="$HOME_T/.dsh/hindsight-route.log"

PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✅ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ❌ $1"; }
chk(){ [ "$2" = "$3" ] && ok "$1（=$2）" || no "$1：期望 [$3] 实际 [$2]"; }
marker(){ [ -f "$LAPTOP_CAP_MARK" ] && cat "$LAPTOP_CAP_MARK" || echo none; }
capf(){ [ -f "$HOME_T/.dsh/laptop-gpu-cap-mhz" ] && cat "$HOME_T/.dsh/laptop-gpu-cap-mhz" || echo none; }
stget(){ awk -F= -v k="$1" '$1==k{sub(/^[^=]*=/,"",$0); print; exit}' "$LAPTOP_CAP_STATE" 2>/dev/null; }
lgc(){ local n; n=$(grep -c -- "-lgc 210,$1" "$FAKE_SSH_LOG" 2>/dev/null); echo "${n:-0}"; }
rgc(){ local n; n=$(grep -c -- 'nvidia-smi -rgc' "$FAKE_SSH_LOG" 2>/dev/null); echo "${n:-0}"; }
linlog(){ local n; n=$(grep -c -- "$1" "$RLOG" 2>/dev/null); echo "${n:-0}"; }
reset_all(){ rm -f "$LAPTOP_CAP_STATE" "$LAPTOP_CAP_MARK" "$HOME_T/.dsh/laptop-gpu-cap-mhz" "$HOME_T/.dsh/laptop-gpu-capped"; : > "$FAKE_SSH_LOG"; rm -f "$RLOG"; }
# tick <温度> <now> [gaming=0] [窗口内=0]   —— 窗口/强制安静用覆盖函数固定，避免测试受真实时钟影响
tick(){ local t="$1" n="$2" g="${3:-0}" w="${4:-0}" d="${5:-0}"
  ( export FAKE_TEMP="$t" LAPTOP_FAKE_NOW="$n" LAPTOP_TEMP_CAP_ENABLE=1
    source "$TMP/funcs.sh" >/dev/null 2>&1
    in_window(){ [ "$w" = "1" ]; }
    quiet_force_active(){ [ "$w" = "1" ]; }
    laptop_temp_cap_tick 1 "$g" "$d" ) >/dev/null 2>&1; }
say(){ echo; echo "── $1"; }

echo "== route.sh 温度限频回归（先生令：连续 30 分钟才降频 / ≤75℃ 才恢复）=="

# ---------- T1：连续不够 30 分钟绝不降频 ----------
say "T1 连续 30 分钟门槛"
reset_all
tick 79 1000;  chk "t=0s 不限频" "$(marker)" "none"
tick 79 1800;  chk "t=+13min 不限频" "$(marker)" "none"
tick 79 2799;  chk "t=+1799s 仍不限频" "$(marker)" "none"
tick 79 2800;  chk "t=+1800s 降一档" "$(marker)" "900"
chk "上限文件同步" "$(capf)" "900"
chk "ssh 里出现 -lgc 210,900" "$(lgc 900)" "1"
chk "状态记录 step" "$(stget step)" "1"
chk "状态记录 hot_since" "$(stget hot_since)" "1000"
chk "日志含『已连续 1800s』" "$(linlog '已连续 1800s')" "1"

# ---------- T2：温度掉下去 ⇒「连续」计时清零 ----------
say "T2 高温不连续 ⇒ 计时清零"
tick 74 2900;  chk "掉到 74℃ ⇒ hot_since 清空" "$(stget hot_since)" ""
chk "cool_ticks 记 1" "$(stget cool_ticks)" "1"
tick 79 3000;  chk "重新开始计时" "$(stget hot_since)" "3000"
tick 79 4799;  chk "重启后 1799s 不降档（step 仍 1）" "$(stget step)" "1"
chk "未再发 -lgc 780" "$(lgc 780)" "0"

# ---------- T3：持续高温，每再连续 30 分钟降一档，最低 560 ----------
say "T3 阶梯：每再 30 分钟降一档，最低 560MHz"
tick 79 4800;  chk "又满 1800s ⇒ 780" "$(marker)" "780"
tick 79 6600;  chk "再 1800s ⇒ 660" "$(marker)" "660"
tick 79 8400;  chk "再 1800s ⇒ 560" "$(marker)" "560"
tick 79 10200; chk "已是底档 ⇒ 保持 560" "$(marker)" "560"
chk "底档只下发一次 -lgc 560" "$(lgc 560)" "1"

# ---------- T4：75℃ 恢复门槛（连续 2 拍） ----------
say "T4 恢复门槛 ≤75℃（连续 2 拍才升回）"
tick 76 10300; chk "76℃（触发线与恢复线之间）⇒ 不动" "$(marker)" "560"
chk "cool_ticks 归零" "$(stget cool_ticks)" "0"
tick 75 10400; chk "75℃ 第 1 拍 ⇒ 不动" "$(marker)" "560"
tick 75 10500; chk "75℃ 第 2 拍 ⇒ 升一档 660" "$(marker)" "660"
chk "状态 step 回到 3" "$(stget step)" "3"
tick 74 10600; tick 74 10700; chk "继续 ≤75℃ ⇒ 780" "$(marker)" "780"
tick 74 10800; tick 74 10900; chk "继续 ≤75℃ ⇒ 900" "$(marker)" "900"
chk "日志含『升算力：上限 900MHz』" "$(linlog '升算力：上限 900MHz')" "1"

# ---------- T5：回到 900 后窗口外 ⇒ 完全解锁 ----------
say "T5 阶梯回到 900 后（窗口外）完全解锁"
tick 74 11000; chk "900 档第 1 拍 ≤75℃ ⇒ 仍 900" "$(marker)" "900"
tick 74 11100; chk "第 2 拍 ⇒ 解锁（标记消失）" "$(marker)" "none"
chk "上限文件清掉" "$(capf)" "none"
chk "下发过 -rgc" "$([ "$(rgc)" -ge 1 ] && echo yes || echo no)" "yes"
chk "状态 step=0" "$(stget step)" "0"
chk "日志含『解除限频』" "$(linlog '解除限频')" "1"

# ---------- T6：安静窗口内只回到 900，绝不完全解锁 ----------
say "T6 安静窗口内不放开发满速"
reset_all
tick 79 20000; tick 79 21800; chk "先限到 900" "$(marker)" "900"
tick 74 21900 0 1; tick 74 22000 0 1
chk "≤75℃ 两拍：仍在安静窗口 ⇒ 保持 900（不解锁）" "$(marker)" "900"
chk "没有下发 -rgc" "$(rgc)" "0"
chk "日志含『安静窗口』" "$(linlog '安静窗口')" "1"

# ---------- T7：游戏模式绝不限频，且清掉已有限频 ----------
say "T7 游戏模式优先"
reset_all
tick 79 30000; tick 79 31800; chk "先限到 900" "$(marker)" "900"
tick 79 31900 1
chk "游戏 ⇒ 标记被清" "$(marker)" "none"
chk "游戏 ⇒ 状态文件被清" "$([ -f "$LAPTOP_CAP_STATE" ] && echo exists || echo gone)" "gone"
chk "游戏 ⇒ 已 -rgc" "$([ "$(rgc)" -ge 1 ] && echo yes || echo no)" "yes"
chk "日志含『游戏优先』" "$(linlog '游戏优先')" "1"

# ---------- T8：76℃ 以下无论多久都不降频 ----------
say "T8 触发线以下绝不影响算力"
reset_all
for t in 40000 42000 99999; do tick 75 "$t"; done
chk "长期 75℃ ⇒ 始终未限频" "$(marker)" "none"
chk "从未下发 -lgc" "$(lgc 900)" "0"
chk "从未下发 -rgc" "$(rgc)" "0"

# ---------- T9：冷却观察窗（先生 2026-09-27 批准）内再升温 ⇒ 直接回到上一档 ----------
say "T9 冷却观察窗内再升温 ⇒ 立刻回到 900MHz"
reset_all
tick 80 1000; tick 80 2800            # 连续 30 分钟 ⇒ 限 900
chk "先限到 900" "$(marker)" "900"
tick 74 3000; tick 74 3060            # ≤75℃ 连续 2 拍（窗口外）⇒ 完全解锁
chk "已完全解锁" "$(marker)" "none"
chk "观察窗到期 = 3060+${RECOOL}" "$(stget recool_until)" "$((3060+RECOOL))"
chk "观察窗回档档位 = 1" "$(stget recool_step)" "1"
tick 79 3200                          # 观察窗内（3200 < 3660）又升到 79℃
chk "窗口内立刻回到 900（不等 30 分钟）" "$(marker)" "900"
chk "观察窗已消费（清空）" "$(stget recool_until)" ""
chk "状态 step=1" "$(stget step)" "1"
chk "日志含『冷却观察窗内又升到』" "$(linlog '冷却观察窗内又升到')" "1"
chk "累计下发 2 次 -lgc 210,900" "$(lgc 900)" "2"

# ---------- T10：观察窗过期 ⇒ 回到常规则（必须重新连续 30 分钟） ----------
say "T10 观察窗过期 ⇒ 重新连续 30 分钟才算"
reset_all
tick 80 50000; tick 80 51800          # 限 900
tick 74 52000; tick 74 52100          # 解锁 ⇒ 观察窗至 52700
chk "观察窗到期 = 52100+${RECOOL}" "$(stget recool_until)" "$((52100+RECOOL))"
tick 79 52800                         # 已过期 ⇒ 不得立刻回档
chk "过期后不立刻回档" "$(marker)" "none"
chk "过期后观察窗键清空" "$(stget recool_until)" ""
tick 79 54599; chk "未满 30 分钟仍不限频" "$(marker)" "none"
tick 79 54600; chk "重新连续满 30 分钟 ⇒ 限 900" "$(marker)" "900"

# ---------- T11：游戏模式让观察窗失效 ----------
say "T11 游戏模式清掉观察窗"
reset_all
tick 80 60000; tick 80 61800
tick 74 62000; tick 74 62100          # 解锁 ⇒ 观察窗至 62700
chk "观察窗已开 = 62100+${RECOOL}" "$(stget recool_until)" "$((62100+RECOOL))"
tick 90 62200 1                       # 先生开游戏
chk "游戏 ⇒ 状态文件清空（观察窗一并失效）" "$([ -f "$LAPTOP_CAP_STATE" ] && echo exists || echo gone)" "gone"
tick 79 62300                         # 退出游戏后又升温：没有观察窗 ⇒ 需重新等 30 分钟
chk "观察窗失效后不立刻回档" "$(marker)" "none"

# ---------- T12：同档重复回档只记日志、不再重复播报（先生 2026-09-27「反复横跳」） ----------
say "T12 窗口内同档重复回档 ⇒ 不重复播报"
reset_all
tick 80 100000; tick 80 101800        # 连续 30 分钟 ⇒ 限 900
tick 74 102000; tick 74 102100        # 解锁 ⇒ 开观察窗
tick 79 102200                        # 第一次窗口内回档 ⇒ 播报，并记下档位/时间
chk "首次回档已播报（记档位 900）" "$(stget recool_notify_mhz)" "900"
chk "首次回档已播报（记时间 102200）" "$(stget recool_notify_at)" "102200"
tick 74 102400; tick 74 102500        # 又降温解锁 ⇒ 重开观察窗
chk "二次解锁重开观察窗" "$(stget recool_until)" "$((102500+RECOOL))"
tick 79 102600                        # 距上次播报仅 400s(<${RECOOL}) 且同档 ⇒ 只记日志
chk "同档重复回档只记日志" "$(linlog '与上一轮同档')" "1"
chk "重复回档不刷新播报时间戳" "$(stget recool_notify_at)" "102200"
chk "实现默认观察窗 = 1200s" "$(grep -c 'LAPTOP_CAP_RECOOL_SECS:-1200' "$ROUTE")" "1"

# ---------- T13：白天快速档（先生 2026-09-28「可以，白天本身环境温度就高」） ----------
say "T13 白天 ≥83℃ 连续 5 分钟 ⇒ 不等 30 分钟直接降一档"
reset_all
tick 83 200000 0 0 1                       # 白天第一拍：只记连续起点
chk "白天 83℃ 首拍不降档" "$(marker)" "none"
tick 83 200299 0 0 1
chk "白天 83℃ 连续 299s 不降档" "$(marker)" "none"
tick 83 200300 0 0 1
chk "白天 83℃ 连续 300s ⇒ 降一档（900MHz 安静档上限）" "$(marker)" "900"
chk "白天快速档已下发 -lgc 900" "$(lgc 900)" "1"
chk "白天快速档触发后清 fast_since" "$(stget fast_since)" ""
chk "白天快速档日志已记" "$(linlog '白天快速档')" "1"
chk "实现默认快速线 83℃" "$(grep -c 'LAPTOP_CAP_FAST_TEMP:-83' "$ROUTE")" "1"
chk "实现默认快速时长 300s" "$(grep -c 'LAPTOP_CAP_FAST_AFTER_SECS:-300' "$ROUTE")" "1"

# ---------- T14：白天不到快速线 ⇒ 仍按 30 分钟 ----------
say "T14 白天 82℃（<83℃）⇒ 5 分钟不降，满 30 分钟才降"
reset_all
tick 82 300000 0 0 1; tick 82 300300 0 0 1
chk "白天 82℃ 连续 300s 不降档" "$(marker)" "none"
tick 82 301800 0 0 1
chk "白天 82℃ 连续 1800s ⇒ 常规降档（900MHz）" "$(marker)" "900"

# ---------- T15：夜里即使 85℃ 也不走快速档 ----------
say "T15 夜里（安静窗口）85℃ 连续 10 分钟 ⇒ 不快速降档"
reset_all
tick 85 400000 0 1 0; tick 85 400600 0 1 0
chk "夜里 85℃ 连续 600s 不降档" "$(marker)" "none"
chk "夜里不记 fast_since" "$(stget fast_since)" ""

# ---------- T16：白天快速计时被 83℃ 以下打断 ⇒ 重新连续 ----------
say "T16 白天 83℃ 计时被 80℃ 打断 ⇒ 从新起点重新连续"
reset_all
tick 83 500000 0 0 1; tick 83 500200 0 0 1
tick 80 500250 0 0 1                       # 掉到 83 以下（仍 ≥76 ⇒ hot 保持）⇒ fast 清零
chk "打断后 fast_since 清空" "$(stget fast_since)" ""
tick 83 500300 0 0 1
tick 83 500599 0 0 1
chk "打断后重新连续 299s 仍不降档" "$(marker)" "none"
tick 83 500600 0 0 1
chk "打断后重新连续 300s ⇒ 降档（900MHz）" "$(marker)" "900"


echo
echo "== 结果：通过 $PASS / 失败 $FAIL =="
[ "$FAIL" = "0" ] || exit 1
