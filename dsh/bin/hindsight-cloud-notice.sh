#!/bin/bash
# ═══════════════════════════════════════════════════════════════════════════
# hindsight 云端静默闸门 + 花费硬帽
#   2026-09-21 先生要求：① 出现云端（DeepSeek）用量 → 必须在当时会话中说明
#                        ② 游戏本算力不可用 → 也必须在当时会话中说明
#   2026-09-23 先生更正：日常汇报**只报「本地算力是否在运行」**，不要算钱
#                        （balance/花费由 dsh-cost-meter 插件负责）
#   2026-09-26 先生新规（本文件重写的原因）：
#      ★ 静默情况完全杜绝：本地不可用 → 云端回落，必须每次点名（flag 必写、会话当轮说明）
#      ★ 硬帽：非计划云端（回落）单次连续 episode 累计 ≥ ¥5，或单条调用 ≥ ¥5
#              → 立即停 hindsight daemon（记忆处理暂停，队列在 DB 不丢）
#              → 写 ~/.dsh/hindsight-cloud-hardstop（route.sh 不再自动拉起，等人工确认）
#      ★ 硬帽仅针对 hindsight；触发时**需要报出金额**（这是唯一允许报钱的场景）
#   2026-09-26 先生令「一起改」（修 finance 云端回落误报）：
#      a 探针改三次方：6s × 3（间隔 2s），全败才判不可达；且需连续 2 个周期才升级为点名
#      b 文案以事实为准：只有 daemon 真出现 provider=deepseek 调用才说「回落云端」(finance)；
#        否则只报「本地抖动 → 本机重试、无兜底成员（非云端）」(kagemusha)
#      c 探针确认失败即自动清 daemon 连接池（rate-limit 10 分钟）
# 机制：launchd com.user.hindsight-cloud-notice 每 60 秒跑一次
#   ~/.dsh/hindsight-cloud-notice.flag       始终写当前状态（会话每轮读取后如实报出）
#   ~/.dsh/hindsight-cloud-notice.log        异常/云端用量留痕
#   ~/.dsh/hindsight-cloud-state.json        回落窗口、当日云端账目
#   ~/.dsh/hindsight-cloud-spend.log         历史 episode/回落窗口的花费流水
#   ~/.dsh/hindsight-cloud-hardstop          ★ 硬停标记（存在 = daemon 不得自动恢复）
#   ~/.dsh/hindsight-cloud-hardstop.md       给先生看的硬停说明与恢复步骤
# 可覆盖参数（环境变量）：CAP_UNPLANNED / CAP_SINGLE / CAP_PLANNED_DAILY / STORM / LAPTOP_ENDPOINT
# ═══════════════════════════════════════════════════════════════════════════
set -u
FLAG="$HOME/.dsh/hindsight-cloud-notice.flag"
LOG="$HOME/.dsh/hindsight-cloud-notice.log"
STATE="$HOME/.dsh/hindsight-cloud-state.json"
SPENDLOG="$HOME/.dsh/hindsight-cloud-spend.log"
HARD="$HOME/.dsh/hindsight-cloud-hardstop"
HARDLOG="$HOME/.dsh/hindsight-cloud-hardstop.logged"
HARDMD="$HOME/.dsh/hindsight-cloud-hardstop.md"
DLOG="$HOME/.hindsight/profiles/coding-agent.log"
API="${HINDSIGHT_API_BASE:-http://127.0.0.1:9077/v1/default/banks}"
CAP_UNPLANNED="${CAP_UNPLANNED:-5.00}"        # 非计划云端（本地回落）单次 episode 上限 ¥
CAP_SINGLE="${CAP_SINGLE:-5.00}"              # 单条调用上限 ¥
CAP_PLANNED_DAILY="${CAP_PLANNED_DAILY:-0}"   # 计划内云端（reflect/consolidation）日上限；0 = 只告警不硬停
STORM="${STORM:-150}"                         # 近 10 分钟云端调用次数风暴阈值
EP="${LAPTOP_ENDPOINT:-http://10.10.10.13:11434/api/version}"
PS_EP="${EP%/api/version}/api/ps"
TMP="$(mktemp)"; MSGF="$(mktemp)"; STATEF="$(mktemp)"; NOTE=0; LOCALOK=0
# ★ a：探针三次方（单次 6s、最多 3 次、间隔 2s）+ 连续 EP_CONFIRM 个周期才认「不可用」
EP_TIMEOUT="${EP_TIMEOUT:-6}"; EP_RETRY="${EP_RETRY:-3}"; EP_GAP="${EP_GAP:-2}"; EP_CONFIRM="${EP_CONFIRM:-2}"
probe_local() {   # 同一轮内重试：任一次成功即视为可达
  local i
  for i in $(seq 1 "$EP_RETRY"); do
    curl -s -m "$EP_TIMEOUT" -o /dev/null "$EP" 2>/dev/null && return 0
    [ "$i" -lt "$EP_RETRY" ] && sleep "$EP_GAP"
  done
  return 1
}
STREAK_OLD=$(python3 -c 'import json,sys;v=json.load(open(sys.argv[1])).get("probe_fail_streak",0);print(int(v or 0))' "$STATE" 2>/dev/null || echo 0)
STREAK_OLD=$(printf '%s' "${STREAK_OLD:-0}" | head -1 | tr -dc '0-9'); STREAK_OLD=${STREAK_OLD:-0}
STREAK=0; FAIL_CONFIRMED=0

