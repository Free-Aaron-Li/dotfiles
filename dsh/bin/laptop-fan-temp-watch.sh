#!/bin/bash
# ~/.files/dsh/bin/laptop-fan-temp-watch.sh — 游戏本高温预警看护（先生 2026-09-27 令）
#
#   ① GPU ≥ T_PANIC(默认 85℃)  → Mac 提示（critical：横幅+告警音+阻塞弹窗）+ 确保 FanBoost 已开
#   ② 温度回落后              → 报告「开启后降温值」（峰值→当前 / 起点→当前 / 用时 / RPM / duty）
#       ⚠️ 先生 2026-09-27 令：降温报告后**不立即停 FanBoost**，继续保持到降到
#       HANDOVER_TEMP(默认 70℃) 附近（Windows/EC 能独立接手）才交还权限
#   ③ GIVEUP_SECS 内没降下来  → 升级 critical：FanBoost 已开但温度未降（只报一次，FanBoost 继续保持）
#   ④ T_WARN(默认 82℃) 以上但未到 T_PANIC → warn（只入事件流，不打扰）
#   ⑤ 兜底：FanBoost 保持超过 MAX_HOLD_SECS(默认 3600s) 且已降 ≤ T_PANIC-10 ⇒ 也交还，避免无限占着
#
# 数据源：守护进程心跳（fan-policy.log 里的 HEARTBEAT 行，含温度/功耗/SM/duty/0x751）
#         心跳缺失或过期 → 退回 nvidia-smi 直读温度（守护进程没跑时也能预警）
# 动作：守护进程已自行开 FanBoost（0x751 bit6）→ 只播报不动手；
#       未开 → laptop-fan.sh boost on（守护进程在则切策略，不在则退回上游 CLI 置位）
# 休息：温度降到 HANDOVER_TEMP 附近后才交还 —— FanBoost 是我们亲手开的 → laptop-fan.sh auto；
#       由守护进程持有（owner=daemon）→ 不动它，交回守护进程自身阈值逻辑；
#       （若正处于安静窗口，route.sh 下一拍会重新拉起安静档）
#
# 由 launchd 每 30s 触发（com.user.laptop-fan-temp-watch，经 job-run.sh 外壳）。
# 测试：FANWATCH_PROBE_CMD 注入探针、FANWATCH_FAN_CMD 替换动作脚本、NOTIFY_DRY=1 不弹窗。
set -uo pipefail

LAPTOP="test_@10.10.10.13"
RLOG='C:\Users\test_\_dsh-tmp\fan-policy.log'
FSCLI='D:\tool\Open-Mechrevo-FanSlider\bin\Release\net8.0-windows\FanSlider.exe'
FSLOG='D:\tool\Open-Mechrevo-FanSlider\bin\Release\net8.0-windows\selftest.log'
FANSH="${FANWATCH_FAN_CMD:-$HOME/.files/dsh/bin/laptop-fan.sh}"
NOTIFY="$HOME/.files/dsh/bin/lib/notify.sh"
LOGDIR="${FANWATCH_LOGDIR:-$HOME/.dsh/logs}"
LOG="$LOGDIR/laptop-fan-temp-watch.log"
REPORT="$LOGDIR/fan-boost-report.log"
STATE="${FANWATCH_STATE:-$HOME/.dsh/laptop-fan-boost-state}"

