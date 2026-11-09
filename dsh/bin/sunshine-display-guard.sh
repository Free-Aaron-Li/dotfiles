#!/bin/bash
# sunshine-display-guard.sh — 自愈看守，两件事：
#   ① 虚拟屏「模式」被 BetterDisplay/系统重置时，钉回 ~/.dsh/sunshine-target-mode 里的目标模式；
#   ② 虚拟屏 CoreGraphics ID 漂移时，改写 Sunshine 的 output_name 并重启 Sunshine。
# 背景：BetterDisplay 每次重建虚拟屏，CG ID 都会变（11 → 13 → 14 → 15 → 24），
#       且重建后模式会回到别的档位（1:1 ↔ HiDPI 互换）。ID 对不上 ⇒ Sunshine 回落内置屏
#       （看着像镜像）或 Fatal: Unable to find display；模式对不上 ⇒ 界面元素大小突变或画面发糊。
# 策略：每 10 秒比对一次；只在偏离时动作并播报，其余情况完全静默。
set -uo pipefail
LIB="${LIB:-$HOME/.files/dsh/bin/lib}"
CONF="${SUNSHINE_CONF:-$HOME/.config/sunshine/sunshine.conf}"
STATE="${SUNSHINE_GUARD_STATE:-$HOME/.dsh/sunshine-display-guard.state}"
MODE_TARGET_FILE="${SUNSHINE_MODE_TARGET_FILE:-$HOME/.dsh/sunshine-target-mode}"
DRY="${SUNSHINE_GUARD_DRY:-0}"
NO_RESTART="${SUNSHINE_GUARD_NO_RESTART:-0}"
MIN_GAP="${SUNSHINE_GUARD_MIN_GAP:-30}"   # 两次 output_name 修复最小间隔（秒），防抖
NOTIFY="$LIB/notify.sh"

# 0) 当前非主显示器 ID（虚拟屏）。没有虚拟屏 = BetterDisplay 没跑，什么都不管（先生明确不要自启）
ID="$("$LIB/cg-display-id" 2>/dev/null)" || exit 0
[ -n "$ID" ] || exit 0

# 1) 模式看护：与 Sunshine 是否运行无关——模式漂了，界面元素大小和清晰度就变
if [ -f "$MODE_TARGET_FILE" ]; then
  read -r MW MH MPX < "$MODE_TARGET_FILE" 2>/dev/null || true
  case "${MW:-}${MH:-}${MPX:-}" in
    ''|*[!0-9]*) : ;;
    *)
      WANT="$MW $MH $MPX"
      CURMODE="$("$LIB/cg-display-set" --current "$ID" 2>/dev/null || true)"
      if [ -n "$CURMODE" ] && [ "$CURMODE" != "$WANT" ]; then
        if [ "$DRY" = "1" ]; then
          echo "DRY: 虚拟屏模式 ${CURMODE} → ${WANT}（显示 ${ID}）"
        else
          if "$LIB/cg-display-set" "$ID" "$MW" "$MH" "$MPX" >/dev/null 2>&1; then
            [ "${SUNSHINE_GUARD_NO_NOTIFY:-0}" = "1" ] || \
            "$NOTIFY" info "扩展屏模式已自动纠正" "虚拟屏 ${CURMODE} → ${WANT}（显示 ${ID}）" \
              --component sunshine --persona anna \
              --points "根因：BetterDisplay 重建虚拟屏会把模式重置到别的档位;目标模式存在 ~/.dsh/sunshine-target-mode;需改目标分辨率就编辑该文件（格式 宽 高 背衬宽）" >/dev/null 2>&1
          fi
        fi
      fi
      ;;
  esac
fi

# 2) output_name 看护：Sunshine 未运行则不管（先生明确不要自启）
pgrep -x Sunshine >/dev/null 2>&1 || exit 0
[ -f "$CONF" ] || exit 0

CUR="$(awk -F= '/^[[:space:]]*output_name[[:space:]]*=/{gsub(/[[:space:]]/,"",$2);print $2;exit}' "$CONF" 2>/dev/null)"
[ "$CUR" = "$ID" ] && exit 0

# 3) 防抖
now=$(date +%s); last=0
[ -f "$STATE" ] && last=$(cat "$STATE" 2>/dev/null || echo 0)
case "$last" in ''|*[!0-9]*) last=0;; esac
[ $((now-last)) -lt "$MIN_GAP" ] && exit 0

if [ "$DRY" = "1" ]; then
  echo "DRY: output_name ${CUR:-未设置} → ${ID}（将改写 $(basename "$CONF") 并重启 Sunshine）"
  exit 0
fi

cp -p "$CONF" "$CONF.bak-$(date +%Y%m%d-%H%M%S)"
sed -i '' -E "s|^[[:space:]]*output_name[[:space:]]*=.*|output_name = ${ID}|" "$CONF"
echo "$now" > "$STATE"

if [ "$NO_RESTART" != "1" ]; then
  pkill -x Sunshine 2>/dev/null
  sleep 2
  open -a Sunshine
  sleep 5
fi

if [ "${SUNSHINE_GUARD_NO_NOTIFY:-0}" != "1" ]; then
"$NOTIFY" info "扩展屏已自动修复" "虚拟屏 ID 漂移：output_name ${CUR:-未设置} → ${ID}，Sunshine 已重启" \
  --component sunshine --persona anna \
  --points "根因：BetterDisplay 重建虚拟屏导致 CoreGraphics ID 变化;Sunshine 对不上会回落到内置屏或被判定无可用显示器;本看守每 10 秒比对一次，仅在漂移时动作" >/dev/null 2>&1
fi
exit 0