# ① 本地算力（游戏本）：可达？有模型驻留（驻留 = 真的在算）？
if probe_local; then
  LOCALOK=1; STREAK=0
  PSOUT=$(curl -s -m 4 "$PS_EP" 2>/dev/null)
  if printf '%s' "$PSOUT" | grep -q '"name"'; then
    MODEL=$(printf '%s' "$PSOUT" | grep -o '"name":"[^"]*"' | head -1 | cut -d'"' -f4)
    echo "本地算力：✅ 正在运行（游戏本可达；模型驻留 ${MODEL:-?}）" >> "$TMP"
  else
    echo "本地算力：🟡 服务在跑但空闲（游戏本可达；无模型驻留）" >> "$TMP"
  fi
else
  # grep -c 无匹配时返回 1，`|| echo 0` 会再加一行 → 先 tr 兜住
  N=$(grep -a "LLM member 0 (ollama/qwen3:8b) failed" "$DLOG" 2>/dev/null | tail -80 | grep -ac "$(date -v-10M '+%Y-%m-%d %H:%M' | cut -c1-13)" || true)
  N=$(printf '%s' "${N:-0}" | head -1 | tr -dc '0-9'); N=${N:-0}
  STREAK=$((STREAK_OLD + 1))
  if [ "$STREAK" -ge "$EP_CONFIRM" ]; then
    FAIL_CONFIRMED=1; NOTE=1
    echo "本地算力：❌ 未运行（连续 ${STREAK} 个周期探针失败 ≥ ${EP_CONFIRM}；游戏本 $EP 无响应；近10分钟同类失败约 ${N} 次）" >> "$TMP"
    echo "🚨 本地不可用 → daemon 正在本机重试；当前无兜底成员（Mac ollama 已按令停用、LLM_1 已删除，2026-09-27）⇒ 重试 3 次后任务转 failed（非云端）。只有 daemon 真出现 deepseek 调用才算云端（见下方云端账目）" >> "$TMP"
  else
    echo "本地算力：🟡 探针失败第 ${STREAK}/${EP_CONFIRM} 周期（疑似瞬时抖动，未确认不可用；游戏本 ${EP}；近10分钟同类失败约 ${N} 次）" >> "$TMP"
  fi
