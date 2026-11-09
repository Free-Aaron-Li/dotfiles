#!/bin/bash
# PATH 修正（2026-10-16）：launchd 启动的作业 PATH 极简，node（/opt/homebrew/bin/node）不在其中，
#   会让 user_idle_secs() 报 "node: command not found" ⇒「先生消息空闲」恒为空 ⇒ 停机/升档判据失效。
#   追加在末尾（不覆盖既有解析顺序，行为零变化；只是让 node 可被找到）。
export PATH="$PATH:/opt/homebrew/bin"
# hindsight 日夜路由（用户 2026-09-18 决策 v2）
#   白天（day）：主 = 游戏本 qwen3:8b 全功率，兜底本机 Mac qwen3-4b-16k
#   夜间（night）：00:00–09:00 窗口内且「最近 30 分钟无会话活动」才降档
#         ★ 2026-09-27 先生令：安静窗口 = 00:00–09:00（原 08:00 延到 09:00）；
#           窗口内 = 风扇安静档（FanPolicy 接管 EC，先生认可的 29%/30–36% 占空比 ≈ 2340/2625 RPM）
#           + GPU 限频 900MHz + 低并发；窗口外/先生游戏 = 风扇交还 EC/OEM「系统自动主导」。
#         ★ 2026-09-26 先生令：night 档**仍然用游戏本**，只是「大幅降噪」——
#           GPU 锁频 900MHz（实测 115W→54W、78℃→69℃）+ 并发压到最低（见该档 HINDSIGHT_API_*_MAX_CONCURRENT）。
#           不再停游戏本 ollama（旧行为：切 Mac 算力 + 停游戏本），也不再降级到 Mac 主算力。
#   mac：先生玩游戏/显存被占时的**降级档**，纯本机 Mac 算力（兜底也指回 Mac）→ 绝不抢游戏本显存。
#   08:00：无论是否有会话，恢复白天全功率（并解除 GPU 限频）
# 用法: hindsight-route.sh day | night | night-force | mac | quiet-on [小时数] | quiet-off | watch | status
set -u
MODE="${1:-status}"
GPU_CAPPED=""; [ -f "$HOME/.dsh/laptop-gpu-capped" ] && GPU_CAPPED=1
PROF="$HOME/.hindsight/profiles"; ROUTE="$PROF/routes"; ENV="$PROF/coding-agent.env"
LOG="$HOME/.dsh/hindsight-route.log"; LAPTOP="test_@10.10.10.13"
# ★ 2026-10-06 先生令（起因：先生问「为什么本地算力抖动如此厉害？」→ 裁定「停机阈值 300s → 1800s」）：
#   原 STOP_AFTER=300 ⇒ 先生等 agent 干活的 5 分钟里既无新消息、Hindsight 又恰好无待办 ⇒ 停游戏本，
#   随后 Hindsight 任务到达就撞上死端点 ⇒ cloud-notice 播报「本地算力抖动」（30 天内 31 条、20 个窗口；
#   2026-10-06 13:40:05 停 → 13:41:09 生效 → 13:42:16 告警，先生 13:42:46 询问）。
#   拉起成本（约 1 分钟冷启动 + 连接池陈旧需 kickstart 清池）远大于空闲多留 25 分钟的电费（空闲 14–37W），
#   且游戏判据已排除 ollama 自身显存 ⇒ 常驻不再影响先生玩游戏。故与 IDLE_LIMIT 对齐为 1800s。
IDLE_LIMIT=1800; WIN_START=0; WIN_END=9; ACTIVE_LIMIT=60; STOP_AFTER="${LAPTOP_STOP_AFTER:-1800}"
# ★ 2026-10-06 先生令（先生原话：「mac 功耗严重问题基本上都是 mac 本地算力被调用导致的」→ 裁定「焊死」）：
#   MAC_LOCAL_COMPUTE=0（默认）⇒ 游戏模式 / 游戏本显存被占需要「降级」时，**绝不**拉起 Mac 本机
#   qwen3-4b-16k（127.0.0.1:11434，16k 上下文；日志实证单次请求 n_tokens=10785，会把 Mac CPU/GPU 拉满）。
#   改为暂停 hindsight daemon：本机零推理、绝不落云端，记忆处理排队，游戏结束由既有恢复块自动拉起。
#   要恢复旧的「降级走本机 Mac 算力」：用 LAPTOP_MAC_LOCAL=1 跑 watch（或把本行默认改成 1）。
MAC_LOCAL_COMPUTE="${LAPTOP_MAC_LOCAL:-0}"
# 安静档当前 GPU 上限（MHz）：热-负载联动会在 900/780/660/560 之间调档（先生令：声音优先 ⇒ 过热降算力）
GPU_CAP_FILE="$HOME/.dsh/laptop-gpu-cap-mhz"
# ★ 2026-10-11 先生令（先生问「游戏本为什么现在功耗这么大？我没有打游戏，是在处理什么吗？」
#   → 裁定「让它常驻 + 白天也限频」）：白天（窗口外、非强制安静）也把 GPU 上限压在安静档基线
#   DAY_CLOCK_CAP（默认 900MHz，与夜里同档），只有「先生游戏」时才完全放开（laptop_full_clocks）。
#   动机：白天间隔任务每次都冷加载 5.5GB 模型 → 满载瞬时升温（2026-10-11 实测 12:59:24 83℃、01:00:32 85℃），
#   而白天原来的行为是常驻满速（watch 每分钟 -rgc 解锁）。0 = 关闭本令、回到老的「白天满速」行为。
DAY_CLOCK_CAP="${LAPTOP_DAY_CAP:-900}"
case "$DAY_CLOCK_CAP" in 0|900|780|660|560) ;; *) DAY_CLOCK_CAP=900 ;; esac   # 只允许阶梯内取值（与看门狗补锁口径一致）
# ★ 2026-09-27 先生令（限频门槛，原话）：「限频是在温度连续跑超过30分钟后在执行降频，降温门槛为温度小于等于75摄氏度」
#   ⇒ 唯一的算力降档权威 = laptop_temp_cap_tick()：GPU ≥ CAP_TRIGGER_TEMP(76℃) **连续** CAP_AFTER_SECS(1800s)
#     才降一档（900→780→660→560，每再连续 30 分钟再降一档）；≤ CAP_RELEASE_TEMP(75℃) 连续
#     CAP_RELEASE_TICKS(2 拍) 才升回/解锁。温度不连续（掉到 76℃ 以下）计时清零；游戏模式一律不限频。
#   ⚠️ 旧的「≥76℃ 连续 3 分钟降一档 / ≤70℃ 5 分钟升回」阶梯已按先生令废止（见 laptop_clock_watchdog 注释）。
CAP_STATE="${LAPTOP_CAP_STATE:-$HOME/.dsh/laptop-temp-cap-state}"   # hot_since/step/step_since/cool_ticks
CAP_MARK="${LAPTOP_CAP_MARK:-$HOME/.dsh/laptop-temp-capped}"       # 温度限频生效中（只能由温度回升解除）
CAP_TRIGGER_TEMP="${LAPTOP_CAP_TRIGGER_TEMP:-76}"
CAP_RELEASE_TEMP="${LAPTOP_CAP_RELEASE_TEMP:-75}"
CAP_AFTER_SECS="${LAPTOP_CAP_AFTER_SECS:-1800}"
CAP_RELEASE_TICKS="${LAPTOP_CAP_RELEASE_TICKS:-2}"
CAP_LADDER="900 780 660 560"
CAP_RECOOL_SECS="${LAPTOP_CAP_RECOOL_SECS:-1200}"  # ★ 先生 2026-09-27「按照建议行事」：解锁后的冷却观察窗(20min)
                                                   #   600→1200s：10min 窗口下「解锁↔回档」几分钟就一轮，
                                                   #   事件流被反复横跳刷屏（实测 15:57→16:03 两轮）
                                                   #   窗口内若又升到 ≥CAP_TRIGGER_TEMP ⇒ 立刻回到刚解锁的档次（不必再等 30 分钟）
# ★ 先生 2026-09-29「可以」：**回档后 CAP_RECOOL_SECS 内不再解锁**（滞后规则，消除每分钟横跳）
#   实测（2026-09-29 20:43–20:50）：解锁后满载 60s 就冲到 83–84℃，而「≤75℃ 连续 2 拍」比观察窗更早生效
#   ⇒ 每约 2 分钟一轮「解锁↔回档」，解锁试探零收益。新规则：回档后 20 分钟内保持 900MHz（不再试探满速），
#   窗口到期才允许重新解锁；判定复用回档时间戳 recool_notify_at，不新增状态键。阈值一律未动。
# ★ 先生 2026-09-28「可以，白天本身环境温度就高」：白天加一条快速通道
#   ≥CAP_FAST_TEMP(83℃) **连续** CAP_FAST_AFTER_SECS(300s=5min) ⇒ 不等 CAP_AFTER_SECS(30min) 直接降一档；
#   夜里（安静窗口内/强制安静）仍只走 30 分钟规则；恢复规则不变（≤75℃ 连续 2 拍）
CAP_FAST_TEMP="${LAPTOP_CAP_FAST_TEMP:-83}"
CAP_FAST_AFTER_SECS="${LAPTOP_CAP_FAST_AFTER_SECS:-300}"
# 安静时段（2026-09-24 先生要求：游戏本挨着床，休息期间本地处理推迟到上班时间）
#   文件格式：首行 "YYYY-MM-DD HH:MM"（本地时间）；窗口内：不拉起 + 若在跑则停机；到点自动解除
QUIET_FILE="$HOME/.dsh/laptop-quiet-until"
# 强制安静开关（2026-09-26 先生夜测风噪）：存在 = 即使窗口外也保持 night 档 + GPU 限频；
#   由 route.sh quiet-on / quiet-off 维护（夜里先生要安静时手动开，白天手动关）。
QUIET_FORCE="$HOME/.dsh/laptop-quiet-force"
# watch 启停判据（2026-09-21 修正）：
#   启动 = 会话活跃（会话日志 mtime < ACTIVE_LIMIT）**或** 先生有新消息
#   停机 = 会话与先生**双双**空闲 ≥ STOP_AFTER 才停（2026-10-06 先生令：300s → 1800s，理由见第 19 行注释）
#   修正原因：原判据只看先生消息、60s 即停，长任务（agent 连续工具活动、先生无新消息）里
#   必然误停游戏本，hindsight retain/reflect 只能落云端并计费。2026-09-19「只看先生的消息」
#   保留为启动侧的兜底信号，但不再单独驱动停机。
log(){ echo "[$(date '+%F %T')] [$MODE] $*" >> "$LOG"; }
# ★ 变化提示（先生 2026-09-27 令：状态变化必须主动提示、不要静默）——统一走通知库。
#   info/warn 只入事件流（不横幅、不出声）；需要先生立刻知道的才用 alert。
nlog(){ local N="${NOTIFY_SH:-$HOME/.files/dsh/bin/lib/notify.sh}"; [ -x "$N" ] || return 0
  local lvl="$1" ttl="$2" msg="$3"; shift 3
  "$N" "$lvl" "$ttl" "$msg" --component hindsight-route "$@" >/dev/null 2>&1 || true; }
