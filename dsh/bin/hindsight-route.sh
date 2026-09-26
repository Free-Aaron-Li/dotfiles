#!/bin/bash
# hindsight 日夜路由（用户 2026-09-18 决策 v2）
#   白天：主 = 游戏本 qwen3:8b（全功率）
#   夜间：00:00–08:00 窗口内，且「最近 30 分钟无会话活动」才降温
#         （降温 = 主切本机 qwen3-4b-16k + 停游戏本 ollama；有活跃会话则保持全功率，稍后重试）
#   08:00：无论是否有会话，恢复白天全功率
# 用法: hindsight-route.sh day | night | night-force | watch | status
set -u
MODE="${1:-status}"
PROF="$HOME/.hindsight/profiles"; ROUTE="$PROF/routes"; ENV="$PROF/coding-agent.env"
LOG="$HOME/.dsh/hindsight-route.log"; LAPTOP="test_@10.10.10.25"
IDLE_LIMIT=1800; WIN_START=0; WIN_END=8; ACTIVE_LIMIT=60; STOP_AFTER=300
# 安静时段（2026-09-24 先生要求：游戏本挨着床，休息期间本地处理推迟到上班时间）
#   文件格式：首行 "YYYY-MM-DD HH:MM"（本地时间）；窗口内：不拉起 + 若在跑则停机；到点自动解除
QUIET_FILE="$HOME/.dsh/laptop-quiet-until"
# watch 启停判据（2026-09-21 修正）：
#   启动 = 会话活跃（会话日志 mtime < ACTIVE_LIMIT）**或** 先生有新消息
#   停机 = 会话与先生**双双**空闲 ≥ STOP_AFTER 才停
#   修正原因：原判据只看先生消息、60s 即停，长任务（agent 连续工具活动、先生无新消息）里
#   必然误停游戏本，hindsight retain/reflect 只能落云端并计费。2026-09-19「只看先生的消息」
#   保留为启动侧的兜底信号，但不再单独驱动停机。
log(){ echo "[$(date '+%F %T')] [$MODE] $*" >> "$LOG"; }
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
is_night_route(){ grep -q '^HINDSIGHT_API_LLM_MODEL=qwen3-4b-16k' "$ENV"; }
# ★ 2026-09-26 先生令：游戏本显存不够/在玩游戏时，记忆处理**降级到本机 Mac 算力**，
#   不再落云端（旧行为是 log「走云端」→ 直接烧钱）。判据 = 游戏本显存水位 + 游戏旗标。
VRAM_FREE_LIMIT=1500   # MiB：超过视为游戏/其它程序占用显存
laptop_vram_used(){
  ssh_l 'nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits' | tr -d '\r' | head -1 | tr -dc '0-9'
}
mac_local_ready(){
  curl -s -o /dev/null -m 3 http://127.0.0.1:11434/api/version && return 0
  launchctl kickstart -k "gui/$(id -u)/com.user.ollama.serve" >/dev/null 2>&1
  local i
  for i in 1 2 3 4 5; do
    sleep 2
    curl -s -o /dev/null -m 3 http://127.0.0.1:11434/api/version && { log "已就绪本机 Mac ollama（本机算力档）"; return 0; }
  done
  log "⚠️ 本机 Mac ollama 不可用（降级失败）"
  return 1
}
route_switch_ok(){   # 路由切换防抖 300s，避免游戏开关导致 daemon 反复 kickstart
  local now_ts last
  now_ts=$(date +%s); last=$(cat "$HOME/.dsh/.hindsight-last-route" 2>/dev/null || echo 0)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ $((now_ts - last)) -lt 300 ]; then log "档位切换防抖中（<300s）→ 跳过"; return 1; fi
  echo "$now_ts" > "$HOME/.dsh/.hindsight-last-route"; return 0
}
fallback_to_local(){   # 降级：切夜间档（本机 qwen3-4b-16k，全本地算力）
  is_night_route && { log "已在本机算力档，跳过切换"; return 0; }
  mac_local_ready || return 1
  route_switch_ok || return 0
  apply_route night
}
promote_to_day(){      # 恢复：游戏本空闲后切回白天档（游戏本 qwen3:8b）
  is_night_route || return 0
  route_switch_ok || return 0
  apply_route day
}
laptop_nostart_set(){   # ★ 2026-09-26：Mac 判定「现在不要游戏本」时落标，
  ssh_l 'echo quiet > C:\Users\test_\ollama-nostart.flag' >/dev/null 2>&1; }  # 让游戏本侧显存守护不要自动拉起
