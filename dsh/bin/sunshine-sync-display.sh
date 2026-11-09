#!/bin/bash
# sunshine-sync-display.sh — 把 sunshine.conf 的 output_name 同步为当前「非主显示器」的 CoreGraphics ID
# 背景：BetterDisplay 重建虚拟屏后显示器 ID 会变（11 → 13 → 14 …），Sunshine 对不上就会回落到内置屏，
#       表现为「游戏本上看到 Mac 自带屏的画面」，看起来像镜像。本脚本自动纠正并按需重启 Sunshine。
set -uo pipefail
LIB="${LIB:-$HOME/.files/dsh/bin/lib}"
CONF="${SUNSHINE_CONF:-$HOME/.config/sunshine/sunshine.conf}"

ID="$("$LIB/cg-display-id")" || { echo "✗ 未找到非主显示器（虚拟屏不在线？）"; exit 2; }
CUR="$(awk -F= '/^[[:space:]]*output_name[[:space:]]*=/{gsub(/[[:space:]]/,"",$2);print $2;exit}' "$CONF" 2>/dev/null)"
if [ "$CUR" = "$ID" ]; then
  echo "✓ output_name 已是当前虚拟屏 ID = ${ID}，无需改动"
  exit 0
fi
cp -p "$CONF" "$CONF.bak-$(date +%Y%m%d-%H%M%S)"
sed -i '' -E "s|^[[:space:]]*output_name[[:space:]]*=.*|output_name = ${ID}|" "$CONF"
echo "✓ output_name: ${CUR:-未设置} → ${ID}"
pkill -x Sunshine 2>/dev/null; sleep 2
open -a Sunshine
sleep 6
echo "✓ Sunshine 已重启 (pid $(pgrep -x Sunshine | tr '\n' ' '))"
tail -3 "$HOME/.config/sunshine/sunshine.log" | sed 's/^/  /'