T_WARN="${FANWATCH_T_WARN:-82}"
T_PANIC="${FANWATCH_T_PANIC:-85}"
COOL_DELTA="${FANWATCH_COOL_DELTA:-5}"    # 相对峰值降这么多 → 视为已降温
COOL_ABS="${FANWATCH_COOL_ABS:-80}"       # 或绝对降到这个温度以下
COOL_TICKS="${FANWATCH_COOL_TICKS:-2}"    # 连续 N 拍满足才算稳住
GIVEUP_SECS="${FANWATCH_GIVEUP_SECS:-900}"
HANDOVER_TEMP="${FANWATCH_HANDOVER_TEMP:-70}"    # 先生 2026-09-27 令：降到这个温度附近才交还 EC/Windows 自动调度
HANDOVER_TICKS="${FANWATCH_HANDOVER_TICKS:-2}"   # 连续 N 拍 ≤ HANDOVER_TEMP 才交还
MAX_HOLD_SECS="${FANWATCH_MAX_HOLD_SECS:-3600}"  # 兜底：保持这么久且已降 ≤ T_PANIC-10 也交还
NO_ACTION="${FANWATCH_NO_ACTION:-0}"
PROBE_CMD="${FANWATCH_PROBE_CMD:-}"
HEARTBEAT_MAX_AGE="${FANWATCH_HB_MAX_AGE:-90}"
PANIC_ACK="${FANWATCH_PANIC_ACK:-$HOME/.dsh/.laptop-fan-panic-ack}"   # 已处理过的守护进程 PANIC 时间戳
PANIC_WINDOW="${FANWATCH_PANIC_WINDOW:-120}"                          # PANIC 行只在这个秒数内被认作本次事件
PANIC_COOLDOWN="${FANWATCH_PANIC_COOLDOWN:-300}"                      # 两次高温事件之间的最小间隔（守护进程可能持续重写 PANIC 行）
EVENT_TS="${FANWATCH_EVENT_TS:-$HOME/.dsh/.laptop-fan-last-event}"    # 上次进入高温事件的时间戳

mkdir -p "$LOGDIR" "$(dirname "$EVENT_TS")" "$(dirname "$PANIC_ACK")" 2>/dev/null
log(){ echo "[$(date '+%F %T')] $*" >> "$LOG"; }
nlog(){ [ -x "$NOTIFY" ] || return 0
  local lvl="$1" title="$2" msg="$3"; shift 3
  "$NOTIFY" "$lvl" "$title" "$msg" --component laptop-fan "$@" >>"$LOG" 2>&1 || true; }
ssh_l(){ ssh -o BatchMode=yes -o ControlMaster=no -o ConnectTimeout=8 "$LAPTOP" "$1" 2>/dev/null | tr -d '\r'; }  # Windows ssh 输出 CRLF，去掉 CR 免得「2595\rMHz」


# ---------- 状态文件（简单 key=value，避免依赖 jq） ----------
st_get(){ [ -f "$STATE" ] || return 0; awk -F= -v k="$1" '$1==k{sub(/^[^=]*=/,"",$0); print; exit}' "$STATE" 2>/dev/null; }
st_set(){ local tmp; tmp=$(mktemp); local k v keys=" "
  for kv in "$@"; do keys="$keys${kv%%=*} "; done
  if [ -f "$STATE" ]; then
    while IFS= read -r line; do
      k="${line%%=*}"
      case "$keys" in *" $k "*) continue;; esac
      [ -n "$line" ] && echo "$line" >> "$tmp"
    done < "$STATE"
  fi
  for kv in "$@"; do echo "$kv" >> "$tmp"; done
  mv "$tmp" "$STATE"; }
st_clear(){ rm -f "$STATE"; }
now(){ date +%s; }

# ---------- 探针 ----------
probe(){
  if [ -n "$PROBE_CMD" ]; then bash -c "$PROBE_CMD"; return 0; fi
  ssh_l "powershell -NoProfile -Command \"& { \$h=(Get-Content -LiteralPath '$RLOG' -Tail 60 -ErrorAction SilentlyContinue | Select-String -Pattern 'HEARTBEAT' | Select-Object -Last 1); if(\$h){'HB '+\$h.Line}else{'HB -'}; \$k=(Get-Content -LiteralPath '$RLOG' -Tail 200 -ErrorAction SilentlyContinue | Select-String -CaseSensitive -Pattern '\] PANIC' | Select-Object -Last 1); if(\$k){'PANIC '+\$k.Line}; \$p=Get-Process FanPolicy -ErrorAction SilentlyContinue; if(\$p){'PID '+\$p.Id}else{'PID NONE'} }\""
}
fld(){ printf '%s' "$1" | grep -o "$2=[0-9A-Fa-fx.]*" | head -1 | cut -d= -f2; }
age_of(){  # 心跳时间戳 → 距今秒数（解析不出则 99999）
  local ts; ts=$(printf '%s' "$1" | grep -o '^\[[0-9-]* [0-9:]*' | tr -d '[')
  [ -n "$ts" ] || { echo 99999; return; }
  local e; e=$(date -j -f "%Y-%m-%d %H:%M:%S" "$ts" +%s 2>/dev/null) || { echo 99999; return; }
  echo $(( $(now) - e )); }