laptop_nostart_clear(){ ssh_l 'del C:\Users\test_\ollama-nostart.flag' >/dev/null 2>&1; }
pool_clear_if_new_error(){   # ★ 2026-09-26：本地 ollama 被停/重启后 daemon 连接池陈旧（空错误
  local log="$PROF/coding-agent.log" ts last now_ts last_kick     #   "Ollama connection error after 2 attempts:"）→ 会掉到其他本地成员；
  ts=$(tail -n 400 "$log" 2>/dev/null | grep "Ollama connection error" | tail -1 | awk '{print $1" "$2}')   # 清一次池就能恢复。
  [ -n "$ts" ] || return 0
  last=$(cat "$HOME/.dsh/.hindsight-last-ollama-error" 2>/dev/null)
  [ "$ts" = "$last" ] && return 0
  nc -z -w 3 127.0.0.1 9077 2>/dev/null || return 0
  now_ts=$(date +%s); last_kick=$(cat "$HOME/.dsh/.hindsight-last-kick" 2>/dev/null || echo 0)
  case "$last_kick" in ''|*[!0-9]*) last_kick=0 ;; esac
  [ $((now_ts - last_kick)) -ge 300 ] || return 0
  echo "$ts" > "$HOME/.dsh/.hindsight-last-ollama-error"; echo "$now_ts" > "$HOME/.dsh/.hindsight-last-kick"
  launchctl kickstart -k "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1 \
    && log "检测到连接池陈旧（$ts 的 ollama 空错误）→ 已清池重启 daemon"
}
apply_route(){
  local src="$ROUTE/coding-agent.env.$1"; [ -f "$src" ] || { log "❌ 缺少 $src"; return 1; }
  cp -p "$src" "$ENV" && chmod 600 "$ENV" || { log "❌ 写 env 失败"; return 1; }
  launchctl kickstart -k "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
  log "已切 $1 路由：$(grep -E '^HINDSIGHT_API_LLM_MODEL=' "$ENV" | cut -d= -f2) @ $(grep -E '^HINDSIGHT_API_LLM_BASE_URL=' "$ENV" | cut -d= -f2)"
}
cool_down(){ laptop_nostart_set; apply_route night && { ssh_l 'schtasks /Run /TN ollama-night-stop' >/dev/null && log "已触发游戏本降温任务" || log "⚠️ 游戏本降温任务触发失败（SSH 不可用？）"; }; }
wake_up(){
  laptop_nostart_clear
  apply_route day
  if in_quiet; then log "安静时段（至 $(head -1 "$QUIET_FILE" | tr -d '\r')）→ 跳过游戏本启动（不打扰先生）"; return 0; fi
  local i
  for i in 1 2 3; do
    laptop_nostart_clear
    if ssh_l 'schtasks /Run /TN ollama-day-start' >/dev/null 2>&1; then log "已触发游戏本启动任务（第 ${i} 次尝试）"; return 0; fi
    log "⚠️ 游戏本启动触发失败（第 ${i}/3 次），15s 后重试"; sleep 15
  done
  log "⚠️ 游戏本启动触发连续 3 次失败（游戏本 08:00 自带兜底任务仍会拉起服务）"
}
case "$MODE" in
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
     up=0; curl -s -o /dev/null -m 4 http://10.10.10.25:11434/api/version 2>/dev/null && up=1
     [ "$up" = "1" ] && rm -f "$HOME/.dsh/laptop-game-pause.flag"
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
     # 安静时段：到点自动解除；窗口内一律不拉起，在跑则停机
     if [ -f "$QUIET_FILE" ] && ! in_quiet; then rm -f "$QUIET_FILE"; log "安静时段结束 → 恢复正常启停判据"; laptop_nostart_clear; fi
     if [ -f "$HOME/.dsh/hindsight-daemon-paused" ]; then
        launchctl enable "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
        launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.user.hindsight.daemon.plist" >/dev/null 2>&1
        rm -f "$HOME/.dsh/hindsight-daemon-paused"
        log "安静时段结束 → 已恢复 hindsight daemon（记忆处理回归本地）"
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
             fallback_to_local
             exit 0 ;;
        esac
        # ★ 2026-09-26 先生令：玩游戏/显存被占时绝不抢显存拉起游戏本，改走本机 Mac 算力
        vram=$(laptop_vram_used)
        if [ -n "$vram" ] && [ "$vram" -gt "$VRAM_FREE_LIMIT" ] 2>/dev/null; then
           log "游戏本显存被占用（${vram}MiB > ${VRAM_FREE_LIMIT}MiB，游戏在跑）→ 不拉起，降级走本机 Mac 算力"
           fallback_to_local
           exit 0
        fi
        laptop_nostart_clear
        if ssh_l 'schtasks /Run /TN ollama-day-start' >/dev/null 2>&1; then
           log "会话活跃（会话 ${sidle}s / 先生 ${uidle}s / hindsight待办 ${hbusy}，显存 ${vram:-?}MiB）→ 已请求游戏本启动"
           promote_to_day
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
        if curl -s -m 4 http://10.10.10.25:11434/api/ps 2>/dev/null | grep -q '"name"'; then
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
        laptop_nostart_set; ssh_l 'schtasks /Run /TN ollama-night-stop' >/dev/null 2>&1 && log "会话与先生均空闲 ≥${STOP_AFTER}s（会话 ${sidle}s / 先生 ${uidle}s）→ 已请求游戏本停机"
     else
        log "宽限中（会话 ${sidle}s / 先生 ${uidle}s < ${STOP_AFTER}s）→ 保持现状"
     fi ;;
  status)    echo "主 LLM: $(grep -E '^HINDSIGHT_API_LLM_MODEL=' "$ENV" | cut -d= -f2) @ $(grep -E '^HINDSIGHT_API_LLM_BASE_URL=' "$ENV" | cut -d= -f2)"
             echo "先生消息空闲: $(user_idle_secs)s（启动阈值 ${ACTIVE_LIMIT}s）｜ 会话日志空闲: $(session_idle_secs)s（停机阈值 ${STOP_AFTER}s）"
             in_window && echo "当前：窗口内（${WIN_START}-${WIN_END} 点）" || echo "当前：窗口外" ;;
  *) echo "用法: $0 day|night|night-force|status" >&2; exit 2 ;;
esac
exit 0
