#!/bin/bash
# 2026-09-21 用户要求：
#   ① 出现云端（DeepSeek）用量 → 必须在当时会话中说明
#   ② 游戏本算力不可用 → 也必须在当时会话中说明（因为链已改为 游戏本 → 云端，没有 Mac 层）
# 机制：每 5 分钟检测，写 ~/.dsh/hindsight-cloud-notice.flag（会话读取）/ .log（留痕）；无提示则清空 flag。
set -u
FLAG="$HOME/.dsh/hindsight-cloud-notice.flag"; LOG="$HOME/.dsh/hindsight-cloud-notice.log"
DLOG="$HOME/.hindsight/profiles/coding-agent.log"
EP="${LAPTOP_ENDPOINT:-http://10.10.10.25:11434/api/version}"   # 可用环境变量覆盖，便于自测
TMP="$(mktemp)"

# ① 游戏本算力可用性
if ! curl -s -m 4 -o /dev/null "$EP" 2>/dev/null; then
  N=$(grep -a "LLM member 0 (ollama/qwen3:8b) failed" "$DLOG" 2>/dev/null | tail -80 | grep -ac "$(date -v-10M '+%Y-%m-%d %H:%M' | cut -c1-13)" || echo 0)
  echo "⚠️ 游戏本算力不可用（$EP 无响应；近10分钟同类失败约 ${N} 次）→ 记忆处理只能走云端" >> "$TMP"
fi

# ② 云端（DeepSeek）调用检测
python3 - >> "$TMP" 2>/dev/null <<'PY'
import json,urllib.request,urllib.parse,datetime
TZ=datetime.timezone(datetime.timedelta(hours=8)); now=datetime.datetime.now(TZ)
rows=[]; cost=0.0
for b in ["coding-agent::harness","coding-agent::life","coding-agent::learning","coding-agent::web","coding-agent::ecas"]:
    try: d=json.load(urllib.request.urlopen("http://127.0.0.1:9077/v1/default/banks/%s/llm-requests?limit=60"%urllib.parse.quote(b),timeout=15))
    except Exception: continue
    for i in d.get("items",[]):
        try: t=datetime.datetime.fromisoformat(i["started_at"].replace("Z","+00:00")).astimezone(TZ)
        except Exception: continue
        if (now-t).total_seconds()>600: continue
        if (i.get("provider") or "")!="deepseek": continue
        tin=i.get("input_tokens") or 0; tc=i.get("cached_tokens") or 0; tout=i.get("output_tokens") or 0
        cost += max(tin-tc,0)/1e6*2 + tc/1e6*0.5 + tout/1e6*8
        rows.append((t.strftime("%H:%M"), (i.get("scope") or "")[:20]))
if rows:
    print("⚠️ hindsight 云端用量：最近10分钟 %d 次 ≈¥%.3f | 最近: %s" % (len(rows), cost, "; ".join("%s %s"%r for r in rows[:4])))
PY

if [ -s "$TMP" ]; then
  { echo "[$(date '+%F %T')]"; cat "$TMP"; } | tr '\n' ' ' >> "$LOG"; echo >> "$LOG"
  cp "$TMP" "$FLAG"
else
  : > "$FLAG"
fi
rm -f "$TMP"
