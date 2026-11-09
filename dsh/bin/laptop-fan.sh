#!/bin/bash
# 游戏本风扇策略控制（Mac 侧入口）—— 2026-09-27 先生令「FanSlider 全程接管 + 合理使用 FanBoost」
#
# 机制：游戏本上有一个 on-demand 计划任务 `dsh-fan-policy`，跑我们基于
#   nemoiwkryang/Open-Mechrevo-FanSlider 的 EC 代码编译的 headless 守护进程
#   （源码 ~/.files/dsh/fan-policy/，部署 C:\Users\test_\_dsh-tmp\FanPolicy\）。
#   守护进程读策略 JSON，每次心跳重读 ⇒ 改策略 = 改 JSON；停 = 建 stop 文件（它会优雅交还 EC）。
#
# 用法: laptop-fan.sh quiet [cpu_scale] [gpu_scale] [min_duty] | auto | boost on|off | status | restart
set -u
LAPTOP="test_@10.10.10.13"
TASK="dsh-fan-policy"
RDIR='C:\Users\test_\_dsh-tmp'          # 单反斜杠：给 scp / schtasks / type 用
POLICY="$RDIR\\fan-policy.json"
STOPF="$RDIR\\fan-policy.stop"
RLOG="$RDIR\\fan-policy.log"
# 写进 JSON 的字面量必须是双反斜杠（JSON 里 \\ = 一个反斜杠）；
# 曾经用单反斜杠 ⇒ 守护进程每次心跳报 "policy parse error: 'U' is an invalid
# escapable character ... $.stop_file"，静默回落到内置默认 0.6/25% —— 2026-09-27 修复。
JSON_DIR='C:\\Users\\test_\\_dsh-tmp'
BS='\\'                                   # JSON 里 \\ 才是一个反斜杠；用变量拼装避免 \\f 被当成换页符
JSON_STOP="$JSON_DIR${BS}fan-policy.stop"
JSON_LOG="$JSON_DIR${BS}fan-policy.log"
MARK="$HOME/.dsh/laptop-fan-quiet"      # 本地状态标：存在 = 我们已请求 quiet
LOG="$HOME/.dsh/laptop-fan.log"
CMD="${1:-status}"

log(){ echo "[$(date '+%F %T')] [fan:$CMD] $*" >> "$LOG"; }
nlog(){ local N="$HOME/.files/dsh/bin/lib/notify.sh"; [ -x "$N" ] || return 0
  local lvl="$1" ttl="$2" msg="$3"; shift 3
  "$N" "$lvl" "$ttl" "$msg" --component laptop-fan "$@" >/dev/null 2>&1 || true; }
ssh_l(){ ssh -o BatchMode=yes -o ControlMaster=no -o ConnectTimeout=8 "$LAPTOP" "$1" 2>/dev/null | tr -d '\r'; }  # Windows ssh 输出 CRLF，去掉 CR（#343 同类）

task_exists(){ ssh_l "schtasks /Query /TN $TASK >nul 2>&1"; }
proc_running(){ ssh_l 'tasklist /FI "IMAGENAME eq FanPolicy.exe" /NH' | grep -qi 'FanPolicy.exe'; }

push_policy(){  # $1 = 本地 JSON 文件
  scp -o ConnectTimeout=8 -q "$1" "$LAPTOP:$RDIR/fan-policy.json" >/dev/null 2>&1
}

write_quiet_policy(){
  local cs="${1:-0.6}" gs="${2:-0.6}" md="${3:-25}" tmp
  tmp=$(mktemp /tmp/fan-policy.XXXXXX.json)
  cat > "$tmp" <<EOF
{
  "mode": "quiet",
  "cpu_scale": $cs,
  "gpu_scale": $gs,
  "min_duty_pct": $md,
  "refuse_if_armed": false,
  "t_hi": 82,
  "t_panic": 85,
  "heartbeat_ms": 5000,
  "stop_file": "$JSON_STOP",
  "log_file": "$JSON_LOG"
}
EOF
  push_policy "$tmp"; local rc=$?; rm -f "$tmp"; return $rc
}

