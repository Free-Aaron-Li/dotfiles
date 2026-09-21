#!/bin/bash
# 2026-09-21 用户要求：出现云端（DeepSeek）用量时，必须在当时会话中说明。
# 机制：每 5 分钟检查各 bank 最近 10 分钟的调用；若有 provider=deepseek 的调用，
#       写入 ~/.dsh/hindsight-cloud-notice.flag（供会话读取并当场说明）与 .log（留痕）；无则清空 flag。
set -u
FLAG="$HOME/.dsh/hindsight-cloud-notice.flag"; LOG="$HOME/.dsh/hindsight-cloud-notice.log"; TMP="$(mktemp)"
python3 - > "$TMP" 2>/dev/null <<'PY'
import json,urllib.request,urllib.parse,datetime,os
TZ=datetime.timezone(datetime.timedelta(hours=8)); now=datetime.datetime.now(TZ)
banks=["coding-agent::harness","coding-agent::life","coding-agent::learning","coding-agent::web","coding-agent::ecas"]
rows=[]; cost=0.0
for b in banks:
    try:
        d=json.load(urllib.request.urlopen("http://127.0.0.1:9077/v1/default/banks/%s/llm-requests?limit=60"%urllib.parse.quote(b),timeout=15))
    except Exception: continue
    for i in d.get("items",[]):
        try: t=datetime.datetime.fromisoformat(i["started_at"].replace("Z","+00:00")).astimezone(TZ)
        except Exception: continue
        if (now-t).total_seconds()>600: continue
        if (i.get("provider") or "")!="deepseek": continue
        tin=i.get("input_tokens") or 0; tc=i.get("cached_tokens") or 0; tout=i.get("output_tokens") or 0
        cost += max(tin-tc,0)/1e6*2 + tc/1e6*0.5 + tout/1e6*8
        rows.append((t.strftime("%H:%M"), (i.get("scope") or "")[:22], tin, tout))
if rows:
    print("⚠️ hindsight 云端用量：最近10分钟 %d 次 ≈¥%.3f | 最近: %s" % (
        len(rows), cost, "; ".join("%s %s" % (r[0], r[1]) for r in rows[:4])))
PY
if grep -q "云端用量" "$TMP" 2>/dev/null; then
  msg=$(cat "$TMP"); echo "[$(date '+%F %T')] $msg" >> "$LOG"; echo "$msg" > "$FLAG"
else
  : > "$FLAG"
fi
rm -f "$TMP"
