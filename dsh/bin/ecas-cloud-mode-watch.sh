#!/bin/bash
# ECAS 云端兜底状态守夜（2026-11-10）：读云侧选路与本地心跳，变化时给 Mac 提示。
#   mode=capture  → 本地离线/数据停更，DTU 已落云采集器写 spool（alert）
#   capture→direct → 本地已恢复、DTU 切回直连（info）
#   心跳超时但仍是 direct → 矛盾状态，提示核查（warn）
# 由 launchd com.user.ecas-cloud-mode-watch 每 300s 经 lib/job-run.sh --quiet 调起。
set -u
export PATH="${ECAS_PATH:-/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$HOME/.local/bin}"
HOST="${ECAS_CLOUD_HOST:-ecas}"
STATE="${ECAS_CLOUD_STATE:-$HOME/.dsh/ecas-cloud-mode.state}"
LOG="${ECAS_CLOUD_LOG:-$HOME/.dsh/logs/ecas-cloud-mode.log}"
NOTIFY="${ECAS_NOTIFY:-$HOME/.files/dsh/bin/lib/notify.sh}"
HB_STALE="${ECAS_HB_STALE:-240}"
mkdir -p "$(dirname "$STATE")" "$(dirname "$LOG")"

raw=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST" '
  mode=$(cat /etc/ecas/gateway-mode 2>/dev/null || echo unknown)
  hb=$(python3 -c "import json,time;d=json.load(open(\"/var/lib/ecas/fallback/heartbeat.json\"));print(int(time.time()-d.get(\"recv_ts\",0)))" 2>/dev/null || echo 999999)
  last=$(tail -1 /var/log/ecas/fallback-flip.jsonl 2>/dev/null || echo "{}")
  echo "$mode|$hb|$last"
' 2>/dev/null) || { echo "$(date '+%F %T') 云端不可达（跳过本轮）" >> "$LOG"; exit 0; }

mode=$(printf '%s' "$raw" | cut -d'|' -f1)
hb=$(printf '%s' "$raw" | cut -d'|' -f2)
last=$(printf '%s' "$raw" | cut -d'|' -f3-)
prev=""; [ -r "$STATE" ] && prev=$(cat "$STATE")
echo "$(date '+%F %T') mode=$mode hb_age=$hb prev=$prev" >> "$LOG"

notify() { [ -x "$NOTIFY" ] && "$NOTIFY" "$@" >> "$LOG" 2>&1 || true; }

if [ "$mode" = "capture" ] && [ "$prev" != "capture" ]; then
  # critical 而非 alert：notify.sh 的夜间 23:00-07:00 只放行 critical，
  # 2026-11-11 01:07 的接管提示就是被夜间静音吞掉的（数据断流 8h 没人知道）。
  notify critical "ECAS 本地离线，云端已接管" \
    "云侧选路已切 capture：DTU 数据现在落云端 spool，等本地恢复后自动回灌。" \
    --component ecas --persona anna \
    --points "本地心跳：${hb}s 前（阈值 ${HB_STALE}s）；切自动细节：${last}" \
    --cause "本地服务器离线或浓度/流量停更" \
    --advice "查本地服务器电源/网络/容器；恢复后 15 分钟内会自动 pull+回灌，无需手工搬数据"
elif [ "$mode" = "direct" ] && [ "$prev" = "capture" ]; then
  notify info "ECAS 本地已恢复，DTU 切回直连" \
    "云侧选路已切回 direct，离线期间缓存的数据会在 15 分钟内自动回灌。" \
    --component ecas --persona anna \
    --points "本地心跳：${hb}s 前" --no-sound
elif [ "$mode" = "direct" ] && [ "$hb" -gt "$HB_STALE" ]; then
  notify warn "ECAS 本地心跳超时（选路仍是直连）" \
    "最近一次本地心跳在 ${hb}s 前，超过 ${HB_STALE}s 阈值，但云侧仍未切 capture。" \
    --component ecas --persona anna \
    --points "检查 ecas-heartbeat.timer、叠加网、云端 flipper 日志" \
    --cause "心跳链路异常或 flipper 未按预期切换" \
    --advice "手动跑 bash /usr/local/sbin/ecas-gateway-flip.sh 看判定理由"
fi

printf '%s' "$mode" > "$STATE"