read_751(){  # 直读 0x751（守护进程没跑时心跳里没有这个字段，用它确认 FanBoost 位）
  [ -n "$PROBE_CMD" ] && { echo "${FANWATCH_751_FIXTURE:-0x40}"; return; }
  local out
  out=$(ssh_l "powershell -NoProfile -Command \"& { & '$FSCLI' --read 751; Start-Sleep -Milliseconds 300; Get-Content -LiteralPath '$FSLOG' -Tail 6 }\"")
  printf '%s\n' "$out" | grep -o '0x751 = 0x[0-9A-Fa-f]*' | tail -1 | awk '{print $3}'; }
boost_state_now(){  # ON / OFF / 未知
  local v="$1"; [ -z "$v" ] && v=$(read_751)
  if [ -z "$v" ]; then echo "未知"; elif boost_on_bit "$v"; then echo ON; else echo OFF; fi; }
read_rpm(){  # 上游 CLI 读 0x464/0x465(风扇1) 0x46C/0x46B(风扇2)
  [ -n "$PROBE_CMD" ] && { echo "${FANWATCH_RPM_FIXTURE:-2359/2369}"; return; }
  local out a b c d
  out=$(ssh_l "powershell -NoProfile -Command \"& { & '$FSCLI' --read 464 465 46C 46B; Start-Sleep -Milliseconds 300; Get-Content -LiteralPath '$FSLOG' -Tail 10 }\"")
  a=$(printf '%s\n' "$out" | grep -o '0x464 = 0x[0-9A-Fa-f]*' | tail -1 | awk '{print $3}' | sed 's/0x//')
  b=$(printf '%s\n' "$out" | grep -o '0x465 = 0x[0-9A-Fa-f]*' | tail -1 | awk '{print $3}' | sed 's/0x//')
  c=$(printf '%s\n' "$out" | grep -o '0x46C = 0x[0-9A-Fa-f]*' | tail -1 | awk '{print $3}' | sed 's/0x//')
  d=$(printf '%s\n' "$out" | grep -o '0x46B = 0x[0-9A-Fa-f]*' | tail -1 | awk '{print $3}' | sed 's/0x//')
  local r1="" r2=""
  [ -n "$a" ] && [ -n "$b" ] && r1=$(( (16#$a << 8) | 16#$b ))
  [ -n "$c" ] && [ -n "$d" ] && r2=$(( (16#$c << 8) | 16#$d ))
  echo "${r1:-?}/${r2:-?}"; }

snapshot(){  # 输出一行：temp|power|sm|dutycpu|dutygpu|boost|pid|age
  local out hb pid temp power sm dc dg b751 age
  out=$(probe); hb=$(printf '%s\n' "$out" | grep '^HB ' | head -1 | sed 's/^HB //')
  pid=$(printf '%s\n' "$out" | awk '/^PID /{print $2}')
  [ "$pid" = "NONE" ] && pid=""
  if [ -n "$hb" ] && [ "$hb" != "-" ]; then
    age=$(age_of "$hb")
    temp=$(fld "$hb" gpu_temp); temp="${temp%[A-Za-z]}"
    power=$(fld "$hb" gpu_power); power="${power%W}"
    sm=$(fld "$hb" gpu_sm); sm="${sm%MHz}"
    dc=$(fld "$hb" duty_0x75B); dg=$(fld "$hb" duty_0x75C); b751=$(fld "$hb" '0x751')
  fi
  if [ -z "${temp:-}" ] || [ "${age:-99999}" -gt "$HEARTBEAT_MAX_AGE" ]; then
    # 守护进程没跑/心跳过期 → nvidia-smi 兜底
    local nm; nm=$(ssh_l "nvidia-smi --query-gpu=temperature.gpu,power.draw,clocks.sm --format=csv,noheader,nounits")
    if [ -z "$PROBE_CMD" ] && [ -n "$nm" ]; then
      temp=$(echo "$nm" | cut -d, -f1 | tr -d ' '); power=$(echo "$nm" | cut -d, -f2 | tr -d ' '); sm=$(echo "$nm" | cut -d, -f3 | tr -d ' ')
      dc="-"; dg="-"; b751=""; age=0
      [ -z "$pid" ] && pid=""
    fi
    # 测试注入时不再兜底 ssh
    [ -n "$PROBE_CMD" ] && [ -z "${temp:-}" ] && temp=$(printf '%s\n' "$out" | grep -o 'gpu_temp=[0-9]*' | head -1 | cut -d= -f2)
    [ -n "$PROBE_CMD" ] && [ "${age:-99999}" -gt "$HEARTBEAT_MAX_AGE" ] && age=0
  fi
  # 守护进程自己的 PANIC 行（两次采样之间的瞬时高温）
  local pline pts ptemp pepoch
  pline=$(printf '%s\n' "$out" | grep '^PANIC ' | head -1 | sed 's/^PANIC //')
  if [ -n "$pline" ]; then
    ptemp=$(fld "$pline" gpu_temp); ptemp="${ptemp%[A-Za-z]}"
    pts=$(printf '%s' "$pline" | grep -o '^\[[0-9][0-9-]* [0-9:][0-9:]*' | tr -d '[')
    [ -n "$pts" ] && pepoch=$(date -j -f '%Y-%m-%d %H:%M:%S' "$pts" +%s 2>/dev/null)
  fi
  echo "${temp:-?}|${power:-?}|${sm:-?}|${dc:-?}|${dg:-?}|${b751:-}|${pid:-}|${age:-?}|${ptemp:-}|${pepoch:-}|${pts:-}"; }

boost_on_bit(){ local v="${1:-}"; v="${v#0x}"; v="${v#0X}"; [ -n "$v" ] || return 1; [ $(( 16#$v & 0x40 )) -ne 0 ]; }

ensure_boost(){  # 确保 FanBoost 开着；返回 owner（daemon|us|failed）
  local b="$1"
  if boost_on_bit "$b"; then echo daemon; return; fi
  if [ "$NO_ACTION" = "1" ]; then echo skipped; return; fi
  log "0x751=${b:-空} 未置 FanBoost 位 ⇒ 调 laptop-fan.sh boost on"
  "$FANSH" boost on >>"$LOG" 2>&1
  sleep 8
  local s2 b2; s2=$(snapshot); b2=$(echo "$s2" | awk -F'|' '{print $6}')
  [ -z "$b2" ] && b2=$(read_751)
  if boost_on_bit "$b2"; then echo us; else echo failed; fi; }

restore_now(){  # $1 = 本拍探到的 FanPolicy pid（空 = 守护进程没跑）
  if [ -n "${1:-}" ]; then log "FanBoost 是我们亲手开的 ⇒ 交还 EC（laptop-fan.sh auto）"; "$FANSH" auto >>"$LOG" 2>&1
  else log "守护进程未运行（上游 CLI 直写的 FanBoost 位）⇒ laptop-fan.sh boost off"; "$FANSH" boost off >>"$LOG" 2>&1; fi }

# ---------- 主流程 ----------
s=$(snapshot)
temp="${s%%|*}"; rest="${s#*|}"; power="${rest%%|*}"; rest="${rest#*|}"
sm="${rest%%|*}"; rest="${rest#*|}"; dc="${rest%%|*}"; rest="${rest#*|}"
dg="${rest%%|*}"; rest="${rest#*|}"; b751="${rest%%|*}"; rest="${rest#*|}"
pid="${rest%%|*}"; rest="${rest#*|}"; age="${rest%%|*}"; rest="${rest#*|}"
p_temp="${rest%%|*}"; rest="${rest#*|}"; p_epoch="${rest%%|*}"; p_ts="${rest#*|}"

case "${1:-tick}" in
  status)
    echo "GPU 温度: ${temp}℃  功耗: ${power}W  显存时钟 SM: ${sm}MHz"
    echo "duty: CPU ${dc} / GPU ${dg}   FanBoost(0x751): ${b751:-(未知)}   FanPolicy pid: ${pid:-未运行}   心跳年龄: ${age}s"
    echo "状态文件: $([ -f "$STATE" ] && cat "$STATE" || echo '（空闲）')"
    exit 0;;
esac

if ! [[ "$temp" =~ ^[0-9]+$ ]]; then log "探针未取到温度（probe=${s}）⇒ 跳过"; exit 0; fi

phase=$(st_get phase)
if [ "$phase" = "panic" ]; then
  temp0=$(st_get temp0); peak=$(st_get peak); t0=$(st_get t0); owner=$(st_get owner); rpm0=$(st_get rpm0)
  ct=$(st_get cool_ticks); rep=$(st_get reported); h70=$(st_get hold70); gu=$(st_get gaveup)
  [ -n "$peak" ] && [ "$temp" -gt "$peak" ] && { peak="$temp"; }
  cool_ticks="${ct:-0}"
  if [ "$temp" -le $(( peak - COOL_DELTA )) ] || [ "$temp" -le "$COOL_ABS" ]; then cool_ticks=$(( cool_ticks + 1 )); else cool_ticks=0; fi
  hold70="${h70:-0}"
  if [ "$temp" -le "$HANDOVER_TEMP" ]; then hold70=$(( hold70 + 1 )); else hold70=0; fi
  secs=$(( $(now) - ${t0:-$(now)} ))
  st_save(){ st_set "phase=panic" "temp0=$temp0" "peak=$peak" "t0=$t0" "owner=$owner" "rpm0=${rpm0:-}" \
      "cool_ticks=$cool_ticks" "reported=${1:-${rep:-0}}" "hold70=$hold70" "gaveup=${2:-${gu:-0}}"; }
  handover(){  # 交还 EC / Windows 自动调度（先生 2026-09-27 令：降到 HANDOVER_TEMP 附近才交还）
    local why="$1" rpm_now
    rpm_now=$(read_rpm)
    log "$why ⇒ 交还 EC/Windows 自动调度（现在 ${temp}℃，峰值 ${peak}℃）"
    printf '[%s] 交还 EC：峰值 %s℃ → %s℃｜保持 %ss｜RPM %s→%s｜原因 %s\n' \
      "$(date '+%F %T')" "$peak" "$temp" "$secs" "${rpm0:-?}" "$rpm_now" "$why" >> "$REPORT"
    nlog info "✅ FanBoost 已交还 EC" "峰值 ${peak}℃ → 现在 ${temp}℃｜保持 ${secs}s｜RPM ${rpm0:-?}→${rpm_now}" \
      --component laptop-fan --persona anna \
      --points "${why}；温度已降到 Windows/EC 能独立接手的水平（交还线 ${HANDOVER_TEMP}℃）；FanBoost 共保持 ${secs}s" \
      --advice "后续由 EC/Windows 自动调度接管；再次上到 ${T_PANIC}℃ 我会立即重新满速"
    if [ "$owner" = "us" ]; then restore_now "$pid"; else log "FanBoost 由守护进程持有（owner=daemon）⇒ 不做 auto，交回守护进程阈值逻辑"; fi
    st_clear; exit 0; }
  # ① 交还判定优先：连续 HANDOVER_TICKS 拍 ≤ HANDOVER_TEMP（先生令：不立刻停，等 Windows 能接手）
  if [ "$hold70" -ge "$HANDOVER_TICKS" ]; then
    handover "温度已降到 ${temp}℃ ≤ 交还线 ${HANDOVER_TEMP}℃（连续 ${hold70} 拍）"
  fi
  # ⑤ 兜底交还：保持过久且已明显降温（≤ T_PANIC-10），避免无限占着 FanBoost
  if [ "$secs" -ge "$MAX_HOLD_SECS" ] && [ "$temp" -le $(( T_PANIC - 10 )) ]; then
    handover "FanBoost 已保持 ${secs}s（≥${MAX_HOLD_SECS}s）且已降到 ${temp}℃"
  fi
  # ② 降温报告（只报一次，**不交还**）
  if [ "$cool_ticks" -ge "$COOL_TICKS" ] && [ "${rep:-0}" != "1" ]; then
    rpm_now=$(read_rpm)
    d1=$(( peak - temp )); d2=$(( temp0 - temp ))
    log "降温达标：峰值 ${peak}℃ → ${temp}℃（-${d1}℃），起点 ${temp0}℃（-${d2}℃），用时 ${secs}s，RPM ${rpm0:-?}→${rpm_now}（FanBoost 继续保持，等 ≤${HANDOVER_TEMP}℃ 再交还）"
    printf '[%s] 高温事件：峰值 %s℃ → %s℃（降 %s℃）｜起点 %s℃（降 %s℃）｜用时 %ss｜FanBoost %s｜RPM %s→%s｜duty CPU %s/GPU %s\n' \
      "$(date '+%F %T')" "$peak" "$temp" "$d1" "$temp0" "$d2" "$secs" "$(boost_state_now "$b751")" "${rpm0:-?}" "$rpm_now" "$dc" "$dg" >> "$REPORT"
    nlog alert "✅ FanBoost 降温报告" "峰值 ${peak}℃ → 现在 ${temp}℃（降 ${d1}℃）｜起点 ${temp0}℃｜用时 ${secs}s｜RPM ${rpm0:-?}→${rpm_now}" \
      --persona anna --sticky --no-sound \
      --points "启动时 ${temp0}℃，峰值 ${peak}℃，回落到 ${temp}℃（比峰值低 ${d1}℃，比起点低 ${d2}℃）；FanBoost 持续 ${secs}s；转速 ${rpm0:-?} → ${rpm_now} RPM" \
      --cause "GPU 达到 ${T_PANIC}℃ 触发 FanBoost 满速（+ route.sh 同步降算力档）" \
      --advice "按先生令 FanBoost 此刻**不交还**，继续保持到 ≤${HANDOVER_TEMP}℃（Windows/EC 能独立接手）再移交；届时我再发一条「已交还」通知"
    st_save 1; exit 0
  fi
  # ③ 超过 GIVEUP_SECS 仍未降（只报一次；FanBoost 继续保持，不再交还）
  if [ "$secs" -ge "$GIVEUP_SECS" ] && [ "${gu:-0}" != "1" ]; then
    rpm_now=$(read_rpm); d1=$(( peak - temp ))
    log "⚠️ FanBoost 后温度未降：仍在 ${temp}℃（峰值 ${peak}℃），已 ${secs}s（FanBoost 继续保持）"
    printf '[%s] ⚠️ 高温未降：峰值 %s℃ → %s℃（仅降 %s℃）｜用时 %ss｜FanBoost %s｜RPM %s→%s\n' \
      "$(date '+%F %T')" "$peak" "$temp" "$d1" "$secs" "$(boost_state_now "$b751")" "${rpm0:-?}" "$rpm_now" >> "$REPORT"
    nlog critical "🔥 FanBoost 已开但温度未降" "GPU 仍 ${temp}℃（峰值 ${peak}℃，已 ${secs}s），转速 ${rpm_now} RPM" \
      --persona kagemusha \
      --points "峰值 ${peak}℃，当前 ${temp}℃，${secs}s 内只降了 ${d1}℃；RPM ${rpm0:-?} → ${rpm_now}；按先生令 FanBoost 继续保持，降到 ${HANDOVER_TEMP}℃ 才交还" \
      --cause "环境温度高/进风口受阻/负载过重，风扇已满速仍压不住" \
      --advice "降低负载（停掉游戏本上的推理任务），或抬高机身、清理进风口"
    st_save "${rep:-0}" 1; exit 0
  fi
  st_save
  log "高温中：${temp}℃（峰值 ${peak}℃，起点 ${temp0}℃，已 ${secs}s，cool_ticks=${cool_ticks}，hold70=${hold70}）"
  exit 0
fi

# 空闲阶段：守护进程在两次采样之间自己 PANIC 过 ⇒ 以那一刻为高温事件起点（采样可能错过瞬时高温）
if [ -n "${p_epoch:-}" ]; then
  p_age=$(( $(now) - p_epoch ))
  p_last=$(cat "$EVENT_TS" 2>/dev/null || echo 0)
  if [ "$p_age" -le "$PANIC_WINDOW" ] && [ "$(cat "$PANIC_ACK" 2>/dev/null)" != "$p_ts" ] \
     && [ $(( p_epoch - p_last )) -ge "$PANIC_COOLDOWN" ]; then
    echo "$p_ts" > "$PANIC_ACK"; echo "$p_epoch" > "$EVENT_TS"
    peak="${p_temp:-$temp}"; rpm0=$(read_rpm)
    log "守护进程 PANIC（${p_ts}，${p_age}s 前，峰值 ${peak}℃）⇒ 记为高温事件起点（owner=daemon，现在 ${temp}℃）"
    nlog critical "🔥 高温预警：GPU 峰值 ${peak}℃ —— FanBoost 已开" "守护进程在 ${p_age}s 前触达 ${T_PANIC}℃，已满速；现在 ${temp}℃" \
      --persona kagemusha \
      --points "峰值 ${peak}℃，现在 ${temp}℃；转速 ${rpm0} RPM；duty CPU ${dc}/GPU ${dg}；FanBoost 位 0x751=${b751:-未知}（守护进程自己开的）" \
      --cause "GPU 温度触达 t_panic=${T_PANIC}℃（安静档压不住），由 FanPolicy 守护进程判定并满速" \
      --advice "已满速 + route.sh 同步降算力档；温度回落后我再发一条「降温报告」告知降了多少度"
    st_set "phase=panic" "temp0=$peak" "peak=$peak" "t0=$p_epoch" "owner=daemon" "rpm0=$rpm0" "cool_ticks=0" "reported=0" "hold70=0" "gaveup=0"
    exit 0
  fi
fi

# phase 空闲
if [ "$temp" -ge "$T_PANIC" ]; then
  owner=$(ensure_boost "$b751")
  rpm0=$(read_rpm)
  log "🔥 高温预警：GPU ${temp}℃ ≥ ${T_PANIC}℃ ⇒ 提示 + FanBoost（owner=${owner}，0x751=${b751:-?}，RPM=${rpm0}）"
  if [ "$owner" = "failed" ]; then
    nlog critical "🔥 高温预警：FanBoost 未能开启" "GPU ${temp}℃（≥${T_PANIC}℃），尝试开启满速失败，0x751=${b751:-未知}" \
      --persona kagemusha --points "温度 ${temp}℃，功耗 ${power}W，SM ${sm}MHz，duty CPU ${dc}/GPU ${dg}" \
      --cause "守护进程未运行或 EC 句柄被占用，FanBoost 位没写进去" \
      --advice "在游戏本上跑 FanSlider.exe --boost on，或检查 FanPolicy.exe 是否卡死"
  else
    nlog critical "🔥 高温预警：GPU ${temp}℃ —— FanBoost 已开" "达到 ${T_PANIC}℃ 阈值，已满速（100%）并同步降算力档" \
      --persona kagemusha \
      --points "温度 ${temp}℃，功耗 ${power}W，SM ${sm}MHz；转速 ${rpm0} RPM；duty CPU ${dc}/GPU ${dg}；FanBoost 位 0x751=${b751:-未知}（owner=${owner}）" \
      --cause "GPU 温度触达 t_panic=${T_PANIC}℃（安静档 29%/30% 在 ${sm}MHz 下压不住）" \
      --advice "已自动满速 + 降算力档；回落后我再发一条「降温报告」告知降了多少度"
  fi
  st_set "phase=panic" "temp0=$temp" "peak=$temp" "t0=$(now)" "owner=$owner" "rpm0=$rpm0" "cool_ticks=0" "reported=0" "hold70=0" "gaveup=0"
  echo "$(now)" > "$EVENT_TS"
  exit 0
fi

if [ "$temp" -ge "$T_WARN" ]; then
  nlog warn "高温预警（未到 FanBoost 点）" "GPU ${temp}℃（预警 ${T_WARN}℃，FanBoost 点 ${T_PANIC}℃）" \
    --persona anna --points "功耗 ${power}W，SM ${sm}MHz，duty CPU ${dc}/GPU ${dg}" \
    --cause "负载持续，温度在预警线与 FanBoost 线之间" --advice "route.sh 会继续降算力档；到 ${T_PANIC}℃ 我会满速并通知您"
  log "预警：${temp}℃ ≥ ${T_WARN}℃（未到 ${T_PANIC}℃）"
  exit 0
fi

exit 0