fi
# 安静时段 / 游戏模式：已知情的有计划云端窗口
[ -f "$HOME/.dsh/laptop-quiet-until" ] && echo "🌙 安静时段标记：$(head -1 "$HOME/.dsh/laptop-quiet-until" 2>/dev/null | tr -d '\r')（route.sh 会停 daemon：记忆处理暂停，非云端，已知情）" >> "$TMP"
[ -f "$HOME/.dsh/laptop-game-pause.flag" ] && echo "🎮 游戏模式暂停标记：$(head -1 "$HOME/.dsh/laptop-game-pause.flag" 2>/dev/null | tr -d '\r')（route.sh 降级走本机 Mac qwen3-4b-16k，非云端，已知情）" >> "$TMP"

# ② 云端账目：近 10 分钟用量 / 非计划回落 episode / 计划内当日累计 / 硬帽判定
LOCALOK="$LOCALOK" FAIL_CONFIRMED="$FAIL_CONFIRMED" PROBE_STREAK="${STREAK:-0}" EP_CONFIRM="${EP_CONFIRM:-2}" python3 - "$MSGF" "$STATEF" "$STATE" "$SPENDLOG" "$API" "$CAP_UNPLANNED" "$CAP_SINGLE" "$CAP_PLANNED_DAILY" "$STORM" <<'PY'
import json,urllib.request,urllib.parse,datetime,sys,os
MSGF,STATEF,STATE,SPENDLOG,API=sys.argv[1:6]
CAP_U,CAP_S,CAP_P,STORM=float(sys.argv[6]),float(sys.argv[7]),float(sys.argv[8]),int(sys.argv[9])
TZ=datetime.timezone(datetime.timedelta(hours=8)); now=datetime.datetime.now(TZ)
PIN,PCACHE,POUT=2.0,0.5,8.0        # 价格口径：miss ¥2/M 入、cache ¥0.5/M、出 ¥8/M
GAP=1800                            # 连续云端 episode 的间隔阈值
UNPLANNED={"retain_extract_facts","retain","retain_extract"}
BANKS=["coding-agent::harness","coding-agent::life","coding-agent::learning","coding-agent::web","coding-agent::ecas"]
def load(p):
    try: return json.load(open(p))
    except Exception: return {}
state=load(STATE)
localok=os.environ.get("LOCALOK","0")=="1"
failconf=os.environ.get("FAIL_CONFIRMED","0")=="1"   # ★ a：连续 ≥EP_CONFIRM 周期才认「本地不可用」
streak=int(os.environ.get("PROBE_STREAK","0") or 0)
epc=int(os.environ.get("EP_CONFIRM","2") or 2)   # ★ 清池：掉线跃迁只清一次，避免持续掉线时反复 kick
local_eff=localok or not failconf                    # 未确认的瞬时抖动不算本地不可用（不开回落窗口）

# ── 回落窗口：本地不可用即开始，恢复即结束（窗口内任何云端调用都算非计划）
fb=state.get("fallback_since"); fb_new=False
if not local_eff and not fb:
    fb=now.isoformat(); state["fallback_since"]=fb; fb_new=True
    open(SPENDLOG,"a").write("[%s] 🚨 本地算力不可用 → 开始云端回落窗口（非计划）\n"%now.strftime("%F %T"))
if local_eff and fb:
    state.setdefault("fallback_windows",[]).append({"start":fb,"end":now.isoformat()})
    state["fallback_windows"]=state["fallback_windows"][-20:]
    state.pop("fallback_since",None); fb=None
wins=state.get("fallback_windows",[])
def in_fallback(t):
    if fb and t>=datetime.datetime.fromisoformat(fb): return True
    for w in wins:
        try: s=datetime.datetime.fromisoformat(w["start"]); e=datetime.datetime.fromisoformat(w["end"])
        except Exception: continue
        if s<=t<=e: return True
    return False

