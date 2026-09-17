#!/bin/bash
# 日夜路由切换（2026-09-18 用户决策：白天游戏本全功率 / 夜间 00:00-07:00 降温）
#   day   = 主 LLM 游戏本 8b（全功率）
#   night = 主 LLM 本机 qwen3-4b-16k（游戏本夜间不被优先调用；其 ollama 由本机侧计划任务停掉）
# 只做本机操作（换 env + 重启守护）；游戏本侧停/启由游戏本自己的计划任务负责，避免跨机依赖。
set -u
MODE="${1:-}"
PROF="$HOME/.hindsight/profiles"; SRC="$PROF/routes/coding-agent.env.$MODE"; LOG="$HOME/.dsh/hindsight-route.log"
log(){ echo "[$(date '+%F %T')] [$MODE] $*" >> "$LOG"; }
case "$MODE" in day|night) ;; *) echo "用法: $0 day|night" >&2; exit 2;; esac
[ -f "$SRC" ] || { log "❌ 缺少路由文件 $SRC"; exit 1; }
cp -p "$SRC" "$PROF/coding-agent.env" && chmod 600 "$PROF/coding-agent.env" || { log "❌ 写入 env 失败"; exit 1; }
log "已切换为 $MODE 路由：$(grep -E '^HINDSIGHT_API_LLM_(MODEL|BASE_URL)=' "$PROF/coding-agent.env" | tr '\n' ' ')"
launchctl kickstart -k "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1 && log "已重启 com.user.hindsight.daemon"
exit 0