ssh_l(){ ssh -o BatchMode=yes -o ControlMaster=no -o ConnectTimeout=8 "$LAPTOP" "$1" 2>/dev/null; }
in_window(){ local h; h=$((10#$(date +%H))); [ "$h" -ge "$WIN_START" ] && [ "$h" -lt "$WIN_END" ]; }
# 先生消息空闲：从日志尾部倒着解 zstd 帧找 type=user/message，通常 1-5 帧即可命中。
user_idle_secs(){
  local cands
  cands=$(find "$HOME/.dsh/sessions" -maxdepth 3 -name 'session.v*.jsonl.zstd' -newermt '-3 hours' -exec stat -f '%m %N' {} + 2>/dev/null | sort -rn | head -3 | awk '{print $2}')
  [ -z "$cands" ] && { echo 99999; return; }
  node --input-type=module -e '
    import {readFileSync} from "node:fs";
    import {zstdDecompressSync} from "node:zlib";
    const magic = Buffer.from([0x28,0xB5,0x2F,0xFD]);
    let best = 0;
    for (const f of process.argv.slice(1)) {
      let buf; try { buf = readFileSync(f); } catch { continue; }
      const offs = []; let i = 0;
      while ((i = buf.indexOf(magic, i)) !== -1) { offs.push(i); i += 4; }
      for (let k = offs.length - 1; k >= 0; k--) {
        const end = (k + 1 < offs.length) ? offs[k + 1] : buf.length;
        let txt; try { txt = zstdDecompressSync(buf.subarray(offs[k], end)).toString("utf8"); } catch { continue; }
        if (!txt.includes("user/message")) continue;
        for (const line of txt.split("\n")) {
          if (!line.includes("user/message")) continue;
          try { const e = JSON.parse(line); if (e.type === "user/message" && e.time > best) best = e.time; } catch {}
        }
        break;
      }
    }
    console.log(best ? Math.round((Date.now() - best) / 1000) : 99999);
  ' $cands
}

session_idle_secs(){
  local n; n=$(find "$HOME/.dsh/sessions" -maxdepth 3 -name 'session.v*.jsonl.zstd' -newermt '-2 hours' -exec stat -f '%m' {} + 2>/dev/null | sort -rn | head -1)
  [ -z "$n" ] && { echo 99999; return; }; echo $(( $(date +%s) - n ))
}
# 是否处于「安静时段」（先生休息）：窗口内不拉起游戏本、若在跑则停机
in_quiet(){
  [ -f "$QUIET_FILE" ] || return 1
  local raw until
  raw=$(head -1 "$QUIET_FILE" 2>/dev/null | tr -d '\r')
  until=$(date -j -f "%Y-%m-%d %H:%M" "$raw" +%s 2>/dev/null)
  [ -z "$until" ] && until=$(printf '%s' "$raw" | tr -dc '0-9')
  [ -z "$until" ] && return 1
  [ "$(date +%s)" -lt "$until" ]
}
# hindsight 后台是否有待办/在跑（retain/reflect 的活）
# 2026-09-23 事故：夜间游戏本不可用期间 retain 掉云端计费 → 有活就必须把游戏本拉起来
hindsight_busy(){
  local pb
  pb=$(tail -c 4000 "$HOME/.hindsight/profiles/coding-agent.log" 2>/dev/null | grep -a "PENDING_BREAKDOWN" | tail -1)
  [ -z "$pb" ] && { echo 0; return; }
  if printf '%s' "$pb" | grep -qE 'claimable=[1-9]|assigned=[1-9]'; then echo 1; else echo 0; fi
}
# ★ 2026-09-26：档位判定改为读档位标记（三档文件都有 HINDSIGHT_ROUTE_TIER=day|night|mac）。
#   旧实现靠模型名 qwen3-4b-16k 判 night —— night 档改用游戏本 qwen3:8b 后必然误判，
#   会让 promote_to_day 永不生效、fallback_to_local 的「已在该档」判断失效。
is_day_route(){   grep -q '^HINDSIGHT_ROUTE_TIER=day'   "$ENV" 2>/dev/null; }
is_night_route(){ grep -q '^HINDSIGHT_ROUTE_TIER=night' "$ENV" 2>/dev/null; }
is_mac_route(){   grep -q '^HINDSIGHT_ROUTE_TIER=mac'   "$ENV" 2>/dev/null; }
# ★ 2026-09-29 先生令（游戏本离线时不许切到死端点 + 档位粘性）：
#   旧实现「窗口外 → 归一 day」不检查 day 端点死活：游戏本一关机就切到死端点，并在一拍内
#   「切 day → 停按需拉起的 Mac ollama → 显存被占 → 降级 mac」来回横跳（实测 2026-09-29 09:13）。
#   ⇒ 切 day 前必须探活游戏本 ollama，且要**连续** DAY_PROBE_STICKY 拍成功才放行（粘性）；
#     任何一次失败立刻清零成功计数（一次侥幸成功不足以回档）。
DAY_PROBE_URL="${DAY_PROBE_URL:-http://10.10.10.13:11434/api/version}"
DAY_PROBE_STICKY="${DAY_PROBE_STICKY:-2}"          # 连续成功 N 拍才允许「切回 day」
DAY_PROBE_WARN_FAILS="${DAY_PROBE_WARN_FAILS:-3}"  # 连续失败 N 拍 → 只提示一次（不刷屏）
DAY_PROBE_STATE="${DAY_PROBE_STATE:-$HOME/.dsh/laptop-day-probe.state}"    # "<连续成功> <连续失败>"
DAY_PROBE_WARN_MARK="${DAY_PROBE_WARN_MARK:-$HOME/.dsh/laptop-day-probe.warned}"
laptop_llm_up(){ curl -s -o /dev/null -m 3 "$DAY_PROBE_URL" 2>/dev/null; }
day_probe_read(){ local s ok fail; s=$(cat "$DAY_PROBE_STATE" 2>/dev/null)
  ok=${s%% *}; fail=${s##* }
  case "$ok"   in ''|*[!0-9]*) ok=0 ;;   esac
  case "$fail" in ''|*[!0-9]*) fail=0 ;; esac
  echo "$ok $fail"; }
day_probe_tick(){   # $1 = 本拍已知在线（1/0；空 = 自己探活）  返回 0 = 允许切 day
  local known="${1:-}" up=0 ok fail
  case "$known" in 1) up=1 ;; 0) up=0 ;; *) laptop_llm_up && up=1 ;; esac
  read -r ok fail <<<"$(day_probe_read)"
  if [ "$up" = "1" ]; then ok=$((ok+1)); fail=0; else ok=0; fail=$((fail+1)); fi
  printf '%s %s\n' "$ok" "$fail" > "$DAY_PROBE_STATE"
  if [ "$up" = "1" ] && [ "$ok" -ge "$DAY_PROBE_STICKY" ]; then rm -f "$DAY_PROBE_WARN_MARK"; return 0; fi
  return 1; }
route_tier_name(){ local t; t=$(grep -E '^HINDSIGHT_ROUTE_TIER=' "$ENV" 2>/dev/null | head -1 | cut -d= -f2); echo "${t:-未知}"; }
day_probe_warn_once(){   # 连续失败达阈值只提示一次（成功时由 day_probe_tick 清标记）
  local ok fail; read -r ok fail <<<"$(day_probe_read)"
  [ "$fail" -ge "$DAY_PROBE_WARN_FAILS" ] || return 0
  [ -f "$DAY_PROBE_WARN_MARK" ] && return 0
  : > "$DAY_PROBE_WARN_MARK"
  nlog warn "游戏本 11434 探活连续失败 ${fail} 拍" "不切回 day 档（保持 $(route_tier_name) 档，避免切到死端点后反复 kickstart）；游戏本恢复后自动回 day" --persona anna --cause "游戏本离线/ollama 未起"; }