# ── 抓取云端账目（按行 id 去重累计：daemon 重启或接口保留窗口缩短都不会丢账）
rows=[]
for b in BANKS:
    off=0
    while off<600:
        try:
            d=json.load(urllib.request.urlopen("%s/%s/llm-requests?limit=200&offset=%d"%(API,urllib.parse.quote(b),off),timeout=15))
        except Exception:
            break
        items=d.get("items",[])
        if not items: break
        for i in items:
            if (i.get("provider") or "")!="deepseek": continue
            if (i.get("status") or "")!="success": continue
            try: t=datetime.datetime.fromisoformat(i["started_at"].replace("Z","+00:00")).astimezone(TZ)
            except Exception: continue
            it=i.get("input_tokens") or 0; ot=i.get("output_tokens") or 0; ct=i.get("cached_tokens") or 0
            rows.append({"id":i.get("id") or "","t":t,
                         "c":(it-ct)/1e6*PIN+ct/1e6*PCACHE+ot/1e6*POUT,
                         "scope":i.get("scope") or "?","bank":b,"in":it,"out":ot})
        off+=200
rows.sort(key=lambda r:r["t"])
recent=[r for r in rows if (now-r["t"]).total_seconds()<=600]

counted=state.get("counted",{})          # id -> [t_iso, cost, unplanned(0/1)]
ep=state.get("unplanned_episode") or {}
day=state.get("daily") or {}
today=now.strftime("%F")
if day.get("date")!=today:
    day={"date":today,"planned_cost":0.0,"planned_calls":0,"unplanned_cost":0.0,"unplanned_calls":0}
newmax=0.0; new_unp=0
for r in rows:
    if not r["id"] or r["id"] in counted: continue
    unp=(r["scope"] in UNPLANNED) or in_fallback(r["t"])
    counted[r["id"]]=[r["t"].isoformat(),round(r["c"],6),1 if unp else 0]
    if (now-r["t"]).total_seconds()>7200: continue      # 老行只登记去重，不进当日/本期账
    newmax=max(newmax,r["c"])
    if unp:
        new_unp+=1
        if r["t"].strftime("%F")==today:
            day["unplanned_cost"]+=r["c"]; day["unplanned_calls"]+=1
        if ep and (r["t"]-datetime.datetime.fromisoformat(ep["end"])).total_seconds()<=GAP:
            ep["end"]=r["t"].isoformat(); ep["calls"]+=1; ep["cost"]=round(ep["cost"]+r["c"],6)
            ep["scopes"]=sorted(set(ep.get("scopes",[])+[r["scope"]]))
        else:
            if ep:
                open(SPENDLOG,"a").write("[%s] 🚨 非计划云端 episode 结束：%d 次 ≈¥%.2f（%s → %s）scope=%s\n"%(
                    now.strftime("%F %T"),ep["calls"],ep["cost"],ep["start"][:16],ep["end"][:16],",".join(ep.get("scopes",[]))))
            ep={"start":r["t"].isoformat(),"end":r["t"].isoformat(),"calls":1,"cost":round(r["c"],6),"scopes":[r["scope"]]}
    else:
        if r["t"].strftime("%F")==today:
            day["planned_cost"]+=r["c"]; day["planned_calls"]+=1
if ep and (now-datetime.datetime.fromisoformat(ep["end"])).total_seconds()>GAP:
    open(SPENDLOG,"a").write("[%s] ✅ 非计划云端 episode 关闭：%d 次 ≈¥%.2f（%s → %s）\n"%(
        now.strftime("%F %T"),ep["calls"],ep["cost"],ep["start"][:16],ep["end"][:16]))
    ep={}
if len(counted)>2000:
    keep=list(counted.keys())[-2000:]
    counted={k:counted[k] for k in keep}
state["counted"]=counted
state["daily"]=day
if ep: state["unplanned_episode"]=ep
else: state.pop("unplanned_episode",None)

