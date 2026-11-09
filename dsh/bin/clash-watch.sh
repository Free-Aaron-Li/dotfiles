#!/bin/bash
# clash-watch.sh — 代理存活 + Telegram 可达性巡检（2026-10-19 建立，Anna 播报）
# 由 com.user.clash-watch（RunAtLoad + StartInterval=300）经 lib/job-run.sh --quiet 拉起。
# 背景：2026-10-19 10:33 Clash Verge 退出 → dsh-im 的 Telegram 长轮询抛错后不再自愈，
#       机器人静默失联。本脚本负责把代理拉回来，并把「网络灰掉」这件事播报出来。
set -uo pipefail
export PATH="/Users/lijc/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export HOME="/Users/lijc"
NOTIFY="$HOME/.files/dsh/bin/lib/notify.sh"
STATE="$HOME/.dsh/logs/.clash-watch-fails"
PORT=7897
port_open() { nc -z -G1 127.0.0.1 "$PORT" >/dev/null 2>&1; }

if ! port_open; then
  echo "[$(date '+%F %T')] 端口 $PORT 未监听，尝试启动 Clash Verge"
  open -a "Clash Verge" >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do sleep 1; port_open && break; done
  if port_open; then
    echo "[$(date '+%F %T')] 代理已恢复"
    "$NOTIFY" info "代理已自动恢复" "Clash Verge 原先未运行，已由巡检拉起（端口 $PORT 恢复监听）" \
      --component clash-watch --persona anna --no-sound >/dev/null 2>&1 || true
  else
    echo "[$(date '+%F %T')] 代理仍不可用（30s 超时）"
    "$NOTIFY" alert "代理未恢复：外网通道可能中断" "Clash Verge 启动后 30 秒仍未监听 ${PORT}；Telegram/GitHub 等外网服务可能不可达" \
      --component clash-watch --persona kagemusha --cause "Clash Verge 未运行或启动失败" \
      --advice "手动打开 Clash Verge 检查订阅/内核状态" >/dev/null 2>&1 || true
    exit 1
  fi
fi

# Telegram Bot API 可达性（走代理；连续 3 次失败才告警，避免抖动误报）
code=$(curl -m 8 -x "http://127.0.0.1:$PORT" -s -o /dev/null -w "%{http_code}" https://api.telegram.org/ 2>/dev/null || echo 000)
if [ "$code" = "302" ] || [ "$code" = "200" ]; then
  rm -f "$STATE"
else
  n=$(cat "$STATE" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$STATE"
  echo "[$(date '+%F %T')] Telegram 不可达 http=$code 连续=$n"
  if [ "$n" -ge 3 ]; then
    "$NOTIFY" alert "Telegram API 连续 3 次不可达" "经代理访问 api.telegram.org 失败（http=${code}）；dsh-im 的 Telegram 机器人可能已停止收消息" \
      --component clash-watch --persona kagemusha --cause "代理节点/订阅异常或 DNS 污染" \
      --advice "检查 Clash Verge 节点连通性；恢复后需在 GUI 里重连 Telegram 机器人" >/dev/null 2>&1 || true
    echo 0 > "$STATE"
  fi
  exit 1
fi
echo "[$(date '+%F %T')] OK 代理与 Telegram 均正常"