write_mode_policy(){  # $1 = quiet|oem|boost
  local tmp; tmp=$(mktemp /tmp/fan-policy.XXXXXX.json)
  cat > "$tmp" <<EOF
{
  "mode": "$1",
  "cpu_scale": 0.6,
  "gpu_scale": 0.6,
  "min_duty_pct": 25,
  "refuse_if_armed": false,
  "t_hi": 82,
  "t_panic": 85,
  "heartbeat_ms": 5000,
  "stop_file": "$JSON_STOP",
  "log_file": "$JSON_LOG"
}
EOF
  push_policy "$tmp"; local rc=$?; rm -f "$tmp"; return $rc
}


# ★ 先生 2026-09-28「可以」：顺手清残留 Turbo 位（0x751 的 0x10）。
#   现场实测（`FanSlider.exe --read 751`；注：--read 只写应用目录 selftest.log，不走 stdout，
#   要再 findstr 取回）：--boost on ⇒ 0x751=0x50(80)；--boost off ⇒ 0x751=0x10(16)
#   —— 上游只清了 0x40，**Turbo 授予位 0x10 残留**（这就是交还后反而更吵的原因）；--restore ⇒ 0x751=0x00。
FS_CLI='"D:\tool\Open-Mechrevo-FanSlider\bin\Release\net8.0-windows\FanSlider.exe"'
FS_SLOT='D:\tool\Open-Mechrevo-FanSlider\bin\Release\net8.0-windows\selftest.log'
read_751(){
  ssh_l "$FS_CLI --read 751" >/dev/null 2>&1
  ssh_l "findstr 0x751 $FS_SLOT" | tail -1 | sed -n 's/.*0x751 *= *\(0x[0-9A-Fa-f]*\).*/\1/p'
}
clear_leftover_turbo(){   # 仅在守护进程不在时由调用点触发
  proc_running && return 0
  local v; v=$(read_751)
  case "${v:-x}" in
    0x*) ;;
    *) log "残留 Turbo 位检查跳过：读不到 0x751（${v}）"; return 0 ;;
  esac
  if [ $(( v & 16 )) -ne 0 ]; then
    ssh_l "$FS_CLI --restore" >/dev/null 2>&1
    log "0x751=$v 残留 Turbo 位 0x10 ⇒ 已用上游 --restore 清零（先生 2026-09-28「可以」）"
  else
    log "0x751=$v 无残留 Turbo 位"
  fi
}

case "$CMD" in
quiet)
  cs="${2:-0.6}"; gs="${3:-0.6}"; md="${4:-25}"
  if ! task_exists; then log "计划任务 $TASK 不存在 ⇒ 跳过（守护进程尚未部署/验证）"; exit 3; fi
  if [ -f "$MARK" ] && proc_running; then exit 0; fi   # 已在安静档：不重复动作
  write_quiet_policy "$cs" "$gs" "$md" || { log "策略 JSON 下发失败"; exit 4; }
  ssh_l "del $STOPF" >/dev/null 2>&1
  ssh_l "schtasks /Run /TN $TASK" >/dev/null 2>&1
  sleep 3
  if proc_running; then : > "$MARK"; log "已进入安静档（cpu_scale=$cs gpu_scale=$gs min_duty=${md}）"; else log "任务已拉起但未见 FanPolicy.exe —— 请查 $RLOG"; exit 5; fi
  ;;
boost)
  sub="${2:-on}"
  if ! task_exists || ! proc_running; then
    # 守护进程不在：退回上游 CLI 直接置 FanBoost 位（他自带 GUI 也能看到）
    if [ "$sub" = "on" ]; then ssh_l '"D:\tool\Open-Mechrevo-FanSlider\bin\Release\net8.0-windows\FanSlider.exe" --boost on' >/dev/null 2>&1
    else ssh_l '"D:\tool\Open-Mechrevo-FanSlider\bin\Release\net8.0-windows\FanSlider.exe" --boost off' >/dev/null 2>&1; fi
    log "守护进程未运行 ⇒ 用上游 CLI 直接 ${sub} FanBoost"
    [ "$sub" = "off" ] && clear_leftover_turbo   # ★ 0x40 已清但 0x10 会残留 ⇒ 补一次 --restore
  else
    write_mode_policy "$([ "$sub" = on ] && echo boost || echo quiet)" && log "守护进程策略已切到 $sub"
  fi
  ;;