ucost=ep.get("cost",0.0); ucount=ep.get("calls",0)
pday=day["planned_cost"]; pdayn=day["planned_calls"]
hard=[]; warn=[]
if ucost>=CAP_U and ucount>0: hard.append("非计划云端（回落）episode %d 次 ≈¥%.2f ≥ ¥%.2f"%(ucount,ucost,CAP_U))
if newmax>=CAP_S and newmax>0: hard.append("单条调用 ≈¥%.2f ≥ ¥%.2f"%(newmax,CAP_S))
if len(recent)>STORM: hard.append("近10分钟 %d 次 ≥ %d（疑似重试风暴）"%(len(recent),STORM))
if CAP_P>0 and pday>=CAP_P: hard.append("计划内云端当日 ≈¥%.2f ≥ ¥%.2f"%(pday,CAP_P))
# retain 回落 = daemon HTTP 连接池陈旧的典型症状（技能 §连接池陈旧）→ 自动清池（10 分钟最多一次）
try: last_fix=datetime.datetime.fromisoformat(state.get("last_pool_fix",""))
except Exception: last_fix=None
# ★ c：清池自愈（先生 2026-09-26 18:14 令）。只有两种情形该清池：
#   ① 本地可达，但近 10 分钟又冒出新云端调用 → 连接池陈旧的典型症状（10 分钟最多一次）
#   ② 本地探针刚刚被确认不可用（streak 恰好 == EP_CONFIRM 的那一次跃迁）→ 只清这一次；
#      持续掉线时 streak 继续增长 ⇒ 不再 kick，避免每 10 分钟重启 daemon 打断在跑的 retain/consolidation
rateok=(last_fix is None or (now-last_fix).total_seconds()>600)
pf_cloud=bool(localok and new_unp>0 and rateok)
pf_offline=bool(failconf and streak==epc)
poolfix=bool(not hard and (pf_cloud or pf_offline))
if poolfix: state["last_pool_fix"]=now.isoformat()

msg=[]
if recent:
    msg.append("⚠️ 近10分钟 %d 次调用走了云端（DeepSeek）：%s"%(len(recent),"; ".join("%s %s"%(r["t"].strftime("%H:%M"),r["scope"][:18]) for r in recent[:4])))
if ucount:
    msg.append("🚨 非计划云端（本地不可用回落）本次连续 %d 次 ≈¥%.2f（起 %s；scope：%s）；今日累计 %d 次 ≈¥%.2f"%(
        ucount,ucost,ep["start"][11:16],", ".join(s[:22] for s in ep.get("scopes",[])[:4]),day["unplanned_calls"],day["unplanned_cost"]))
if pday>0:
    msg.append("%s计划内云端今日累计 ≈¥%.2f（%d 次）"%("⚠️ " if pday>=5 else "💰 ",pday,pdayn))
if not recent and ucount==0 and pday==0:
    msg.append("（接口当前无云端调用记录）")
if poolfix:
    if pf_offline:
        msg.append("🔧 本地已被确认不可用 → 清一次 daemon 连接池（kickstart -k）；本次掉线只清这一次，不反复重启")
    else:
        msg.append("🔧 本地可达但仍有新云端调用（daemon 连接池陈旧的典型症状）→ 已请求清池 kickstart daemon")
if hard:
    msg.append("🔴 触发云端硬帽：" + "；".join(hard) + " → 立即停 daemon（需人工确认后恢复）")
open(MSGF,"w").write("\n".join(msg))
state["last_run"]=now.isoformat(); state["last_local_ok"]=localok
state["probe_fail_streak"]=streak; state["probe_fail_confirmed"]=failconf
json.dump(state,open(STATE,"w"),ensure_ascii=False,indent=1)
json.dump({"hard":bool(hard),"hard_reason":"；".join(hard),"recent10":len(recent),"poolfix":poolfix,
           "ucost":round(ucost,4),"ucalls":ucount,"pday":round(pday,4),"pday_calls":pdayn,
           "single_max":round(newmax,4),"episode_start":ep.get("start","")[:16],
           "scopes":ep.get("scopes",[]),"fb_new":fb_new,"failconf":failconf,
           "probe_streak":streak,"poolfix_offline":pf_offline,"poolfix_cloud":pf_cloud},open(STATEF,"w"),ensure_ascii=False)
