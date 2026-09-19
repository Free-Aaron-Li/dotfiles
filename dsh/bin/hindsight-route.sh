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
IDLE_LIMIT=1800; WIN_START=0; WIN_END=8; ACTIVE_LIMIT=60   # 会话活跃判定：日志 mtime < 60s
log(){ echo "[$(date '+%F %T')] [$MODE] $*" >> "$LOG"; }
ssh_l(){ ssh -o BatchMode=yes -o ControlMaster=no -o ConnectTimeout=8 "$LAPTOP" "$1" 2>/dev/null; }
in_window(){ local h; h=$((10#$(date +%H))); [ "$h" -ge "$WIN_START" ] && [ "$h" -lt "$WIN_END" ]; }
# 活跃判定（用户 2026-09-19 明确）：只看"先生的消息"（type=user/message），
# 与 agent 的工具活动无关；从日志尾部倒着解 zstd 帧，通常 1-5 帧即可命中。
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
is_night_route(){ grep -q '^HINDSIGHT_API_LLM_MODEL=qwen3-4b-16k' "$ENV"; }
apply_route(){
  local src="$ROUTE/coding-agent.env.$1"; [ -f "$src" ] || { log "❌ 缺少 $src"; return 1; }
  cp -p "$src" "$ENV" && chmod 600 "$ENV" || { log "❌ 写 env 失败"; return 1; }
  launchctl kickstart -k "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
  log "已切 $1 路由：$(grep -E '^HINDSIGHT_API_LLM_MODEL=' "$ENV" | cut -d= -f2) @ $(grep -E '^HINDSIGHT_API_LLM_BASE_URL=' "$ENV" | cut -d= -f2)"
}
cool_down(){ apply_route night && { ssh_l 'schtasks /Run /TN ollama-night-stop' >/dev/null && log "已触发游戏本降温任务" || log "⚠️ 游戏本降温任务触发失败（SSH 不可用？）"; }; }
wake_up(){
  apply_route day || return 1
  local i
  for i in 1 2 3; do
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
     uidle=$(user_idle_secs)
     up=0; curl -s -o /dev/null -m 4 http://10.10.10.25:11434/api/version 2>/dev/null && up=1
     if [ "$uidle" -lt "$ACTIVE_LIMIT" ]; then
        if [ "$up" = "1" ]; then log "先生有消息（${uidle}s 前），游戏本已在运行"; exit 0; fi
        ssh_l 'schtasks /Run /TN ollama-day-start' >/dev/null 2>&1 && log "先生有消息（${uidle}s 前）→ 已请求游戏本启动"
     else
        if [ "$up" = "0" ]; then log "先生已 ${uidle}s 无消息，游戏本已停机（跳过冗余请求）"; exit 0; fi
        ssh_l 'schtasks /Run /TN ollama-night-stop' >/dev/null 2>&1 && log "先生已 ${uidle}s 无消息 → 已请求游戏本停机"
     fi ;;
  status)    echo "主 LLM: $(grep -E '^HINDSIGHT_API_LLM_MODEL=' "$ENV" | cut -d= -f2) @ $(grep -E '^HINDSIGHT_API_LLM_BASE_URL=' "$ENV" | cut -d= -f2)"
             echo "先生消息空闲: $(user_idle_secs)s（阈值 ${ACTIVE_LIMIT}s）｜ 会话日志空闲: $(session_idle_secs)s"
             in_window && echo "当前：窗口内（${WIN_START}-${WIN_END} 点）" || echo "当前：窗口外" ;;
  *) echo "用法: $0 day|night|night-force|status" >&2; exit 2 ;;
esac
exit 0