auto)
  # 交还 EC：建 stop 文件 → 守护进程优雅 Dispose（还原表区+门控）。
  # 无本地标记 = 我们没请求过接管 ⇒ 立刻返回（route.sh 每分钟都会调它，必须零 ssh 秒退）。
  [ -f "$MARK" ] || exit 0
  ssh_l "echo stop > $STOPF" >/dev/null 2>&1
  for i in $(seq 1 4); do sleep 2; proc_running || break; done   # 心跳 5s ⇒ 最多等 8s，不阻塞 watch 循环
  rm -f "$MARK"
  if proc_running; then
    # ★ 2026-09-27 现场实测：EC 句柄被官方 GUI/服务竞争时，守护进程主循环会**静默卡死**
    #   （心跳停、stop 文件无人理、进程仍活、门控仍武装）⇒ 优雅交还不可靠，必须能硬释放：
    #   结束任务 + 杀进程 + 用上游 CLI 的 --restore 解除自定义表武装（0xEF3/0xEF8=0、0x7C5 bit7 清、0x751=0）。
    log "⚠️ 优雅交还超时（守护进程可能已卡死）⇒ 硬释放：结束任务 + 杀进程 + 上游 --restore 解除武装"
    ssh_l "schtasks /End /TN $TASK" >/dev/null 2>&1
    ssh_l 'taskkill /F /IM FanPolicy.exe' >/dev/null 2>&1
    sleep 2
    ssh_l '"D:\tool\Open-Mechrevo-FanSlider\bin\Release\net8.0-windows\FanSlider.exe" --restore' >/dev/null 2>&1
    sleep 1
    if proc_running; then
      log "❌ 硬释放后 FanPolicy.exe 仍在运行（详见 ${RLOG}）"
      nlog alert "风扇策略交还失败（进程杀不掉）" "守护进程卡死且硬释放无效，游戏本风扇可能仍被自定义表接管" --persona anna --points "FanPolicy.exe 仍在；已尝试 schtasks /End + taskkill + 上游 --restore" --cause "EC 句柄竞争导致主循环卡死" --advice "手动在游戏本上跑 FanSlider.exe --restore，或重启 GCUBridge 服务"
      exit 6
    fi
    log "已硬释放：FanPolicy 结束 + 上游 --restore 移除自定义表（EC/OEM 主导）"
    nlog warn "风扇策略已硬释放（守护进程曾卡死）" "优雅交还超时，已用 taskkill + 上游 --restore 交还 EC" --persona anna --cause "EC 句柄竞争导致守护进程主循环卡死（详见 fan-policy.log）" --advice "已请子代理给守护进程加 EC 超时与停滞看门狗"
    exit 0
  fi
  clear_leftover_turbo   # ★ 交还后同样补清残留 Turbo 位（先生 2026-09-28「可以」）
  log "已交还 EC（OEM 曲线托管）"
  ;;
restart)
  "$0" auto >/dev/null 2>&1; sleep 2; "$0" quiet "${2:-0.6}" "${3:-0.6}" "${4:-25}"; exit $?
  ;;
status)
  echo "计划任务 $TASK: $(task_exists && echo 存在 || echo 不存在)"
  echo "FanPolicy.exe: $(proc_running && echo 运行中 || echo 未运行)"
  echo "本地标记 $MARK: $([ -f "$MARK" ] && echo 有 || echo 无)"
  echo "stop 文件: $(ssh_l "if exist $STOPF (echo yes) else (echo no)")"
  echo "远端策略 JSON:"; ssh_l "type $POLICY" | sed 's/^/  /'
  echo "远端日志尾部:"; ssh_l "powershell -NoProfile -Command \"Get-Content '$RLOG' -Tail 6\"" | sed 's/^/  /'
  ;;
*)
  echo "用法: laptop-fan.sh quiet [cpu_scale] [gpu_scale] [min_duty] | auto | boost on|off | status | restart"; exit 2;;
esac