# ★ 2026-09-26 先生令：游戏本显存不够/在玩游戏时，记忆处理**降级到本机 Mac 算力**，
#   不再落云端（旧行为是 log「走云端」→ 直接烧钱）。判据 = **外来显存水位**（总 − ollama 自身）+ 游戏旗标。
VRAM_FREE_LIMIT=2000   # MiB：非 ollama 的「外来」显存（已扣掉桌面基线 ~1200-1400）超过此值才视为游戏（★ 2026-10-01：1500→2000，防浏览器等桌面占用误判）
laptop_vram_used(){
  ssh_l 'nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits' | tr -d '\r' | head -1 | tr -dc '0-9'
}
# ★ 2026-10-01 先生令：判据必须看「是谁占的」。旧判据只看总显存 ⇒ 把游戏本 ollama 自己的模型
#   （qwen3:8b + 12k KV ≈ 6850MiB）误判成「游戏在跑」，11:32 因此误降级到 Mac（已核实当时无游戏进程）。
#   外来显存 = 总显存 − ollama/llama-server 自身占用（--query-compute-apps 逐进程取；取不到按 0 计）。
#   ⚠️ 本机实测：Windows nvidia-smi 逐进程显存全是 [N/A] ⇒ 不能按进程名扣。改用游戏本侧助手脚本
#   C:\Users\test_\ollama-vram-split.ps1：own = /api/ps 的 size_vram 之和；API 不通但 ollama/llama-server
#   进程在 ⇒ own = 总量 − 1200MiB 基线（即「卡住的自家 runner」而非游戏）。输出：总 自身 外来(MiB)
laptop_vram_split(){
  ssh_l 'powershell -NoProfile -ExecutionPolicy Bypass -File C:\Users\test_\ollama-vram-split.ps1' 2>/dev/null \
    | tr -d '\r' | tr -s ' ' | head -1
}
# ★ 2026-09-27 先生令 A（白天必须回归 Windows 自动调度）：强制安静不再无限期。
#   标记首行 = 到期 epoch（默认下一个 WIN_END 点，即 ${WIN_END}:00）；到点自动清除并交还风扇/GPU/路由。
#   旧格式（无戳）一律视为已过期 —— 绝不允许再出现「白天还是安静模式」。
quiet_force_expiry(){ head -1 "$QUIET_FORCE" 2>/dev/null | tr -dc '0-9'; }
quiet_force_active(){
  [ -f "$QUIET_FORCE" ] || return 1
  local e; e=$(quiet_force_expiry)
  case "$e" in ''|*[!0-9]*) return 1 ;; esac
  [ "$(date +%s)" -lt "$e" ]
}
quiet_force_default_until(){   # 下一个 WIN_END 点（本地时间）
  local t; t=$(date -v$((WIN_END))H -v0M -v0S +%s)
  [ "$t" -le "$(date +%s)" ] && t=$(date -v$((WIN_END))H -v0M -v0S -v+1d +%s)
  echo "$t"
}
quiet_force_sweep(){           # watch 每拍调用；幂等，无标记零开销
  [ -f "$QUIET_FORCE" ] || return 0
  quiet_force_active && return 0
  rm -f "$QUIET_FORCE"
  log "强制安静已到点（$(date '+%F %T')）→ 已清除标记：白天交还 Windows 自动调度"
  nlog info "白天已恢复 Windows 自动调度" "强制安静到点自动解除：风扇交还官方栈、GPU 解除限频、路由回 day 档" --persona anna --cause "quiet-on 默认只到 ${WIN_END}:00（本次已完成）"
  return 0
}
mac_local_ready(){
  # ★ 2026-10-06 先生令：Mac 本机算力已焊死 ⇒ 一律视为不可用，调用方走「停 daemon」的零推理路径
  if [ "$MAC_LOCAL_COMPUTE" != "1" ]; then
     log "Mac 本机算力已焊死（MAC_LOCAL_COMPUTE=0，先生令 2026-10-06）→ 视为不可用"
     return 1
  fi
  curl -s -o /dev/null -m 3 http://127.0.0.1:11434/api/version && return 0
  local dom="gui/$(id -u)/com.user.ollama.serve" i
  # 路径 1：launchd 作业（常态不常驻 ⇒ 需要时 enable + bootstrap + kickstart）
  if ! launchctl print "$dom" >/dev/null 2>&1; then
     launchctl enable "$dom" >/dev/null 2>&1
     launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.user.ollama.serve.plist" >/dev/null 2>&1
  fi
  launchctl kickstart -k "$dom" >/dev/null 2>&1
  for i in 1 2 3 4 5; do
    sleep 2
    curl -s -o /dev/null -m 3 http://127.0.0.1:11434/api/version       && { log "已就绪本机 Mac ollama（launchd 作业）"; : > "$HOME/.dsh/mac-ollama-ours"; return 0; }
  done
  # 路径 2：直接后台起。
  #   ★ 2026-09-27 实测：本 agent 上下文不在 Aqua 会话里，`launchctl bootstrap gui/501 <plist>`
  #   必定 `Bootstrap failed: 5: Input/output error`（连跑 /bin/echo 的测试 plist 也一样），
  #   所以「按需拉起 Mac ollama」只能靠直接 spawn（python3 start_new_session 脱离作业进程组，避免被回收）。
  if ! launchctl print "$dom" >/dev/null 2>&1; then
     if command -v python3 >/dev/null 2>&1; then
        python3 - "$HOME" <<'PYSPAWN' >>"$HOME/.dsh/logs/ollama-serve.log" 2>&1
import os, subprocess, sys
home = sys.argv[1]
subprocess.Popen([os.path.join(home, ".local/bin/ollama"), "serve"],
                 stdin=subprocess.DEVNULL, stdout=sys.stdout, stderr=sys.stderr,
                 start_new_session=True)
PYSPAWN
        pgrep -f "$HOME/.local/bin/ollama serve" | tail -1 > "$HOME/.dsh/mac-ollama.pid"
     else
        nohup "$HOME/.local/bin/ollama" serve >> "$HOME/.dsh/logs/ollama-serve.log" 2>&1 &
        echo $! > "$HOME/.dsh/mac-ollama.pid"
     fi
     log "launchd 拉不动（非 Aqua 会话）⇒ 已直接后台启动 Mac ollama（pid $(cat "$HOME/.dsh/mac-ollama.pid" 2>/dev/null)）"
  fi
  for i in 1 2 3 4 5; do
    sleep 2
    curl -s -o /dev/null -m 3 http://127.0.0.1:11434/api/version       && { log "已就绪本机 Mac ollama（直起进程）"; : > "$HOME/.dsh/mac-ollama-ours"; return 0; }
  done
  log "⚠️ 本机 Mac ollama 不可用（降级失败）"
  return 1
}
mac_local_stop_if_ours(){   # 用完归还：只停「我们按需拉起的」Mac ollama，绝不动先生自己起的
  [ -f "$HOME/.dsh/mac-ollama-ours" ] || return 0
  rm -f "$HOME/.dsh/mac-ollama-ours" "$HOME/.dsh/laptop-game-mac.notified"
  local dom="gui/$(id -u)/com.user.ollama.serve" pid i
  launchctl bootout "$dom" >/dev/null 2>&1
  launchctl disable "$dom" >/dev/null 2>&1
  if [ -f "$HOME/.dsh/mac-ollama.pid" ]; then
     pid=$(cat "$HOME/.dsh/mac-ollama.pid" 2>/dev/null)
     case "$pid" in
       ''|*[!0-9]*) ;;
       *) kill "$pid" 2>/dev/null
          for i in 1 2 3 4 5; do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
          kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null ;;
     esac
     rm -f "$HOME/.dsh/mac-ollama.pid"
  fi
  log "已停「按需拉起」的本机 Mac ollama（回到 Mac 不常驻的常态）"
  nlog info "本机 Mac ollama 已停（按需用完归还）" "游戏/降级结束且路由已离开 mac 档 → 停掉我们按需拉起的 Mac ollama" --persona anna
}
route_switch_ok(){   # 路由切换防抖 300s，避免游戏开关导致 daemon 反复 kickstart
  local now_ts last
  now_ts=$(date +%s); last=$(cat "$HOME/.dsh/.hindsight-last-route" 2>/dev/null || echo 0)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ $((now_ts - last)) -lt 300 ]; then log "档位切换防抖中（<300s）→ 跳过"; return 1; fi
  echo "$now_ts" > "$HOME/.dsh/.hindsight-last-route"; return 0
}
pause_daemon_no_local(){   # ★ 2026-10-06 先生令：焊死 Mac 本机算力后的降级动作——本机零推理、绝不落云端
  if [ ! -f "$HOME/.dsh/hindsight-daemon-paused" ]; then
     launchctl disable "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
     launchctl bootout  "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
     : > "$HOME/.dsh/hindsight-daemon-paused"
     log "降级（游戏/显存被占）但 Mac 本机算力已焊死（先生令）→ 已停 hindsight daemon：本机零推理、不落云端，记忆处理排队到游戏结束"
     nlog warn "降级：已停 hindsight daemon（本机零推理）" "先生玩游戏 / 游戏本显存被占；Mac 本机算力已按先生令焊死 ⇒ 记忆处理排队，退出游戏后自动恢复" --persona anna --cause "MAC_LOCAL_COMPUTE=0（2026-10-06 先生令：Mac 功耗问题源自本机算力被调用）" --advice "要恢复旧行为：LAPTOP_MAC_LOCAL=1 后跑 watch"
  fi
  return 0
}
fallback_to_local(){   # 降级：切 mac 档（纯本机 Mac qwen3-4b-16k；★ 2026-09-26 改：不再用 night 档，
  # ★ 2026-10-06 先生令：焊死 ⇒ 降级不再拉起 Mac 算力，改为暂停 daemon（本机零推理）
  if [ "$MAC_LOCAL_COMPUTE" != "1" ]; then
     log "降级请求本机 Mac 算力，但已按先生令焊死（MAC_LOCAL_COMPUTE=0）→ 改停 daemon"
     pause_daemon_no_local
     return 0
  fi
  is_mac_route && { log "已在本机 Mac 算力档，跳过切换"; return 0; }   # night 档已改成游戏本算力，
  mac_local_ready || return 1                                        # 拿它当「别碰游戏本」的档会反向抢显存）
  route_switch_ok || return 0
  apply_route mac
}
promote_to_day(){      # 恢复：游戏本空闲后切回白天档（游戏本 qwen3:8b）
  is_day_route && { log "已是白天档，跳过"; return 0; }
  # ★ 2026-09-29：游戏结束要回 day 档，但游戏本可能已被关机 ⇒ 先探活（粘性）
  day_probe_tick || { day_probe_warn_once; log "游戏本 11434 探活未通过 → 暂不切回 day 档（保持 $(route_tier_name) 档）"; return 0; }
  route_switch_ok || return 0
  apply_route day
}
laptop_nostart_set(){   # ★ 2026-09-26：Mac 判定「现在不要游戏本」时落标，
  : > "$HOME/.dsh/laptop-stop-requested" 2>/dev/null   # ★ 2026-09-30：本地标记，供 watch 区分「我们主动停机」与「意外挂了」
  ssh_l 'echo quiet > C:\Users\test_\ollama-nostart.flag' >/dev/null 2>&1; }  # 让游戏本侧显存守护不要自动拉起
laptop_nostart_clear(){ rm -f "$HOME/.dsh/laptop-stop-requested" 2>/dev/null
  ssh_l 'del C:\Users\test_\ollama-nostart.flag' >/dev/null 2>&1; }
# ★ 2026-09-26 先生令（night 档仍用游戏本，但要「大幅降噪」）：
#   实测 RTX 4070 Laptop 锁 900MHz：功耗 115W→54W、温度 78℃→69℃，风扇噪音大幅下降；
#   -pl（功耗墙）在本机不支持（"not supported in current scope"），锁频是唯一可用的硬件降噪手段。
#   锁频是「粘性」的（重启/重启 ollama 都不会自己解除），所以每一条「回白天 / 玩游戏 / 停机」路径都必须调
#   laptop_full_clocks；落标 ~/.dsh/laptop-gpu-capped 用于判断「当前可能被锁频」，避免每分钟白 ssh。
laptop_quiet_clocks(){ local cap; cap=$(cat "$GPU_CAP_FILE" 2>/dev/null || echo 900)
  case "$cap" in 900|780|660|560) ;; *) cap=900 ;; esac
  ssh_l "nvidia-smi -lgc 210,$cap" >/dev/null 2>&1 && { : > "$HOME/.dsh/laptop-gpu-capped"; echo "$cap" > "$GPU_CAP_FILE"; }
  # ★ 2026-09-27 先生令（FanSlider 全程接管 + 合理用 FanBoost）：风扇也走我们的 headless FanPolicy
  #   安静曲线（基于 FanSlider 自带 EC 代码编译）。脚本自带「任务未部署 ⇒ 记日志退出 3」保护，
  #   所以在守护进程落地前调用完全无害；失败不阻断锁频。
  "$HOME/.files/dsh/bin/laptop-fan.sh" quiet >/dev/null 2>&1 || true; }
laptop_full_clocks(){ ssh_l 'nvidia-smi -rgc' >/dev/null 2>&1
  rm -f "$HOME/.dsh/laptop-gpu-capped" "$GPU_CAP_FILE" "$HOME/.dsh/.gpu-cap-streak"
  # 解锁 GPU 的同时把风扇交还 EC/OEM 曲线（脚本内「无标记秒退」，热路径零 ssh）
  "$HOME/.files/dsh/bin/laptop-fan.sh" auto >/dev/null 2>&1 || true; }
# ★ 2026-10-11 先生令（白天也限频）：白天档的「默认上限」= DAY_CLOCK_CAP（默认 900MHz，同夜里安静档）。
#   幂等：cap 文件已是基线且标记在 ⇒ 零 ssh 秒退（watch 每分钟调用，避免白 ssh）；
#   温度限频阶梯仍可在此基础上继续往下压（见 laptop_temp_cap_tick 的 CAP_LADDER_EFF）。
laptop_day_clocks(){
  if [ "$DAY_CLOCK_CAP" = "0" ]; then   # 令已关闭 ⇒ 保持老行为：白天满速（仅在确有锁频标记时才去解锁）
    { [ -f "$HOME/.dsh/laptop-gpu-capped" ] || [ -f "$GPU_CAP_FILE" ]; } && laptop_full_clocks
    return 0
  fi
  local cur; cur=$(cat "$GPU_CAP_FILE" 2>/dev/null || true)
  [ "$cur" = "$DAY_CLOCK_CAP" ] && [ -f "$HOME/.dsh/laptop-gpu-capped" ] && return 0
  ssh_l "nvidia-smi -lgc 210,$DAY_CLOCK_CAP" >/dev/null 2>&1 || return 1
  : > "$HOME/.dsh/laptop-gpu-capped"; echo "$DAY_CLOCK_CAP" > "$GPU_CAP_FILE"
  log "白天限频：已设游戏本 GPU 上限 ${DAY_CLOCK_CAP}MHz（先生 2026-10-11 令：白天也限频；LAPTOP_DAY_CAP=0 可关）"
  # 白天风扇仍交还 EC（安静曲线只在安静窗口内接管）
  "$HOME/.files/dsh/bin/laptop-fan.sh" auto >/dev/null 2>&1 || true
  return 0; }