PY
if [ -s "$MSGF" ]; then { cat "$MSGF"; echo; } >> "$TMP"; NOTE=1; fi

# ②b 非计划回落 → 立刻桌面通知（只在回落窗口开启那一次；安静时段/游戏模式属已知情计划云端，不打扰）
PLANNED_WINDOW=0
[ -f "$HOME/.dsh/laptop-quiet-until" ] && PLANNED_WINDOW=1
[ -f "$HOME/.dsh/laptop-game-pause.flag" ] && PLANNED_WINDOW=1
FBNEW=$(python3 -c 'import json,sys;print(1 if json.load(open(sys.argv[1])).get("fb_new") else 0)' "$STATEF" 2>/dev/null || echo 0)
if [ "$FBNEW" = "1" ] && [ "$PLANNED_WINDOW" = "0" ]; then
  # ★ b：先核实 daemon 是否真有云端调用，再决定说「云端」还是「本地兜底」
  CF_UNP=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(1 if (d.get("ucalls",0) or d.get("recent10",0)) else 0)' "$STATEF" 2>/dev/null || echo 0)
  if [ "$CF_UNP" = "1" ]; then
    "$HOME/.files/dsh/bin/lib/notify.sh" alert "云端回落（已核实云端调用）" "游戏本不可达 → daemon 已真产生云端（DeepSeek）调用（非计划，计入 ¥5 硬帽）" --component cloud-notice --persona finance --points "游戏本 ollama 连续 ${EP_CONFIRM} 周期不可达；daemon 已出现 provider=deepseek 新调用；计入 ¥5 硬帽" --cause "远端 $EP 连续 ${EP_CONFIRM} 周期无响应，且 daemon llm-requests 出现 provider=deepseek 新调用" --advice "尽快让游戏本恢复本地算力；回落期间每 60s 点名一次" >/dev/null 2>&1
  else
    "$HOME/.files/dsh/bin/lib/notify.sh" alert "本地算力抖动（非云端）" "游戏本算力不可达 → daemon 在本机重试；无兜底成员（Mac ollama 已停用、LLM_1 已删除）⇒ 重试 3 次后任务转 failed（非云端）" --component cloud-notice --persona kagemusha --points "游戏本 ollama 连续 ${EP_CONFIRM} 周期探针失败；未发现任何云端调用；无兜底成员可降级" --cause "远端 $EP 连续 ${EP_CONFIRM} 周期无响应（多为本地 ollama 掐空闲连接/连接池陈旧）" --advice "已自动请求清池；若持续不可用再查游戏本 ollama 与显存守护（或按需恢复兜底成员）" >/dev/null 2>&1
  fi
fi

# ③ 硬帽 → 停 daemon（route.sh 见 hardstop 标记不再自动拉起）
HARDNOW=$(python3 -c 'import json,sys;print(1 if json.load(open(sys.argv[1]))["hard"] else 0)' "$STATEF" 2>/dev/null || echo 0)
if [ "$HARDNOW" = "1" ]; then
  UCOST=$(python3 -c 'import json,sys;print("%.2f"%json.load(open(sys.argv[1]))["ucost"])' "$STATEF" 2>/dev/null || echo "?")
  UCALLS=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["ucalls"])' "$STATEF" 2>/dev/null || echo "?")
  REC10=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["recent10"])' "$STATEF" 2>/dev/null || echo "?")
  SMAX=$(python3 -c 'import json,sys;print("%.2f"%json.load(open(sys.argv[1]))["single_max"])' "$STATEF" 2>/dev/null || echo "?")
  REASON=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["hard_reason"])' "$STATEF" 2>/dev/null || echo "?")
  launchctl disable "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
  launchctl bootout  "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1
  {
    echo "time: $(date '+%F %T')"
    echo "reason: $REASON"
    echo "unplanned_cost_yuan: $UCOST (calls $UCALLS)"
    echo "single_call_max_yuan: $SMAX"
    echo "cloud_calls_last_10min: $REC10"
  } > "$HARD"
  rm -f "$HARDLOG"
  cat > "$HARDMD" <<EOF
