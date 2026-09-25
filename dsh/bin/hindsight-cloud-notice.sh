#!/bin/bash
# 2026-09-21 用户要求：① 出现云端（DeepSeek）用量 → 必须在当时会话中说明
#                     ② 游戏本算力不可用 → 也必须在当时会话中说明（链已是 游戏本 → 云端，无 Mac 层）
# 2026-09-23 用户更正：**不要算钱**（balance 由 dsh-cost-meter 插件负责）；只需告诉「本地算力是否在运行」
# 机制：每 5 分钟检测。
#   ~/.dsh/hindsight-cloud-notice.flag —— **始终**写当前状态（会话每轮读取后如实报出）
#   ~/.dsh/hindsight-cloud-notice.log  —— 仅「不可用」或「有云端调用」时留痕（避免每 5 分钟刷屏）
set -u
FLAG="$HOME/.dsh/hindsight-cloud-notice.flag"; LOG="$HOME/.dsh/hindsight-cloud-notice.log"
DLOG="$HOME/.hindsight/profiles/coding-agent.log"
EP="${LAPTOP_ENDPOINT:-http://10.10.10.25:11434/api/version}"     # 可环境变量覆盖，便于自测
PS_EP="${EP%/api/version}/api/ps"
TMP="$(mktemp)"; NOTE=0

# ① 本地算力（游戏本）状态：可达？有没有模型驻留（驻留 = 真的在算）？
if curl -s -m 4 -o /dev/null "$EP" 2>/dev/null; then
  PSOUT=$(curl -s -m 4 "$PS_EP" 2>/dev/null)
  if printf '%s' "$PSOUT" | grep -q '"name"'; then
    MODEL=$(printf '%s' "$PSOUT" | grep -o '"name":"[^"]*"' | head -1 | cut -d'"' -f4)
    echo "本地算力：✅ 正在运行（游戏本可达；模型驻留 ${MODEL:-?}）" >> "$TMP"
  else
    echo "本地算力：🟡 服务在跑但空闲（游戏本可达；无模型驻留）" >> "$TMP"
  fi
else
  # 2026-09-25 修：grep -c 无匹配时返回 1，`|| echo 0` 会再输出一行 → "约 0\n0 次" 串行
  N=$(grep -a "LLM member 0 (ollama/qwen3:8b) failed" "$DLOG" 2>/dev/null | tail -80 | grep -ac "$(date -v-10M '+%Y-%m-%d %H:%M' | cut -c1-13)" || true)
  N=$(printf '%s' "${N:-0}" | head -1 | tr -dc '0-9'); N=${N:-0}
  echo "本地算力：❌ 未运行（游戏本 $EP 无响应；近10分钟同类失败约 ${N} 次）→ 记忆处理只能走云端" >> "$TMP"
  NOTE=1
fi

# ② 近 10 分钟走云端的调用：只报次数与 scope（不算钱 —— balance 归 dsh-cost-meter）
CLOUD=$(python3 - <<'PY' 2>/dev/null
import json,urllib.request,urllib.parse,datetime
TZ=datetime.timezone(datetime.timedelta(hours=8)); now=datetime.datetime.now(TZ)
rows=[]
for b in ["coding-agent::harness","coding-agent::life","coding-agent::learning","coding-agent::web","coding-agent::ecas"]:
    try:
        d=json.load(urllib.request.urlopen("http://127.0.0.1:9077/v1/default/banks/%s/llm-requests?limit=60"%urllib.parse.quote(b),timeout=15))
    except Exception:
        continue
    for i in d.get("items",[]):
        try:
            t=datetime.datetime.fromisoformat(i["started_at"].replace("Z","+00:00")).astimezone(TZ)
        except Exception:
            continue
        if (now-t).total_seconds()>600:
            continue
        if (i.get("provider") or "")!="deepseek":
            continue
        rows.append((t.strftime("%H:%M"), (i.get("scope") or "")[:20]))
if rows:
    print("⚠️ 近10分钟 %d 次调用走了云端：%s" % (len(rows), "; ".join("%s %s"%r for r in rows[:4])))
    if len(rows) > 60:
        print("🔴 云端调用异常密集（近10分钟 %d 次）—— 疑似重试风暴，须立即处置" % len(rows))
    if len(rows) > 150:
        print("STORM:%d" % len(rows))
PY
)
STORM_LINE=$(printf '%s' "$CLOUD" | grep '^STORM:' || true)
CLOUD=$(printf '%s' "$CLOUD" | grep -v '^STORM:' || true)
if [ -n "$CLOUD" ]; then echo "$CLOUD" >> "$TMP"; NOTE=1; fi
# 熔断：真风暴（>150 次/10 分钟）→ 停 daemon 止血（标记文件供路由脚本在窗口结束时恢复）
if printf '%s' "$STORM_LINE" | grep -q '^STORM:'; then
  launchctl bootout "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
  : > "$HOME/.dsh/hindsight-daemon-paused"
  echo "🔴 已自动停 hindsight daemon（云端调用风暴熔断）—— 需人工确认后再恢复" >> "$TMP"; NOTE=1
fi

cp "$TMP" "$FLAG"                      # 标志始终反映当前状态
if [ "$NOTE" = "1" ]; then             # 仅异常/云端用量写日志
  { echo "[$(date '+%F %T')]"; cat "$TMP"; } | tr '\n' ' ' >> "$LOG"; echo >> "$LOG"
fi
rm -f "$TMP"