# ★ 2026-09-27 先生令：风扇策略按安静窗口驱动（窗口内我们接管走安静曲线；窗口外/游戏时交还 EC 自动）。
#   两个入口都幂等：quiet 已接管时只做一次 tasklist 检查；auto 无本地标记时零 ssh 秒退。
fan_quiet_ensure(){ "$HOME/.files/dsh/bin/laptop-fan.sh" quiet >/dev/null 2>&1 || true; }
fan_auto_ensure(){ "$HOME/.files/dsh/bin/laptop-fan.sh" auto >/dev/null 2>&1 || true; }
# ---------- 温度驱动算力降档（先生 2026-09-27 令） ----------
#   规则：GPU ≥ CAP_TRIGGER_TEMP 连续 CAP_AFTER_SECS ⇒ 降一档（900/780/660/560，每再连续 30 分钟再降）；
#         温度掉到触发线以下 ⇒ 「连续」计时清零；温度 ≤ CAP_RELEASE_TEMP 连续 CAP_RELEASE_TICKS 拍 ⇒ 升回
#         （安静窗口内只升回安静档默认 900MHz，绝不夜里完全放开；窗口外才 -rgc 解锁）。
laptop_now(){ [ -n "${LAPTOP_FAKE_NOW:-}" ] && { echo "$LAPTOP_FAKE_NOW"; return 0; }; date +%s; }
laptop_temp_cap_active(){ [ -f "$CAP_MARK" ]; }
cap_state_get(){ [ -f "$CAP_STATE" ] || return 0
  awk -F= -v k="$1" '$1==k{sub(/^[^=]*=/,"",$0); print; exit}' "$CAP_STATE" 2>/dev/null; }
cap_state_set(){ local tmp; tmp=$(mktemp); local k line keys=" " kv
  for kv in "$@"; do keys="$keys${kv%%=*} "; done
  if [ -f "$CAP_STATE" ]; then
    while IFS= read -r line; do k="${line%%=*}"
      case "$keys" in *" $k "*) continue;; esac
      [ -n "$line" ] && echo "$line" >> "$tmp"
    done < "$CAP_STATE"
  fi
  for kv in "$@"; do echo "$kv" >> "$tmp"; done
  mv "$tmp" "$CAP_STATE"; }
cap_ladder_mhz(){   # ★ 2026-10-11：白天基线常驻时用 CAP_LADDER_EFF（自动跳过与基线同档的无效档）
  local i=0 m last=""; for m in ${CAP_LADDER_EFF-$CAP_LADDER}; do i=$((i+1)); [ "$i" = "$1" ] && { echo "$m"; return 0; }; last="$m"; done
  echo "${last:-560}"; }
cap_apply(){   # $1 = MHz；0 = 解除（窗口外才允许）
  local mhz="$1"
  if [ "$mhz" = "0" ]; then laptop_full_clocks; rm -f "$CAP_MARK"; return 0; fi
  ssh_l "nvidia-smi -lgc 210,$mhz" >/dev/null 2>&1 || return 1
  : > "$HOME/.dsh/laptop-gpu-capped"; echo "$mhz" > "$GPU_CAP_FILE"; echo "$mhz" > "$CAP_MARK"
  return 0; }