# 🔴 hindsight 云端硬帽已触发

- 时间：$(date '+%F %T')
- 触发条件：$REASON
- 非计划云端（本地不可用回落）累计：¥$UCOST / $UCALLS 次
- 单条调用最高：¥$SMAX
- 近 10 分钟云端调用：$REC10 次

## 已执行

- \`launchctl disable + bootout gui/$(id -u)/com.user.hindsight.daemon\`（记忆处理暂停；待处理数据仍在数据库里，不会丢）
- 写入硬停标记 \`~/.dsh/hindsight-cloud-hardstop\` → \`hindsight-route.sh\` 不再自动拉起 daemon

## 恢复步骤（确认后再执行）

\`\`\`
rm -f ~/.dsh/hindsight-cloud-hardstop ~/.dsh/hindsight-cloud-hardstop.logged
launchctl enable   gui/$(id -u)/com.user.hindsight.daemon
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.user.hindsight.daemon.plist
\`\`\`

花费流水见 \`~/.dsh/hindsight-cloud-spend.log\`。
EOF
  python3 "$HOME/env/dsh/scripts/security/audit-log.py" \
    "Hindsight 云端硬帽触发" "com.user.hindsight.daemon" \
    "hindsight-cloud-notice.sh 每 60s 判定（CAP_UNPLANNED=$CAP_UNPLANNED / CAP_SINGLE=${CAP_SINGLE}）" \
    "已 disable+bootout daemon，写 ~/.dsh/hindsight-cloud-hardstop" \
    "${REASON}；非计划云端 ≈¥$UCOST / $UCALLS 次；单条最高 ≈¥${SMAX}；近10分钟 $REC10 次" >> "$LOG" 2>&1
  echo "🔴 已硬停 hindsight daemon（详见 ~/.dsh/hindsight-cloud-hardstop.md）—— 人工确认后方可恢复" >> "$TMP"
  "$HOME/.files/dsh/bin/lib/notify.sh" critical "云端硬帽" "已触发 ¥5 云端硬帽：hindsight daemon 已停，需人工确认后恢复" --component cloud-notice --points "非计划云端消费触顶 ¥5；已停 hindsight daemon；仅本场景允许报金额" --cause "云端回落累计消费达到单次 episode 上限（≥¥5）或单条调用 ≥¥5" --advice "人工确认后 rm -f ~/.dsh/hindsight-cloud-hardstop 并 bootstrap daemon" >/dev/null 2>&1
  NOTE=1
fi

# ④ retain 回落 → 清 daemon 连接池（技能 §连接池陈旧；rate-limit 见 python 侧 10 分钟）
POOLFIX=$(python3 -c 'import json,sys;print(1 if json.load(open(sys.argv[1])).get("poolfix") else 0)' "$STATEF" 2>/dev/null || echo 0)
if [ "$POOLFIX" = "1" ]; then
  if launchctl kickstart -k "gui/$(id -u)/com.user.hindsight.daemon" >/dev/null 2>&1; then
    echo "🔧 已清 hindsight daemon 连接池（kickstart -k）：因探针确认失败/retain 出现新云端调用（连接池陈旧典型症状）" >> "$TMP"
  else
    echo "🔧 清池未成功 → 建议手动：launchctl kickstart -k gui/$(id -u)/com.user.hindsight.daemon" >> "$TMP"
  fi
  NOTE=1
fi

cp "$TMP" "$FLAG"                      # 标志始终反映当前状态
if [ "$NOTE" = "1" ]; then             # 仅异常/云端用量写日志
  { echo "[$(date '+%F %T')]"; cat "$TMP"; } | tr '\n' ' ' >> "$LOG"; echo >> "$LOG"
fi
rm -f "$TMP" "$MSGF" "$STATEF"