laptop_temp_cap_tick(){   # $1 = 游戏本在线(0/1)  $2 = 先生游戏(0/1)  $3 = 白天档(0/1)
  local up="${1:-0}" gaming="${2:-0}" day_tier="${3:-0}" now tmp hot step cool ss held sheld mhz nstep recool recstep
  local recap_mhz recap_at quiet_again fast fastheld precool _m
  # ★ 2026-10-11 先生令（白天也限频）：白天基线上限已常驻 ⇒ 阶梯只保留比基线更低的档
  #   （否则「降一档到 900MHz」等于没降，还会播报一条 900→900 的假降频）
  if [ "$day_tier" = "1" ] && [ "$DAY_CLOCK_CAP" != "0" ]; then
     CAP_LADDER_EFF=""
     for _m in $CAP_LADDER; do [ "$_m" -lt "$DAY_CLOCK_CAP" ] && CAP_LADDER_EFF="$CAP_LADDER_EFF $_m"; done
  else
     CAP_LADDER_EFF="$CAP_LADDER"
  fi
  [ "${LAPTOP_TEMP_CAP_ENABLE:-1}" = "1" ] || return 0
  [ "$up" = "1" ] || return 0
  if [ "$gaming" = "1" ]; then   # 先生游戏：绝不限频，且清掉我们的限频（含白天基线上限）
     if laptop_temp_cap_active || [ -f "$HOME/.dsh/laptop-gpu-capped" ]; then
        log "先生游戏模式 ⇒ 解除限频（游戏优先，恢复满速）"
        cap_apply 0
     fi
     rm -f "$CAP_STATE"; return 0
  fi
  tmp=$(ssh_l 'nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits' | tr -d ' \r')
  case "${tmp:-x}" in ''|*[!0-9]*) return 0 ;; esac
  now=$(laptop_now)
  hot=$(cap_state_get hot_since); step=$(cap_state_get step); cool=$(cap_state_get cool_ticks); ss=$(cap_state_get step_since)
  recool=$(cap_state_get recool_until); recstep=$(cap_state_get recool_step)
  recap_mhz=$(cap_state_get recool_notify_mhz); recap_at=$(cap_state_get recool_notify_at)
  fast=$(cap_state_get fast_since)   # ★ 白天快速档：连续 ≥CAP_FAST_TEMP 的起点
  case "${recap_at:-x}" in ''|*[!0-9]*) recap_at="" ;; esac   # 上次「窗口内回档」播报的档位/时间
  case "${recstep:-x}" in ''|*[!0-4]*) recstep=0 ;; esac
  case "${recool:-x}" in ''|*[!0-9]*) recool="" ;; esac
  [ -n "$recool" ] && [ "$recool" -le "$now" ] && recool=""   # 观察窗已过 ⇒ 回到常规则（重新连续 30 分钟）
  case "${step:-x}" in ''|*[!0-4]*) step=0 ;; esac
  case "${cool:-x}" in ''|*[!0-9]*) cool=0 ;; esac
  if [ "$tmp" -ge "$CAP_TRIGGER_TEMP" ]; then
     cool=0
     if [ -z "${hot:-}" ]; then hot=$now; ss=$now; fi   # 连续性重新开始 ⇒ 档次计时也从头算（先生令：连续 30 分钟）
     held=$(( now - hot ))
     # ★ 白天快速档计时（先生 2026-09-28）：只在 step=0 的白天连续 ≥CAP_FAST_TEMP 时累计，否则清零
     fastheld=0
     if [ "$step" = "0" ] && [ "$day_tier" = "1" ] && [ "$tmp" -ge "$CAP_FAST_TEMP" ]; then
        [ -z "${fast:-}" ] && fast=$now
        fastheld=$(( now - fast ))
     else
        fast=""
     fi
     if [ "$step" = "0" ]; then
        # ★ 冷却观察窗（先生 2026-09-27 批准）：刚解除限频后 CAP_RECOOL_SECS 内若又升到触发线
        #   ⇒ 立刻回到刚解锁的档次，不必重新等满 CAP_AFTER_SECS（避免满速/限频来回摆）
        if [ -n "$recool" ] && [ "$recstep" -ge 1 ]; then
           mhz=$(cap_ladder_mhz "$recstep")
           if cap_apply "$mhz"; then
              step=$recstep; ss=$now; recool=""
              # 先生 2026-09-27「反复横跳」⇒ 同一档位在观察窗内的重复回档只记日志、不再重复播报
              quiet_again=0
              if [ "${recap_mhz:-}" = "$mhz" ] && [ -n "${recap_at:-}" ] \
                 && [ $(( now - recap_at )) -lt "$CAP_RECOOL_SECS" ]; then quiet_again=1; fi
              if [ "$quiet_again" = "1" ]; then
                 log "温度限频：冷却观察窗内又升到 ${tmp}℃ ≥${CAP_TRIGGER_TEMP}℃ ⇒ 直接回到 ${mhz}MHz（与上一轮同档，${CAP_RECOOL_SECS}s 内不重复播报、只记日志）"
              else
                 recap_mhz=$mhz; recap_at=$now
                 log "温度限频：冷却观察窗内又升到 ${tmp}℃ ≥${CAP_TRIGGER_TEMP}℃ ⇒ 直接回到 ${mhz}MHz（不再等 ${CAP_AFTER_SECS}s）"
                 nlog info "冷却观察窗内再次升温 → 已恢复限频 ${mhz}MHz" "解锁后 ${CAP_RECOOL_SECS}s 观察窗内 GPU 又升到 ${tmp}℃，直接回到刚解锁的档次" \
                    --persona anna --points "上限 ${mhz}MHz；观察窗 ${CAP_RECOOL_SECS}s（先生 2026-09-27 批准，600→1200s）" \
                    --cause "解锁后本地推理立刻满速发热，温度很快回升" \
                    --advice "同一档在观察窗内重复回档只记日志、不重复播报；且观察窗内保持本档不再解锁（先生 2026-09-29 批准），到期才重新试探满速"
              fi
           fi
        fi
        # ★ 白天快速档（先生 2026-09-28 批准）：白天环境温度高，≥CAP_FAST_TEMP 连续 CAP_FAST_AFTER_SECS 就降一档
        if [ "$step" = "0" ] && [ "$day_tier" = "1" ] && [ "$fastheld" -ge "$CAP_FAST_AFTER_SECS" ]; then
           mhz=$(cap_ladder_mhz 1)
           if cap_apply "$mhz"; then
              step=1; ss=$now; fast=""
              log "温度限频（白天快速档）：GPU ${tmp}℃ ≥${CAP_FAST_TEMP}℃ 已连续 ${fastheld}s（≥${CAP_FAST_AFTER_SECS}s）⇒ 降算力：上限 ${mhz}MHz"
              nlog warn "白天高温 → 快速降频 ${mhz}MHz" "白天机箱环境温度高：GPU ${tmp}℃ ≥${CAP_FAST_TEMP}℃ 连续 ${fastheld}s ⇒ 不等 ${CAP_AFTER_SECS}s 直接降一档（先生 2026-09-28 批准）" \
                 --persona anna --points "上限 900→${mhz}MHz（白天快速档：≥${CAP_FAST_TEMP}℃ 连续 ${CAP_FAST_AFTER_SECS}s；夜里仍 30 分钟）；恢复仍按 ≤${CAP_RELEASE_TEMP}℃ 连续 ${CAP_RELEASE_TICKS} 拍" \
                 --cause "白天环境温度高，官方 EC 表在满载下压不住（实测 79℃/137.6W/2640MHz/93%）" \
                 --advice "吞吐降约 28%，换温度与噪音下降；降温后按原规则回升"
           fi
        fi
        if [ "$step" = "0" ] && [ "$held" -ge "$CAP_AFTER_SECS" ]; then
           mhz=$(cap_ladder_mhz 1)
           if cap_apply "$mhz"; then
              step=1; ss=$now
              log "温度限频：GPU ${tmp}℃ ≥${CAP_TRIGGER_TEMP}℃ 已连续 ${held}s（≥${CAP_AFTER_SECS}s）⇒ 降算力：上限 ${mhz}MHz"
              nlog warn "GPU 持续高温 → 已限频 ${mhz}MHz" "GPU ${tmp}℃ 已连续 ${held}s 不低于 ${CAP_TRIGGER_TEMP}℃，按先生令降算力" \
                 --persona anna --points "上限 900→${mhz}MHz（阶梯 900/780/660/560，每再连续 ${CAP_AFTER_SECS}s 再降一档）；降到 ≤${CAP_RELEASE_TEMP}℃ 才恢复" \
                 --cause "持续高负载（本地推理打满这块 8GB GPU），温度长时间压不下来" \
                 --advice "推理速度会略降（900MHz 实测 115W→54W、约 -28% 吞吐），换来温度和噪音下降"
           fi
        fi
     else
        sheld=$(( now - ${ss:-$now} ))
        if [ "$step" -lt 4 ] && [ "$sheld" -ge "$CAP_AFTER_SECS" ]; then
           nstep=$((step+1)); mhz=$(cap_ladder_mhz "$nstep")
           if cap_apply "$mhz"; then
              step=$nstep; ss=$now
              log "温度限频：仍在 ${tmp}℃ ≥${CAP_TRIGGER_TEMP}℃ 又连续 ${sheld}s ⇒ 再降一档：上限 ${mhz}MHz"
              nlog warn "GPU 仍持续高温 → 再降一档 ${mhz}MHz" "GPU ${tmp}℃ 连续 ${sheld}s 未低于 ${CAP_TRIGGER_TEMP}℃，算力上限降一档" \
                 --persona anna --points "新上限 ${mhz}MHz（阶梯 900/780/660/560）" --cause "降一档仍压不住温度" \
                 --advice "若到最低档仍 ≥${CAP_TRIGGER_TEMP}℃，建议减小 hindsight 并发或把部分任务挪到本机 Mac"
           fi
        fi
     fi
  else
     hot=""; fast=""
     if [ "$tmp" -le "$CAP_RELEASE_TEMP" ]; then
        cool=$(( cool + 1 ))
        if [ "$step" -gt 0 ] && [ "$cool" -ge "$CAP_RELEASE_TICKS" ]; then
           nstep=$(( step - 1 )); precool=$cool; cool=0; ss=$now
           if [ "$nstep" = "0" ]; then
              # ★ 回档后冷却观察窗（先生 2026-09-29「可以」批准）：同一档回档后 CAP_RECOOL_SECS 内**不再解锁**，
              #   直接保持当前档（900MHz），窗口到期才允许重新试探满速。
              #   动机（2026-09-29 夜间实测）：解锁后满载 60s 即冲到 83–84℃，而「≤75℃ 连续 2 拍」比观察窗更早
              #   生效 ⇒ 每约 2 分钟一轮「解锁↔回档」横跳，解锁试探无收益。回档时间戳复用 recool_notify_at，无需新状态键。
              if [ -n "${recap_at:-}" ] && [ $(( now - recap_at )) -lt "$CAP_RECOOL_SECS" ] \
                 && ! in_window && ! quiet_force_active; then
                 cool=$precool   # 保留冷却计数：只有刚跨过门槛那一拍记一次日志，避免每拍刷屏
                 [ "$precool" -eq "$CAP_RELEASE_TICKS" ] && log "温度限频：距上次回档仅 $(( now - recap_at ))s（< ${CAP_RECOOL_SECS}s 冷却观察窗）⇒ 保持 900MHz 不解锁（窗口到期后再试探满速）"
              elif in_window || quiet_force_active; then
                 if cap_apply 900; then step=1
                    log "温度限频：已降到 ${tmp}℃ ≤${CAP_RELEASE_TEMP}℃，但仍在安静窗口 ⇒ 只回到安静档上限 900MHz（夜里不完全放开）"
                 fi
              else
                 # ★ 2026-10-11 先生令（白天也限频）：白天「解除限频」= 回到白天基线上限，绝不 -rgc 满速
                 if [ "$DAY_CLOCK_CAP" != "0" ]; then
                    rm -f "$CAP_MARK"
                    if laptop_day_clocks; then
                       recstep=$step; step=0
                       recool=$(( now + CAP_RECOOL_SECS ))
                       log "温度限频：已降到 ${tmp}℃ ≤${CAP_RELEASE_TEMP}℃ 连续 ${CAP_RELEASE_TICKS} 拍 ⇒ 回到白天基线上限 ${DAY_CLOCK_CAP}MHz（先生 2026-10-11 令：白天也限频）"
                       nlog info "✅ GPU 已转凉 → 回到白天基线 ${DAY_CLOCK_CAP}MHz" "GPU ${tmp}℃ ≤${CAP_RELEASE_TEMP}℃（连续 ${CAP_RELEASE_TICKS} 拍）：白天基线上限 ${DAY_CLOCK_CAP}MHz 已恢复（先生 2026-10-11 令：白天也限频，不再回到满速）" \
                          --persona anna --points "白天常驻上限 ${DAY_CLOCK_CAP}MHz；温度限频解除后仍受该基线约束；开 ${CAP_RECOOL_SECS}s 冷却观察窗：窗口内若再升到 ≥${CAP_TRIGGER_TEMP}℃ 直接回到 ${recstep} 档（不必再等 ${CAP_AFTER_SECS}s）" \
                          --advice "只有先生游戏时才完全放开满速；要改基线：LAPTOP_DAY_CAP=<0|900|780|660|560> 跑 watch（0 = 回到老的白天满速）"
                    fi
                 elif cap_apply 0; then
                    recstep=$step; step=0
                    recool=$(( now + CAP_RECOOL_SECS ))   # ★ 开冷却观察窗：窗口内再升温就直接回到这一档
                    log "温度限频：已降到 ${tmp}℃ ≤${CAP_RELEASE_TEMP}℃ 连续 ${CAP_RELEASE_TICKS} 拍 ⇒ 解除限频（GPU 恢复满速）"
                    nlog info "✅ GPU 已转凉 → 解除限频" "GPU ${tmp}℃ ≤${CAP_RELEASE_TEMP}℃（连续 ${CAP_RELEASE_TICKS} 拍），已 nvidia-smi -rgc 恢复满速" \
                       --persona anna --points "温度限频解除，风扇仍按当前档位（窗口外交还 EC / 窗口内安静曲线）；开 ${CAP_RECOOL_SECS}s 冷却观察窗：窗口内若再升到 ≥${CAP_TRIGGER_TEMP}℃ 直接回到 ${recstep} 档（不必再等 ${CAP_AFTER_SECS}s）" \
                       --advice "开 ${CAP_RECOOL_SECS}s 冷却观察窗：窗口内若再升到 ≥${CAP_TRIGGER_TEMP}℃ 直接回到 ${recstep} 档；窗口内不再解锁（先生 2026-09-29 批准），到期后才重新试探满速"
                 fi
              fi
           else
              mhz=$(cap_ladder_mhz "$nstep")
              if cap_apply "$mhz"; then
                 step=$nstep
                 log "温度限频：已降到 ${tmp}℃ ≤${CAP_RELEASE_TEMP}℃ ⇒ 升算力：上限 ${mhz}MHz"
                 nlog info "GPU 转凉 → 升算力 ${mhz}MHz" "GPU ${tmp}℃ ≤${CAP_RELEASE_TEMP}℃ 连续 ${CAP_RELEASE_TICKS} 拍，上限升回 ${mhz}MHz" \
                    --persona anna --points "阶梯 560→660→780→900，完全回到 900 后按温度再决定是否解锁"
              fi
           fi
        fi
     else
        cool=0
     fi
  fi
  cap_state_set "hot_since=${hot:-}" "step=$step" "cool_ticks=$cool" "step_since=${ss:-}" "last_temp=$tmp" "fast_since=${fast:-}" "recool_until=${recool:-}" "recool_step=$recstep" "recool_notify_mhz=${recap_mhz:-}" "recool_notify_at=${recap_at:-}"
}
# ★ 限频粘性看门狗（2026-09-27 实测发现）：官方控制中心/显卡驱动事件会**静默撤销** -lgc，
#   标记文件仍在 ⇒ route.sh 以为已限频、实际 SM 跑在 2250MHz/93W/86℃（等于降噪失效）。
#   仅在载态（util ≥ 30%）探测，避免静息时钟偏低导致误判；补锁幂等，代价 = 每分钟一次 ssh。
laptop_clock_watchdog(){
  [ -f "$HOME/.dsh/laptop-gpu-capped" ] || return 0
  [ "${1:-0}" = "1" ] || return 0
  local q sm util temp cap st stf="$HOME/.dsh/.gpu-cap-streak"
  cap=$(cat "$GPU_CAP_FILE" 2>/dev/null || echo 900)
  case "$cap" in 900|780|660|560) ;; *) cap=900 ;; esac
  q=$(ssh_l 'nvidia-smi --query-gpu=clocks.sm,utilization.gpu,temperature.gpu --format=csv,noheader,nounits' | tr -d ' \r')
  sm=${q%%,*}; rest=${q#*,}; util=${rest%%,*}; temp=${rest##*,}
  case "${sm:-x}" in ''|*[!0-9]*) return 0 ;; esac
  case "${util:-x}" in ''|*[!0-9]*) return 0 ;; esac
  case "${temp:-x}" in ''|*[!0-9]*) temp="" ;; esac
  if [ "$util" -ge 30 ] && [ "$sm" -gt $((cap + 100)) ]; then
     ssh_l "nvidia-smi -lgc 210,$cap" >/dev/null 2>&1 \
        && { log "限频看门狗：SM ${sm}MHz（util ${util}%）⇒ 外部已撤销锁频，补锁 ${cap}MHz"; \
             nlog warn "GPU 限频被外部撤销 → 已补锁 ${cap}MHz" "实测 SM ${sm}MHz / util ${util}%（应 ≤${cap}MHz），已重新锁频降噪" --persona anna --cause "官方控制中心/显卡驱动事件会静默撤销 nvidia-smi -lgc" --advice "若频繁出现可考虑在 Windows 侧禁用相关服务（需先生确认）"; }
  fi
  # ★ 2026-09-27 先生令（限频门槛）：「限频是在温度连续跑超过30分钟后在执行降频，降温门槛为温度小于等于75摄氏度」
  #   ⇒ 本看门狗只保留「补锁 + 风扇自愈」职责；**升/降档的唯一权威是 laptop_temp_cap_tick()**
  #     （连续 ≥CAP_TRIGGER_TEMP 达 CAP_AFTER_SECS 才降一档；≤CAP_RELEASE_TEMP 连续 2 拍才升回/解锁）。
  #   原来的「≥76℃ 连续 3 分钟降一档 / ≤70℃ 连续 5 分钟升回」已按先生令废止（降频太快、恢复线太低）。
  # ★ 风扇策略自愈（2026-09-27）：仍在安静档标记下但 FanPolicy 守护进程不在了 ⇒ 最多每 10 分钟重拉一次
  if [ -f "$HOME/.dsh/laptop-fan-quiet" ]; then
     local fnow flast; fnow=$(date +%s); flast=$(cat "$HOME/.dsh/.fan-policy-heal" 2>/dev/null || echo 0)
     if [ $((fnow - flast)) -ge 600 ]; then
        : > "$HOME/.dsh/.fan-policy-heal"
        if ! "$HOME/.files/dsh/bin/laptop-fan.sh" status 2>/dev/null | grep -q 'FanPolicy.exe: 运行中'; then
           "$HOME/.files/dsh/bin/laptop-fan.sh" quiet >/dev/null 2>&1 \
              && { log "风扇策略自愈：守护进程不在 ⇒ 已重新请求安静曲线"; \
                   nlog warn "风扇安静策略守护掉线 → 已自愈重拉" "FanPolicy 守护进程不在（安静曲线失效），已重新请求 quiet 曲线" --persona anna --cause "FanPolicy.exe 被结束或未随开机启动"; } \
              || { log "风扇策略自愈失败：laptop-fan.sh quiet 未成功（详见 ~/.dsh/laptop-fan.log）"; \
                   nlog alert "风扇安静策略自愈失败" "FanPolicy 守护不在且重拉失败 → 游戏本可能按默认曲线狂转（夜间噪音）" --persona anna --points "laptop-fan.sh quiet 返回非 0；详见 ~/.dsh/laptop-fan.log" --advice "检查任务部署：laptop-fan.sh status"; }
        fi
     fi
  fi
}
pool_clear_if_new_error(){   # ★ 2026-09-26：本地 ollama 被停/重启后 daemon 连接池陈旧（空错误
  local log="$PROF/coding-agent.log" ts last now_ts last_kick ctx cas wts wsec age defer  #   "Ollama connection error after 2 attempts:"）→ 会掉到其他本地成员；
  ts=$(tail -n 400 "$log" 2>/dev/null | grep "Ollama connection error" | tail -1 | awk '{print $1" "$2}')   # 清一次池就能恢复。
  [ -n "$ts" ] || return 0
  # ★ 2026-09-27 修复（400 事故）：主成员 HTTP 错误（如本地 12288 上下文超限 400）会级联出
  #   「兜底成员连接失败」，那不是连接池陈旧；每 5 分钟清池既治不了 400 还打断在跑任务。
  #   ⇒ 仅当该 connection error 的紧邻上文（前 5 行）**没有** LLM member failed / Ollama HTTP error 时才清池。
  ctx=$(tail -n 400 "$log" 2>/dev/null | grep -n "Ollama connection error" | tail -1 | cut -d: -f1)
  if [ -n "$ctx" ] && [ "$ctx" -gt 1 ]; then
     cas=$(tail -n 400 "$log" 2>/dev/null | sed -n "$(( ctx > 6 ? ctx - 5 : 1 )),$(( ctx - 1 ))p" | grep -cE "LLM member [0-9]+ .*failed|Ollama HTTP error")
     if [ "${cas:-0}" -gt 0 ]; then
        [ "$ts" = "$(cat "$HOME/.dsh/.hindsight-last-ollama-error" 2>/dev/null)" ] || {
           echo "$ts" > "$HOME/.dsh/.hindsight-last-ollama-error"
           log "连接错误（${ts}）是 HTTP 错误的级联 ⇒ 不清池（避免打断在跑任务）"
        }
        return 0
     fi
  fi
  # ★ 2026-10-11 先生令（B2：清池不得提前掐死在跑任务）：连接错误本身 daemon 能自愈
  #   （日志里 attempt 1/2 之后会自行重试），而清池＝kickstart -k 会掐死在跑 retain。
  #   2026-10-11 实测：当日 6 次清池 / 76 次连接错误；13:42:38 那次清池掐断 13:41:34 起跑的
  #   op=1c199bd2，13:48:09 poller 记「moved 1 tasks to 'failed' (exceeded 3 recovery attempts)」
  #   ⇒ 整批 retain 的 GPU 时间白烧。旧判据只看「有连接错误 + 近 180s WORKER_STATS 含计数」，
  #   而该计数正则匹配不到真实格式（实测行：`[WORKER_STATS] worker=… slots=1/10 | reserved:
  #   [consolidation=0/2(avail=2)] | shared=1/8(avail=7) | global: pending=3`）⇒ 延后基本不生效。
  #   ⇒ 新判据：须**同时**满足，并连续 POOL_CLEAR_STUCK_TICKS(默认 2) 拍确认才清池：
  #     (0) 总开关 POOL_CLEAR_AUTO=0/off ⇒ 彻底关闭自动清池（只记日志），交 daemon 自愈。
  #     (1) 错误距今 ≥ POOL_CLEAR_STUCK_SECS（默认 180s），留足 daemon 二次重试窗口。
  #     (2) 错误之后 daemon 无推进：没有更新的 WORKER_TASK、没有 moved→completed/failed。
  #     (3) 当前**无任务占用**：最后一条 WORKER_STATS（≤180s）须 `slots=0/` 且无 consolidation/retain 计数。
  #         —— 只要有槽被占（哪怕那槽是卡住的调用），一律不清池，交给 daemon 自身超时。
  #   任一不满足 ⇒ 清零计数、按 ts 只记一次日志、返回；绝不 kickstart。
  local stuck_file="$HOME/.dsh/.hindsight-pool-clear-stuck" ts_sec now_s err_age
  local last_act act_sec stuck_ts stuck_n busy alive last_stats
  local stuck_secs="${POOL_CLEAR_STUCK_SECS:-180}" stuck_ticks="${POOL_CLEAR_STUCK_TICKS:-2}"
  case "${POOL_CLEAR_AUTO:-stuck}" in
     0|off|no|none|disable|disabled) log "自动清池已关闭（POOL_CLEAR_AUTO=${POOL_CLEAR_AUTO}）⇒ 连接错误交 daemon 自愈"; return 0 ;;
  esac
  case "$stuck_secs" in ''|*[!0-9]*) stuck_secs=180 ;; esac
  case "$stuck_ticks" in ''|*[!0-9]*) stuck_ticks=2 ;; esac
  ts_sec=$(date -j -f "%Y-%m-%d %H:%M:%S" "${ts%%,*}" +%s 2>/dev/null || echo 0)
  case "$ts_sec" in ''|*[!0-9]*) ts_sec=0 ;; esac
  [ "$ts_sec" -gt 0 ] || { log "连接错误（${ts}）时间戳不可解析 ⇒ 不清池"; return 0; }
  now_s=$(date +%s); err_age=$(( now_s - ts_sec ))
  [ "$err_age" -ge "$stuck_secs" ] || return 0   # (1) 太新：给 daemon 自愈机会（不记日志、不计数）
  alive=0
  last_act=$(tail -n 400 "$log" 2>/dev/null | grep -E '\[WORKER_TASK\]|moved [0-9]+ tasks? to' | tail -1 | awk '{print $1" "$2}')
  act_sec=0
  [ -n "$last_act" ] && act_sec=$(date -j -f "%Y-%m-%d %H:%M:%S" "${last_act%%,*}" +%s 2>/dev/null || echo 0)
  case "$act_sec" in ''|*[!0-9]*) act_sec=0 ;; esac
  [ "$act_sec" -gt "$ts_sec" ] && alive=1        # (2) 错误之后还在派活/收尾 ⇒ 没卡死
  busy=0
  wts=$(grep '\[WORKER_STATS\]' "$log" 2>/dev/null | tail -1 | awk '{print $1" "$2}')
  if [ -n "$wts" ]; then
     wsec=$(date -j -f "%Y-%m-%d %H:%M:%S" "${wts%%,*}" +%s 2>/dev/null || echo 0)
     case "$wsec" in ''|*[!0-9]*) wsec=0 ;; esac
     age=$(( now_s - wsec ))
     last_stats=$(grep '\[WORKER_STATS\]' "$log" 2>/dev/null | tail -1)
     if [ "$wsec" -gt 0 ] && [ "$age" -ge 0 ] && [ "$age" -le 180 ]; then
        case "$last_stats" in
           *"slots=0/"*) : ;;                              # 无槽占用 = 空闲
           *"slots="*) busy=1 ;;                           # 有槽被占（含卡住的调用）⇒ 不清池
        esac
        printf '%s' "$last_stats" | grep -qE '(consolidation|retain)=[1-9]' && busy=1
     fi
  fi
  if [ "$busy" = "1" ] || [ "$alive" = "1" ]; then   # (2)(3) 不满足 ⇒ 不清池
     : > "$stuck_file" 2>/dev/null
     [ "$ts" = "$(cat "$HOME/.dsh/.hindsight-last-ollama-error" 2>/dev/null)" ] || {
        echo "$ts" > "$HOME/.dsh/.hindsight-last-ollama-error"
        log "连接错误（${ts}）不满足卡死判据（busy=$busy alive=$alive 最后活动 ${last_act:-无}）⇒ 不清池（交 daemon 自愈重试）"
     }
     return 0
  fi
  stuck_ts=$(cut -d'|' -f1 "$stuck_file" 2>/dev/null); stuck_n=$(cut -d'|' -f2 "$stuck_file" 2>/dev/null)
  case "$stuck_n" in ''|*[!0-9]*) stuck_n=0 ;; esac
  [ "$stuck_ts" = "$ts" ] || stuck_n=0
  stuck_n=$(( stuck_n + 1 )); printf '%s|%s\n' "$ts" "$stuck_n" > "$stuck_file"
  if [ "$stuck_n" -lt "$stuck_ticks" ]; then
     log "疑似卡死（$ts 的 ollama 空错误距今 ${err_age}s、错误后 daemon 无推进且无槽占用）⇒ 第 $stuck_n/$stuck_ticks 拍确认中，暂不清池"
     return 0
  fi
  nc -z -w 3 127.0.0.1 9077 2>/dev/null || return 0
  last_kick=$(cat "$HOME/.dsh/.hindsight-last-kick" 2>/dev/null || echo 0)
  case "$last_kick" in ''|*[!0-9]*) last_kick=0 ;; esac
  [ $((now_s - last_kick)) -ge 300 ] || return 0
  echo "$ts" > "$HOME/.dsh/.hindsight-last-ollama-error"; echo "$now_s" > "$HOME/.dsh/.hindsight-last-kick"
  : > "$stuck_file"
  launchctl kickstart -k "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1 \
    && { log "确认卡死（$ts 的 ollama 空错误距今 ${err_age}s、错误后无推进且无槽占用、$stuck_ticks 拍确认）→ 已清池重启 daemon"; \
         nlog warn "已清 hindsight daemon 连接池（确认卡死）" "连接错误 $ts 后 daemon 连续 $stuck_ticks 拍无推进且无槽占用 ⇒ kickstart 清池" --persona anna --cause "本地 ollama 连接池陈旧且 daemon 未自愈" --advice "若频繁出现请查游戏本 ollama 服务日志"; }

}
apply_route(){
  local src="$ROUTE/coding-agent.env.$1"; [ -f "$src" ] || { log "❌ 缺少 $src"; return 1; }
  local prev; prev=$(grep -E '^HINDSIGHT_ROUTE_TIER=' "$ENV" 2>/dev/null | head -1 | cut -d= -f2)
  cp -p "$src" "$ENV" && chmod 600 "$ENV" || { log "❌ 写 env 失败"; return 1; }
  launchctl kickstart -k "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
  local info; info="$(grep -E '^HINDSIGHT_API_LLM_MODEL=' "$ENV" | cut -d= -f2) @ $(grep -E '^HINDSIGHT_API_LLM_BASE_URL=' "$ENV" | cut -d= -f2)"
  log "已切 $1 路由：$info"
  [ "$prev" = "$1" ] || nlog info "Hindsight 路由已切 $1 档" "${info}（daemon 已重启清池）" --persona anna --cause "档位归一：${prev:-未知} → $1"
}
cool_down(){   # ★ 2026-09-26 先生令：night 档改用游戏本（不再停机），改为「GPU 限频降噪 + 低并发」
  laptop_nostart_clear   # night 档要游戏本在岗，别落「不要让显存守护拉起」的标
  apply_route night && { laptop_quiet_clocks && log "已请求游戏本 GPU 限频降噪（900MHz：115W→54W、78→69℃）" \
    || log "⚠️ 游戏本限频失败（night 档仍以低并发运行）"; }
}
wake_up(){
  laptop_nostart_clear
  # ★ 2026-09-29 先生令：切 day 前先探活 11434；探活不通仍照旧尝试拉起游戏本，
  #   但**不切 day 档**（保持当前档），等游戏本就绪后由 watch 的粘性逻辑切回。
  local up=0 i
  laptop_llm_up && up=1
  if [ "$up" = "1" ]; then
     apply_route day
     laptop_day_clocks && log "已设置游戏本 GPU 上限（白天基线 ${DAY_CLOCK_CAP}MHz；先生 2026-10-11 令：白天也限频）"
  else
     log "⚠️ 游戏本 11434 探活未通过（当前 $(route_tier_name) 档）→ 先尝试拉起游戏本，暂不切 day 档"
  fi
  if in_quiet; then
     log "安静时段（至 $(head -1 "$QUIET_FILE" | tr -d '\r')）→ 跳过游戏本启动（不打扰先生）"
  else
     for i in 1 2 3; do
        laptop_nostart_clear
        if ssh_l 'schtasks /Run /TN ollama-day-start' >/dev/null 2>&1; then log "已触发游戏本启动任务（第 ${i} 次尝试）"; break; fi
        log "⚠️ 游戏本启动触发失败（第 ${i}/3 次），15s 后重试"; sleep 15
     done
  fi
  [ "$up" = "1" ] && return 0
  for i in 1 2 3; do laptop_llm_up && { up=1; break; }; sleep 5; done   # 拉起后再探 3 拍（≤15s）
  if [ "$up" = "1" ]; then
     apply_route day; laptop_day_clocks && log "已设置游戏本 GPU 上限（白天基线 ${DAY_CLOCK_CAP}MHz；拉起后探活通过）"
     return 0
  fi
  log "⚠️ 拉起后探活仍失败 → 不切 day 档（保持 $(route_tier_name) 档，避免切到死端点后反复 kickstart）；就绪后 watch 自动切回"
  nlog warn "游戏本 11434 未就绪：未切 day 档" "保持 $(route_tier_name) 档（不切死端点）；游戏本恢复后 watch 自动回 day 档" --persona anna --cause "wake_up 探活 11434 失败"
  return 0
}
case "$MODE" in
  quiet-on)  QU_UNTIL=$(quiet_force_default_until)
             case "${2:-}" in ''|*[!0-9]*) ;; *) QU_UNTIL=$(( $(date +%s) + ${2} * 3600 )) ;; esac
             printf '%s\n' "$QU_UNTIL" > "$QUIET_FORCE"
             cool_down
             log "强制安静：已开（至 $(date -r "$QU_UNTIL" '+%m-%d %H:%M')；窗口外也保持 night 档 + GPU 限频）" ;;
  quiet-off) rm -f "$QUIET_FORCE"; wake_up; log "强制安静：已关（恢复 day 档满功率 + 交还 Windows 自动调度）" ;;
  day)       wake_up ;;
  night-force) cool_down ;;
  night)
     in_window || { log "不在窗口（${WIN_START}-${WIN_END} 点），跳过"; exit 0; }
     is_night_route && { log "已是夜间路由，跳过"; exit 0; }
     idle=$(session_idle_secs)
     if [ "$idle" -ge "$IDLE_LIMIT" ]; then log "空闲 ${idle}s ≥ ${IDLE_LIMIT}s → 降温"; cool_down
     else log "会话活跃（空闲 ${idle}s < ${IDLE_LIMIT}s）→ 保持全功率，20 分钟后重试"; fi ;;
  watch)
     uidle=$(user_idle_secs); sidle=$(session_idle_secs); hbusy=$(hindsight_busy)
     up=0; curl -s -o /dev/null -m 4 http://10.10.10.13:11434/api/version 2>/dev/null && up=1
     [ "$up" = "1" ] && rm -f "$HOME/.dsh/laptop-game-pause.flag"
     quiet_force_sweep   # ★ 先生令 A：强制安静到点自动解除（默认到 ${WIN_END}:00）
     # ★ 2026-09-26 先生令配套：先生玩游戏（桌面开关写旗标）时立刻解除 GPU 限频，绝不拖慢游戏
     gaming=0
     if [ "$up" = "1" ] && { in_window || [ -f "$HOME/.dsh/laptop-gpu-capped" ]; }; then
        case "$(ssh_l 'if exist C:\Users\test_\ollama-pause.flag (echo PAUSED)')" in
          *PAUSED*) gaming=1 ;;
        esac
        if [ "$gaming" = "1" ] && [ -f "$HOME/.dsh/laptop-gpu-capped" ]; then
           laptop_full_clocks; log "检测到先生游戏模式 → 已解除游戏本 GPU 限频（恢复满速）"
        fi
     fi
     # ★ 2026-09-27 先生令（风扇转速归属）：安静窗口 ${WIN_START}-${WIN_END} 点内由我们的 FanPolicy 接管 EC
     #   走安静曲线（先生认可的 ~29%/30–36% 占空比 ≈ 2340/2625 RPM）；窗口外 / 先生游戏时一律交还 EC，
     #   扇随官方「系统自动主导」。两个入口幂等：无标记零 ssh，已接管只多一次 tasklist。
     if [ "$up" = "1" ]; then
        if [ "$gaming" = "1" ]; then fan_auto_ensure
        elif in_window || quiet_force_active; then fan_quiet_ensure
        else fan_auto_ensure; fi
     fi
     # ★ 2026-09-26 先生令（night 档仍用游戏本 + 大幅降噪）：窗口内一律 night 档（低并发 + GPU 限频 900MHz），
     #   窗口外一律 day 档（满功率）；先生的游戏旗标优先（游戏时既不降频、也不切档）。
     if [ "$gaming" = "0" ] && ! in_quiet; then
        if in_window || quiet_force_active; then
           quiet_force_active && ! in_window && log "强制安静中（quiet-on）→ 窗口外也保持 night 档 + 限频"
            # ★ 2026-09-29：night 档也用游戏本 ⇒ 端点不通就别切（否则同样落到死端点）
            if is_night_route; then :
            elif [ "$up" != "1" ]; then log "窗口内但游戏本 11434 探活失败 → 暂不切 night 档（保持 $(route_tier_name) 档）"
            elif [ "$hbusy" != "0" ]; then :
            elif route_switch_ok; then apply_route night && log "窗口内 → 已切 night 档（游戏本 + 低并发 2 路 + GPU 限频）"
            fi
           [ "$up" = "1" ] && { [ -f "$HOME/.dsh/laptop-gpu-capped" ] || laptop_quiet_clocks; }
        else
            # ★ 2026-09-29 先生令：切 day 前探活 11434 + 连续 2 拍粘性（详见 day_probe_tick 注释）
            if is_day_route; then :
            elif day_probe_tick "$up"; then
               route_switch_ok && apply_route day && log "窗口外 → 已切回 day 档（满功率；11434 探活通过）"
            else
               read -r _dpok _dpfail <<<"$(day_probe_read)"
               day_probe_warn_once
               log "窗口外但游戏本 11434 探活未通过（连续失败 ${_dpfail} 拍，连续成功 ${_dpok}/${DAY_PROBE_STICKY}）→ 不切 day 档，保持 $(route_tier_name) 档"
            fi
           # ★ 2026-09-27 先生令：温度限频生效中不得解锁（只能等温度 ≤CAP_RELEASE_TEMP 由温度规则解除）
           [ "$up" = "1" ] && ! laptop_temp_cap_active && laptop_day_clocks   # ★ 2026-10-11 先生令：窗口外也压白天基线 ${DAY_CLOCK_CAP}MHz（0=关闭）
        fi
     fi
     # ★ 先生令 B 的收尾：游戏/降级结束且路由已离开 mac 档 ⇒ 停掉我们按需拉起的 Mac ollama
     if [ "$gaming" = "0" ] && ! is_mac_route; then mac_local_stop_if_ours; fi
     # ★ 限频粘性看门狗（任何分支之后都跑一次）：标记说「已限频」但实测 SM 很高 ⇒ 补锁
     laptop_clock_watchdog "$up"
     # ★ 2026-09-27 先生令：温度驱动降频（GPU ≥76℃ **连续** 30 分钟才降一档；≤75℃ 连续 2 拍才升回/解锁）
     # ★ 2026-09-28 先生「可以，白天本身环境温度就高」：白天（不在安静窗口且未强制安静）启用快速降档通道
     day_tier=0; { in_window || quiet_force_active; } || day_tier=1
     laptop_temp_cap_tick "$up" "$gaming" "$day_tier"
     # ★ 云端硬帽（2026-09-26 先生规则）：~/.dsh/hindsight-cloud-hardstop 存在 = daemon 因云端消费
     #   触顶被 hindsight-cloud-notice.sh 停掉；该标记只能由人工/agent 确认后删除，
     #   watch 绝不自动恢复（否则 60s 内就会重新烧钱）
     if [ -f "$HOME/.dsh/hindsight-cloud-hardstop" ]; then
        if launchctl print "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1; then
           launchctl bootout "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
        fi
        if [ ! -f "$HOME/.dsh/hindsight-cloud-hardstop.logged" ]; then
           log "云端硬停生效中（$(head -3 "$HOME/.dsh/hindsight-cloud-hardstop" 2>/dev/null | tr '\n' ' ' | cut -c1-200)）→ 不恢复 daemon，等人工确认"
           : > "$HOME/.dsh/hindsight-cloud-hardstop.logged"
        fi
        exit 0
     fi
     # ★ 先生 2026-09-26 22:5x 令：游戏模式开启时我方负载降到最低
     #   放下 = 停 hindsight daemon（不跑任何推理、不再对已停的 ollama 重试刷错误）+ 落 nostart 标
     #   + 解除 GPU 限频（把 GPU 完整让给游戏）；游戏结束（旗标消失）由下面的恢复块自动拉起 daemon。
     if [ "$gaming" = "1" ]; then
        laptop_nostart_set
        # ★ 2026-09-27 先生令 B（原问「要不要改成玩游戏时临时拉起 Mac ollama、结束再停」⇒ 可以）：
        #   游戏期间把记忆处理挪到**本机 Mac 算力档**（纯 Mac，绝不碰游戏本显存）；游戏结束自动停掉 Mac ollama。
        if mac_local_ready; then
           : > "$HOME/.dsh/mac-ollama-ours"     # 标记：这台 Mac ollama 是我们按需拉起的
           is_mac_route || { route_switch_ok && apply_route mac; }
           if [ -f "$HOME/.dsh/hindsight-daemon-paused" ]; then
              launchctl enable "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
              launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.user.hindsight.daemon.plist" >/dev/null 2>&1
              rm -f "$HOME/.dsh/hindsight-daemon-paused"
           fi
           if [ ! -f "$HOME/.dsh/laptop-game-mac.notified" ]; then
              : > "$HOME/.dsh/laptop-game-mac.notified"
              log "游戏模式（先生桌面开关）→ 不碰游戏本，记忆处理挪到本机 Mac（mac 档）"
              nlog info "游戏模式：记忆处理已挪到本机 Mac" "桌面开关检测到游戏模式 → 绝不抢游戏本显存；本机 Mac ollama 已按需拉起，游戏结束自动停" --persona anna --cause "游戏本桌面开关 ollama-pause.flag 存在" --advice "退出游戏后自动切回 day 档并停掉 Mac ollama"
           fi
           exit 0
        fi
        # Mac 拉不起来 ⇒ 退回旧行为：停 daemon（本机零推理，绝不落云端）
        if [ ! -f "$HOME/.dsh/hindsight-daemon-paused" ]; then
           launchctl disable "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
           launchctl bootout  "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
           : > "$HOME/.dsh/hindsight-daemon-paused"
           log "游戏模式（先生桌面开关）→ 本机 Mac 算力不可用或已焊死（MAC_LOCAL_COMPUTE=${MAC_LOCAL_COMPUTE}）⇒ 已停 hindsight daemon 并让出游戏本：本机零推理，显存/CPU 全留给游戏"
           nlog warn "游戏模式：已停 hindsight daemon" "桌面开关检测到游戏模式；本机 Mac 算力不可用或已按先生令焊死 ⇒ daemon 停用，记忆处理暂停（不会改走云端）" --persona anna --cause "游戏本桌面开关 ollama-pause.flag 存在；mac_local_ready 失败或 MAC_LOCAL_COMPUTE=${MAC_LOCAL_COMPUTE}" --advice "退出游戏后自动恢复；要恢复旧的本机算力降级：LAPTOP_MAC_LOCAL=1"
        fi
        exit 0
     fi
     # 安静时段：到点自动解除；窗口内一律不拉起，在跑则停机
     if [ -f "$QUIET_FILE" ] && ! in_quiet; then rm -f "$QUIET_FILE"; log "安静时段结束 → 恢复正常启停判据"; laptop_nostart_clear; fi
     if [ -f "$HOME/.dsh/hindsight-daemon-paused" ]; then
        launchctl enable "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
        launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.user.hindsight.daemon.plist" >/dev/null 2>&1
        rm -f "$HOME/.dsh/hindsight-daemon-paused"
        log "已恢复 hindsight daemon（安静时段 / 游戏模式结束 → 记忆处理回归本地）"
        nlog info "已恢复 hindsight daemon" "安静时段/游戏模式结束 → 记忆处理回归本地算力" --persona anna
     fi
     if in_quiet; then
        # ★ 安静时段必须**停掉 daemon 本身**，否则记忆处理会整夜转到云端烧钱
        #   （2026-09-25 事故：只关了游戏本、没停 daemon → 整夜 279 次 reflect 重试）
        if [ ! -f "$HOME/.dsh/hindsight-daemon-paused" ]; then
           launchctl disable "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
           launchctl bootout  "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
           : > "$HOME/.dsh/hindsight-daemon-paused"
           log "安静时段 → 已停 hindsight daemon（避免整夜云端处理），窗口结束自动恢复"
        fi
        laptop_nostart_set   # 安静时段不让游戏本显存守护把 ollama 又拉起来
        laptop_full_clocks   # ★ 安静时段本就停机：限频必须解除（否则先生夜里玩游戏会被压在 900MHz）
        if [ "$up" = "1" ]; then
           ssh_l 'schtasks /Run /TN ollama-night-stop' >/dev/null 2>&1 \
             && log "安静时段（至 $(head -1 "$QUIET_FILE" | tr -d '\r')）→ 已请求游戏本停机（先生休息）"
        else
           log "安静时段（至 $(head -1 "$QUIET_FILE" | tr -d '\r')）→ 保持停机"
        fi
        exit 0
     fi
     # ★ 会话安静 != 没活干：hindsight 后台有待办也必须拉起游戏本（2026-09-23 计费事故）
     if [ "$sidle" -lt "$ACTIVE_LIMIT" ] || [ "$uidle" -lt "$ACTIVE_LIMIT" ] || [ "$hbusy" = "1" ]; then
        if [ "$up" = "1" ]; then log "会话活跃（会话 ${sidle}s / 先生 ${uidle}s），游戏本已在运行"; pool_clear_if_new_error; exit 0; fi
        # 游戏模式：先生双击桌面开关写了旗标（游戏本侧维护）→ 暂停期间绝不拉起
        # ⚠️ Windows echo 输出是 CRLF，$() 只吃掉 \n 会剩 \r，必须用通配匹配而非等值比较
        case "$(ssh_l 'if exist C:\Users\test_\ollama-pause.flag (echo PAUSED)')" in
          *PAUSED*)
             echo "paused (detected $(date '+%F %T'))" > "$HOME/.dsh/laptop-game-pause.flag"
             log "游戏模式暂停中（先生桌面开关）→ 不启动游戏本；降级走本机 Mac 算力（不落云端）"
             laptop_full_clocks   # ★ 先生在玩游戏：立刻解除 GPU 限频，绝不拖慢游戏
             fallback_to_local
             exit 0 ;;
        esac
        # ★ 2026-09-26 先生令：玩游戏/显存被占时绝不抢显存拉起游戏本，改走本机 Mac 算力
        read -r vram own foreign gpuutil <<<"$(laptop_vram_split)"
        if [ -n "$foreign" ] && [ "$foreign" -gt "$VRAM_FREE_LIMIT" ] 2>/dev/null; then
           log "游戏本显存被外来进程占用（总 ${vram:-?}MiB − ollama 自身 ${own}MiB = 外来 ${foreign}MiB > ${VRAM_FREE_LIMIT}MiB，GPU util ${gpuutil:-?}%，游戏在跑）→ 不拉起，降级走本机 Mac 算力"
           laptop_full_clocks   # ★ 同上：游戏/显存被占 → 解除限频
           fallback_to_local
           exit 0
        fi
        [ -n "$foreign" ] && log "游戏本显存 ${vram:-?}MiB（其中 ollama 自身 ${own:-0}MiB，外来 ${foreign}MiB ≤ ${VRAM_FREE_LIMIT}MiB，util ${gpuutil:-?}%）→ 不视为游戏，继续拉起"
        laptop_nostart_clear
        if ssh_l 'schtasks /Run /TN ollama-day-start' >/dev/null 2>&1; then
           log "会话活跃（会话 ${sidle}s / 先生 ${uidle}s / hindsight待办 ${hbusy}，显存 ${vram:-?}MiB）→ 已请求游戏本启动"
           in_window || promote_to_day   # ★ 2026-09-26：窗口内保持 night 档，只有窗口外才切回满功率
           # ★ 远端 ollama 一旦被停/重启，daemon 的 HTTP 连接池就会陈旧（表现为空错误
           #   "Ollama connection error after 2 attempts:" → retain 掉云端）。拉起游戏本后清一次池。
           #   2026-09-23 经先生定夺加入；背景见技能 §连接池陈旧。
           # ⚠️ 2026-09-25 事故：本脚本每 60s 跑一次，而游戏本不可达时 daemon 启动要等
           #   2×76s 的 ollama 连接校验 —— kickstart -k 每次都在启动途中把它 SIGKILL
           #   （launchctl 里 last exit = -9），9077 永远绑不上 → 无限重启循环。
           #   连接池陈旧只可能发生在 daemon **正在服务** 的时候（游戏本重启而 daemon 没重启），
           #   所以判据收紧为「9077 已监听才清池」，另加 5 分钟防抖。
           if nc -z -w 3 127.0.0.1 9077 2>/dev/null; then
              now_ts=$(date +%s)
              last_kick=$(cat "$HOME/.dsh/.hindsight-last-kick" 2>/dev/null || echo 0)
              case "$last_kick" in ''|*[!0-9]*) last_kick=0 ;; esac
              if [ $((now_ts - last_kick)) -ge 300 ]; then
                 sleep 3
                 launchctl kickstart -k "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1 \
                   && { echo "$now_ts" > "$HOME/.dsh/.hindsight-last-kick"; log "已顺带清 hindsight 连接池（kickstart daemon）"; }
              else
                 log "清池防抖中（${last_kick}，<300s）→ 跳过 kickstart"
              fi
           else
              log "daemon 尚未就绪（9077 未监听）→ 跳过清池，避免打断启动"
           fi
        fi
     elif [ "$sidle" -ge "$STOP_AFTER" ] && [ "$uidle" -ge "$STOP_AFTER" ] && [ "$hbusy" = "0" ]; then
        if [ "$up" = "0" ]; then log "会话与先生均空闲 ≥${STOP_AFTER}s（会话 ${sidle}s / 先生 ${uidle}s），游戏本已停机"; exit 0; fi
        # ⚠️ 不要掐断正在干活的本地算力（2026-09-22 事故）：判据只看"会话是否安静"，但 hindsight 的
        #    retain 积压是后台工作，会话安静后仍在跑。此时停机会腰斩在途请求（Server disconnected）
        #    → 失败转移到 deepseek 计费（实测一次停机造成 86 次转移 + retain 落云端）。
        #    模型驻留 = 近 1 分钟内仍有调用（OLLAMA_KEEP_ALIVE=1m），视为"在干活"。
        if curl -s -m 4 http://10.10.10.13:11434/api/ps 2>/dev/null | grep -q '"name"'; then
           log "空闲 ≥${STOP_AFTER}s，但游戏本仍有模型驻留（记忆处理在跑）→ 暂不停机"
           exit 0
        fi
        # 第二道：模型可能在两个子批之间被卸载，但守护进程 worker 仍占着槽位 = 任务仍在跑
        #        （WORKER_STATS 每 ~30s 一行；slots=N/10，N>0 表示有任务在执行）
        busy_slots=$(tail -c 4000 "$HOME/.hindsight/profiles/coding-agent.log" 2>/dev/null \
                     | grep -a "WORKER_STATS" | tail -1 | grep -o "slots=[0-9]*/" | head -1 | cut -d= -f2 | tr -d '/')
        if [ -n "$busy_slots" ] && [ "$busy_slots" -gt 0 ] 2>/dev/null; then
           log "空闲 ≥${STOP_AFTER}s，但守护进程 worker 仍占用 ${busy_slots} 个槽位（任务在跑）→ 暂不停机"
           exit 0
        fi
        # ★ 2026-09-26 先生令：窗口内（night 档区间）游戏本**不再停机**，改为保持在线 + GPU 限频降噪。
        #   理由：night 档已改成游戏本算力，停掉游戏本等于夜间无本地算力（Mac ollama 已按先生令停用）。
        if in_window; then
           laptop_nostart_clear
           [ "$up" = "1" ] && log "窗口内空闲 ≥${STOP_AFTER}s → 游戏本保持在线（night 档：低并发 + GPU 限频）"
           exit 0
        fi
        laptop_nostart_set; ssh_l 'schtasks /Run /TN ollama-night-stop' >/dev/null 2>&1 && log "会话与先生均空闲 ≥${STOP_AFTER}s（会话 ${sidle}s / 先生 ${uidle}s）→ 已请求游戏本停机"
     else
        log "宽限中（会话 ${sidle}s / 先生 ${uidle}s < ${STOP_AFTER}s）→ 保持现状"
     fi ;;
  status)    QF=""; if quiet_force_active; then QF="｜强制安静：开（至 $(date -r "$(quiet_force_expiry)" '+%m-%d %H:%M')，窗口外也保持 night 档 + 限频）"; fi
             [ -f "$HOME/.dsh/mac-ollama-ours" ] && QF="${QF}｜本机 Mac ollama：按需拉起中（用完归还）"; [ -f "$QUIET_FORCE" ] && QF="｜强制安静：开（窗口外也保持 night 档 + 限频）"
             echo "当前档位: $(grep -E '^HINDSIGHT_ROUTE_TIER=' "$ENV" | cut -d= -f2)${GPU_CAPPED:+（游戏本 GPU 限频中）}"
             MC=$(grep -E '^HINDSIGHT_API_LLM_MAX_CONCURRENT=' "$ENV" | cut -d= -f2)
             echo "主 LLM: $(grep -E '^HINDSIGHT_API_LLM_MODEL=' "$ENV" | cut -d= -f2) @ $(grep -E '^HINDSIGHT_API_LLM_BASE_URL=' "$ENV" | cut -d= -f2)｜并发 ${MC:-默认 32（该档未设并发上限）}"
             echo "先生消息空闲: $(user_idle_secs)s（启动阈值 ${ACTIVE_LIMIT}s）｜ 会话日志空闲: $(session_idle_secs)s（停机阈值 ${STOP_AFTER}s）"
             in_window && echo "当前：窗口内（${WIN_START}-${WIN_END} 点）" || echo "当前：窗口外" ;;
  *) echo "用法: $0 day|night|night-force|mac|quiet-on [小时数]|quiet-off|watch|status" >&2; exit 2 ;;
esac
exit 0
