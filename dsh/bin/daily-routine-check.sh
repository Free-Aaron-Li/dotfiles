#!/bin/bash
# ============================================================
# 每日例行检查：总结缺失检测 + 报告状态 —— 2026-09-05
# 用户全局约定：每天 11:30 总结昨日/当日 → 全局记忆 → 滴答梳理
#              总结成品位置（2026-09-11 起）：~/env/dsh/summaries/YYYY-MM/YYYY-MM-DD.md
#              每天首个会话汇报（插件更新 + mole + 总结状态）
# 机制：launchd 11:30 运行本脚本 → 生成 ~/.dsh/daily-routine.md
#      （含：昨日总结缺失? 今日已总结? 插件/mole 报告状态）
#      每次会话开始 agent 读 daily-routine.md + 各 pending 标记 → 汇报
# ============================================================
set -uo pipefail
# 总结留痕位置（2026-09-11 起）：成品总结 = ~/env/dsh/summaries/YYYY-MM/YYYY-MM-DD.md
SUM_DIR="$HOME/env/dsh/summaries"
# 工作区原始记忆（回退口径）
MEM_DIRS=("$HOME/env/harness/.memsearch/memory" "$HOME/env/life/.memsearch/memory")
ROUTINE="$HOME/.dsh/daily-routine.md"
TODAY=$(date '+%Y-%m-%d')
YESTERDAY=$(date -v-1d '+%Y-%m-%d' 2>/dev/null || date -d yesterday '+%Y-%m-%d' 2>/dev/null || date '+%Y-%m-%d')
NOW=$(date '+%H:%M')

{
    echo "# 每日例行状态：$TODAY $NOW"
    echo ""
    echo "## 📝 总结状态"
} > "$ROUTINE"

# 总结判定：新位置成品文件优先，回退到工作区记忆 + 段标记（兼容历史）
has_summary() {
    local day="$1" d
    [[ -f "$SUM_DIR/${day:0:7}/$day.md" ]] && return 0
    for d in "${MEM_DIRS[@]}"; do
        [[ -f "$d/$day.md" ]] && grep -qE "工作总结|每日总结|每日工作归档" "$d/$day.md" 2>/dev/null && return 0
    done
    return 1
}

# 昨日总结检查
if has_summary "$YESTERDAY"; then
    echo "- ✅ 昨日($YESTERDAY)总结：已归档" >> "$ROUTINE"
else
    echo "- ⚠️ 昨日($YESTERDAY)总结：**缺失** → 需补录" >> "$ROUTINE"
fi

# 今日是否已有总结（晚间重复运行防重复）
if has_summary "$TODAY"; then
    echo "- ✅ 今日($TODAY)总结：已有（晚间收尾时更新即可）" >> "$ROUTINE"
else
    echo "- ⏳ 今日($TODAY)总结：未做（晚间 21:00 例行提醒）" >> "$ROUTINE"
fi

echo "" >> "$ROUTINE"
echo "## 🔄 维护状态" >> "$ROUTINE"

# 插件更新状态：报告最新段若全是 ✅/⏭️（已处理）则视为无待更新
if [[ -f "$HOME/.dsh/plugin-update-report.md" ]]; then
    LAST=$(python3 - "$HOME/.dsh/plugin-update-report.md" <<'PYX'
import sys
text = open(sys.argv[1], encoding='utf-8').read()
secs = text.split('# dsh 插件更新报告')
last = secs[-1] if len(secs) > 1 else text
print(last[-1200:])
PYX
)
    if echo "$LAST" | grep -q "全部插件已是最新"; then
        echo "- ✅ 插件：全部最新（03:00 定时检查）" >> "$ROUTINE"
    elif echo "$LAST" | grep -qE "^[- ] ✅|⏭️"; then
        echo "- ✅ 插件：最新更新已应用（见报告尾段）" >> "$ROUTINE"
    elif echo "$LAST" | grep -qE "→"; then
        echo "- 🔔 插件：有未处理更新项 → 提醒用户 dp-update --auto（手动）" >> "$ROUTINE"
    else
        echo "- 📄 插件：报告存在（见 plugin-update-report.md）" >> "$ROUTINE"
    fi
else
    echo "- ⚠️ 插件：无报告文件（定时任务未跑？）" >> "$ROUTINE"
fi

# mole sudo 待办
if [[ -f "$HOME/.dsh/mole-sudo-pending" ]]; then
    echo "- 🔐 mole：有 sudo 待办 → 提醒用户 \`sudo -v && mole-maintain --sudo\`" >> "$ROUTINE"
else
    echo "- ✅ mole：无 sudo 待办" >> "$ROUTINE"
fi

# 🧪 DSH v4 源字段补丁守卫（2026-09-25 加：防插件升级覆盖本地补丁）
GUARD_SH="$HOME/.files/dsh/bin/dsh-v4-source-guard.sh"
if [[ -x "$GUARD_SH" ]]; then
    GUARD_LINE=$("$GUARD_SH" 2>/dev/null | head -1)
    if [[ "$GUARD_LINE" == OK* ]]; then
        echo "- ✅ v4 源补丁：插件侧无裸 \`kind:'plugin'\` 构造" >> "$ROUTINE"
    else
        echo "- ❌ v4 源补丁：**插件升级覆盖了本地补丁** → \`python3 ~/.files/dsh/bin/patch_v4_plugin_sources.py --apply --profile all\` 后重启 DSH（否则新会话写 v4 会整轮失败）" >> "$ROUTINE"
    fi
else
    echo "- ⚠️ v4 源补丁：守卫脚本缺失（~/.files/dsh/bin/dsh-v4-source-guard.sh）" >> "$ROUTINE"
fi

# 🔄 重启提醒（2026-09-06 加：uptime >10 天或 WindowServer 高占用时提醒）
RESTART_HINT=""
UPTIME_DAYS=$(uptime 2>/dev/null | sed -E 's/.*up ([0-9]+) days.*/\1/' | grep -E '^[0-9]+$' || echo 0)
# WindowServer CPU 采样（ps 可用时）
WS_CPU=$(ps -eo pcpu,comm 2>/dev/null | awk '/WindowServer/ {print int($1); exit}')
if [[ "$UPTIME_DAYS" -ge 10 ]] || { [[ -n "$WS_CPU" ]] && [[ "$WS_CPU" -ge 30 ]]; }; then
    RESTART_HINT="⚠️ 建议重启：已运行 ${UPTIME_DAYS} 天"
    [[ -n "$WS_CPU" && "$WS_CPU" -ge 30 ]] && RESTART_HINT="${RESTART_HINT}，WindowServer ${WS_CPU}% CPU（桌面合成负担）"
    echo "- ${RESTART_HINT} → 找合适时机重启 Mac（launchd 服务会自动恢复）" >> "$ROUTINE"
    _RMSG="已运行 ${UPTIME_DAYS} 天"
    [[ -n "$WS_CPU" && "$WS_CPU" -ge 30 ]] && _RMSG="${_RMSG}，WindowServer ${WS_CPU}% CPU（桌面合成负担）"
    bash "$HOME/.files/dsh/bin/lib/notify.sh" warn "建议重启 Mac" "${_RMSG}；launchd 服务会自动恢复" --component daily-routine --persona anna --cause "uptime ≥10 天或 WindowServer CPU ≥30%" --advice "找合适时机重启（重启前告知 Anna 即可）" >/dev/null 2>&1 || true
else
    echo "- ✅ 系统运行健康：uptime ${UPTIME_DAYS} 天，WindowServer ${WS_CPU:-?}% CPU" >> "$ROUTINE"
fi

# 💾 磁盘余量检查（2026-09-27 加：偏满时提示）
DISK_PCT=$(df -h / 2>/dev/null | awk 'NR==2 {gsub("%","",$5); print $5}')
if [[ "$DISK_PCT" =~ ^[0-9]+$ ]]; then
    if [[ "$DISK_PCT" -ge 90 ]]; then
        echo "- 🚨 根分区已用 ${DISK_PCT}% → 立即清理" >> "$ROUTINE"
        bash "$HOME/.files/dsh/bin/lib/notify.sh" alert "磁盘将满：根分区 ${DISK_PCT}%" "立即清理 ~/.dsh（日志/会话/缓存）与 ~/Library 缓存" --component daily-routine --persona kagemusha --cause "根分区可用空间不足" --advice "先跑 log-maintain，再清理旧会话与缓存" >/dev/null 2>&1 || true
    elif [[ "$DISK_PCT" -ge 85 ]]; then
        echo "- ⚠️ 根分区已用 ${DISK_PCT}% → 留意清理" >> "$ROUTINE"
        bash "$HOME/.files/dsh/bin/lib/notify.sh" warn "磁盘余量偏低：根分区 ${DISK_PCT}%" "建议清理日志/旧会话/缓存" --component daily-routine --persona anna >/dev/null 2>&1 || true
    else
        echo "- ✅ 磁盘余量正常：根分区已用 ${DISK_PCT}%" >> "$ROUTINE"
    fi
fi

# 🔐 密钥轮换到期检查（2026-09-10 加：60 天周期，状态见 security-rotation.json）
ROT_STATE="$HOME/env/dsh/security-rotation.json"
if [[ -f "$ROT_STATE" ]]; then
    python3 - "$ROT_STATE" <<'PYEOF' >> "$ROUTINE"
import json, sys
from datetime import date
try:
    d = json.load(open(sys.argv[1]))
    nxt = date.fromisoformat(d["next_due"])
    left = (nxt - date.today()).days
    n = len(d.get("items", []))
    if left < 0:
        print(f"- 🚨 **密钥轮换已逾期 {abs(left)} 天**（应于 {nxt} 执行，共 {n} 项）→ 立即 `rotate-credential.py list`")
    elif left <= 14:
        print(f"- ⚠️ 密钥轮换临近：还剩 {left} 天（{nxt} 到期，共 {n} 项）→ 提前安排")
    else:
        print(f"- ✅ 密钥轮换：{nxt} 到期（还剩 {left} 天，共 {n} 项）")
except Exception as e:
    print(f"- ⚠️ 密钥轮换状态读取失败：{e}")
PYEOF
fi
# 2026-09-27 变化必提示：密钥轮换临近/逾期播报
if [[ -f "$ROT_STATE" ]]; then
    _ROT_LEFT=$(python3 -c 'import json,sys
from datetime import date
d=json.load(open(sys.argv[1]))
print((date.fromisoformat(d["next_due"])-date.today()).days)' "$ROT_STATE" 2>/dev/null)
    if [[ "$_ROT_LEFT" =~ ^-?[0-9]+$ ]]; then
        if [[ "$_ROT_LEFT" -le 14 ]]; then
            bash "$HOME/.files/dsh/bin/lib/notify.sh" alert "密钥轮换截止临近" "还剩 ${_ROT_LEFT} 天（状态文件 ${ROT_STATE}）" --component daily-routine --persona kagemusha --cause "60 天轮换周期即将到期" --advice "跑 rotate-credential.py list 逐项轮换" >/dev/null 2>&1 || true
        elif [[ "$_ROT_LEFT" -le 30 ]]; then
            bash "$HOME/.files/dsh/bin/lib/notify.sh" warn "密钥轮换：还剩 ${_ROT_LEFT} 天" "提前安排轮换（状态文件 ${ROT_STATE}）" --component daily-routine --persona kagemusha --advice "在到期前完成轮换" >/dev/null 2>&1 || true
        fi
    fi
fi

# 🔐🔑 密钥卷 → 钥匙串 镜像漂移检查（2026-09-27 加：先生「keys 下好多 api/token 没被存入钥匙串」）
VOLSYNC="$HOME/.files/dsh/bin/cred-keys-volume-sync.sh"
KVOL="/Volumes/keys"
if [[ -d "$KVOL" && -x "$VOLSYNC" ]]; then
    _KV_OUT=$(bash "$VOLSYNC" check 2>/dev/null); _KV_RC=$?
    # ⚠️ 计数必须用「逐字面模式」：bash 3.2 的 grep 方括号表达式按**字节**匹配，
    #    `[✗≠]` 会连 ✓ 一起命中（✗/≠/✓ 共享 E2、9C 字节）⇒ 曾把 19 项全绿的核对误报成 19 项异常。
    _KV_BAD=$(printf '%s\n' "$_KV_OUT" | grep -c -e '^✗' -e '^≠' || true)
    _KV_UNLISTED=$(cd "$KVOL" && find . -type f ! -path './.*' \
        ! -path './finance/*' ! -path './proton/*' ! -path './backup/*' \
        ! -name 'MANIFEST.sha256' ! -name 'README.md' ! -name '*.bak*' ! -name '.DS_Store' 2>/dev/null \
        | sed 's|^\./||' | sort | comm -23 - <(bash "$VOLSYNC" paths | sort) | tr '\n' ' ')
    [ "${_KV_RC:-0}" -ne 0 ] && [ "${_KV_BAD:-0}" -eq 0 ] && _KV_BAD=1
    if [[ "${_KV_BAD:-0}" -gt 0 ]]; then
        echo "- 🚨 钥匙串镜像不一致：${_KV_BAD} 项 → 跑 \`cred-keys-volume-sync.sh sync\`" >> "$ROUTINE"
        bash "$HOME/.files/dsh/bin/lib/notify.sh" alert "钥匙串镜像不一致（${_KV_BAD} 项）" "密钥卷里的凭据与钥匙串内容不同，或钥匙串缺条目" --component daily-routine --persona kagemusha --cause "密钥卷文件被修改/删除，或钥匙串条目被清理" --advice "跑 bash ~/.files/dsh/bin/cred-keys-volume-sync.sh check 看是哪几条，再 sync 补回" >/dev/null 2>&1 || true
    elif [[ -n "${_KV_UNLISTED// /}" ]]; then
        echo "- ⚠️ 密钥卷有未镜像文件：${_KV_UNLISTED}" >> "$ROUTINE"
        bash "$HOME/.files/dsh/bin/lib/notify.sh" warn "密钥卷有未镜像的凭据类文件" "${_KV_UNLISTED}" --component daily-routine --persona kagemusha --cause "新增文件没加进 keys-volume-keychain.list" --advice "加进清单后跑 cred-keys-volume-sync.sh sync" >/dev/null 2>&1 || true
    else
        echo "- ✅ 密钥卷 ⇄ 钥匙串：清单 $(grep -vc '^[[:space:]]*#' "$HOME/.files/dsh/keys-volume-keychain.list") 项全部一致，无未镜像文件" >> "$ROUTINE"
    fi
fi

# 🔎 Argo CLI 守卫（2026-11-19 加：argo-dsh 2.16.0 工作台把 CLI 路径硬编码成
#    join(HERE,'..','..','..','bin','argo') ⇒ npm 安装形态下落到
#    <profile>/node_modules/bin/argo，该目录不存在，工作台搜索页报「检索出错…ENOENT」。
#    先生 2026-11-19 裁定方案 A：CLI 副本 + 两处符号链接，本段负责每日巡查。）
ARGO_GUARD="$HOME/.files/dsh/bin/argo-cli-guard.sh"
if [[ -x "$ARGO_GUARD" ]]; then
    _AG_OUT=$(bash "$ARGO_GUARD" --check 2>&1); _AG_RC=$?
    if [[ "$_AG_RC" -eq 0 ]]; then
        echo "- ✅ Argo CLI：${_AG_OUT}" >> "$ROUTINE"
    else
        echo "- ⚠️ Argo CLI 异常（工作台会报 spawn ENOENT）：$(printf '%s' "$_AG_OUT" | head -2 | tr '\n' ' ')" >> "$ROUTINE"
        bash "$HOME/.files/dsh/bin/lib/notify.sh" warn "Argo CLI 守卫：链接失效" "argo-dsh 工作台会报「检索出错：spawn … ENOENT」" --component daily-routine --persona anna --cause "插件升级或清理删掉了 node_modules/bin/argo 链接" --advice "跑 bash ~/.files/dsh/bin/argo-cli-guard.sh --repair" >/dev/null 2>&1 || true
    fi
fi

echo "" >> "$ROUTINE"
echo "## 🤖 Hindsight 本地 AI 监测" >> "$ROUTINE"

# 1. daemon 健康
if curl -s -m 4 http://127.0.0.1:9077/health 2>/dev/null | grep -q healthy; then
    echo "- ✅ daemon：健康" >> "$ROUTINE"
else
    echo "- ❌ daemon：**不健康/未运行** → 需立即处理（launchctl kickstart com.user.hindsight.daemon）" >> "$ROUTINE"
fi

# 2. 最近 retain 路由检查（retain 必须走本地 ollama，禁 deepseek）
RET=$(curl -s -m 8 "http://127.0.0.1:9077/v1/default/banks/coding-agent::ecas/llm-requests?limit=200" 2>/dev/null | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    retains = [it for it in d.get('items', []) if it.get('operation') == 'retain']
    if not retains:
        print('NO_RETAIN')
        sys.exit()
    # 取最新一条 success retain 的路由
    latest_ok = next((it for it in retains if it.get('status') == 'success'), None)
    if not latest_ok:
        print('NO_SUCCESS')
        sys.exit()
    print(latest_ok.get('provider') + '/' + latest_ok.get('model'))
except Exception:
    print('ERR')
" 2>/dev/null)
if [[ "$RET" == "NO_RETAIN" || "$RET" == "NO_SUCCESS" ]]; then
    echo "- ⏳ retain：近期无成功记录（任务量少属正常；有失败会单独提示）" >> "$ROUTINE"
elif [[ "$RET" == "ERR" || -z "$RET" ]]; then
    echo "- ⚠️ retain：路由查询失败" >> "$ROUTINE"
elif echo "$RET" | grep -q "ollama"; then
    echo "- ✅ retain 走本地：$RET" >> "$ROUTINE"
else
    echo "- ❌ retain 走 $RET → **本地 AI 失效，烧 token！** 需排查（uv tool list / ollama / daemon 日志）" >> "$ROUTINE"
fi

# 3. 全面路由 + token 消耗检查（2026-09-05 加：防 mental model/reflect 烧钱）
ROUTE=$(curl -s -m 8 "http://127.0.0.1:9077/v1/default/banks/coding-agent::ecas/llm-requests?limit=200" 2>/dev/null | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    import datetime
    items = d.get('items', [])
    # 只看最近 30 分钟内调用（避免修复前历史记录误报）
    cutoff = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=10)).isoformat()
    items = [it for it in items if it.get('started_at','') > cutoff][:50]
    from collections import defaultdict
    hot = defaultdict(lambda: {'n':0,'tin':0})
    for it in items:
        op = it.get('operation','?')
        prov = it.get('provider')
        if op in ('retain','refresh_mental_model','mental_model_delta_ops') and prov == 'deepseek' and it.get('status') == 'success':
            hot[op]['n'] += 1
            hot[op]['tin'] += it.get('input_tokens') or 0
    if not hot:
        print('CLEAN')
    else:
        for op, a in hot.items():
            print(f'{op}:{a[\"n\"]}次/{a[\"tin\"]}tok')
except Exception:
    print('ERR')
" 2>/dev/null)
if [[ "$ROUTE" == "CLEAN" ]]; then
    echo "- ✅ 路由健康：retain/mental/reflect 近 200 条无 deepseek" >> "$ROUTINE"
elif [[ "$ROUTE" == "ERR" ]]; then
    echo "- ⚠️ 路由全面检查失败" >> "$ROUTINE"
else
    echo "- ❌ 检测到 deepseek 混用：$ROUTE → **烧 token！** 查 mental model 节流/reflect 配置" >> "$ROUTINE"
fi

# 4. 今日 deepseek token 消耗趋势（对比昨日）
DS_TODAY=$(curl -s -m 8 "http://127.0.0.1:9077/v1/default/banks/coding-agent::ecas/llm-requests/stats" 2>/dev/null | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    buckets = d.get('buckets', [])
    if buckets:
        last = buckets[-1]
        print(f\"{last.get('time','')[:10]} in={last.get('tokens',{}).get('input',0):,}\")
except Exception: pass
" 2>/dev/null)
if [[ -n "$DS_TODAY" ]]; then
    echo "- 📊 最近统计：${DS_TODAY}（input tokens，deepseek 大头；应随节流下降）" >> "$ROUTINE"
fi

# 4b. 云端花费（DSH 本体）日额告警（2026-09-29 加：平台口径当日 ¥28.67，本地此前无花费预警线）
COST_LINE=$(python3 - <<'PY' 2>/dev/null || true
import json, os, datetime
try:
    d = json.load(open(os.path.expanduser("~/.dsh/storages/cost-meter/ledger.json"), encoding="utf-8"))
    days = d.get("days", {})
    now = datetime.datetime.now()
    t = days.get(now.strftime("%Y-%m-%d")) or {}
    y = days.get((now - datetime.timedelta(days=1)).strftime("%Y-%m-%d")) or {}
    c = float(t.get("cost", 0) or 0)
    lvl = "ALERT" if c >= 30 else ("WARN" if c >= 15 else "OK")
    print("%s|%.2f|%d|%s|%s|%.2f" % (lvl, c, int(t.get("calls", 0) or 0),
          format(int(t.get("input", 0) or 0), ","), format(int(t.get("output", 0) or 0), ","),
          float(y.get("cost", 0) or 0)))
except Exception:
    pass
PY
)
if [[ -n "$COST_LINE" ]]; then
    IFS='|' read -r C_LVL C_TODAY C_CALLS C_IN C_OUT C_YEST <<< "$COST_LINE"
    case "$C_LVL" in
        ALERT)
            echo "- 🚨 云端花费（DSH 本体）：今日 ¥${C_TODAY}（${C_CALLS} 次调用，输入 ${C_IN} / 输出 ${C_OUT}）已超 ¥30 告警线；昨日 ¥${C_YEST}" >> "$ROUTINE"
            bash "$HOME/.files/dsh/bin/lib/notify.sh" alert "云端花费超线 ¥${C_TODAY}" "DSH 本体今日云端花费 ¥${C_TODAY}（${C_CALLS} 次调用）超 ¥30 告警线；昨日 ¥${C_YEST}" --component daily-routine --persona kagemusha --points "峰时＝北京时间 09:00–12:00、14:00–18:00，重活排谷时" --cause "上下文长度 × 回合数（未命中输入＋输出为主）" --advice "合并操作减少回合、工具输出先裁剪、批量改 AGENTS.md、长任务排谷时" >/dev/null 2>&1 || true
            ;;
        WARN)
            echo "- ⚠️ 云端花费（DSH 本体）：今日 ¥${C_TODAY}（${C_CALLS} 次调用）超 ¥15 提醒线；昨日 ¥${C_YEST}" >> "$ROUTINE"
            ;;
        *)
            echo "- ✅ 云端花费（DSH 本体）：今日 ¥${C_TODAY} / ${C_CALLS} 次调用（输入 ${C_IN} / 输出 ${C_OUT}），昨日 ¥${C_YEST}" >> "$ROUTINE"
            ;;
    esac
    echo "- 💰 账目出口（先生 2026-09-30 令）：云端花费明细不再写进每日总结，见财务日报 ~/env/life/finance/reports/$(date +%F)-daily.md 的「☁️ 云端 API 花费」节。" >> "$ROUTINE"
fi

# 5. 二进制存在性（防 uv cache 被清事故重演）
if [[ -x "$HOME/.local/bin/hindsight-api" ]]; then
    echo "- ✅ hindsight-api 二进制：就位（~/.local/bin）" >> "$ROUTINE"
else
    echo "- ❌ hindsight-api 二进制缺失 → 需 uv tool install hindsight-api" >> "$ROUTINE"
fi

# 6. 上游适配监测（2026-09-25 先生指令：fork 只是权宜，上游可行就切回原插件）
#    基线 = 0.7.0（本机装它时撞过 format v4 message requires a producer-owned source kind）
HZ_UP=$(curl -s -m 10 "https://registry.npmjs.org/@vectorize-io%2Fhindsight-coding-agents/latest" 2>/dev/null | python3 -c "import sys,json;print(json.load(sys.stdin).get('version',''))" 2>/dev/null)
HZ_NOW=$(python3 -c "
import json
try:
    d = json.load(open('$HOME/.dsh/profiles/web/package.json'))['dependencies']
    hit = [k for k in d if 'hindsight-coding-agents' in k]
    print(','.join(hit) if hit else '未装')
except Exception:
    print('未知')" 2>/dev/null)
if [[ -n "$HZ_UP" ]]; then
    HZ_NEWER=$(python3 -c "
import re
def p(v):
    m = re.match(r'^(\d+)\.(\d+)\.(\d+)', v or '')
    return tuple(int(x) for x in m.groups()) if m else None
a, b = p('$HZ_UP'), p('0.7.0')
print('YES' if a and b and a > b else 'NO')" 2>/dev/null)
    if [[ "$HZ_NEWER" == "YES" ]]; then
        echo "- 🔄 **上游 hindsight 已发 ${HZ_UP}**（本机现用 fork：${HZ_NOW}）→ 先生指令：可评估切回原插件（先隔离验证 v4，见技能 hindsight-coding-agent）" >> "$ROUTINE"
    else
        echo "- ⏸ hindsight 上游仍为 ${HZ_UP}（未超基线 0.7.0，v4 未适配）→ 继续用 fork：${HZ_NOW}" >> "$ROUTINE"
    fi
else
    echo "- ⚠️ hindsight 上游版本查询失败（网络/注册表）" >> "$ROUTINE"
fi

# 7. 明文密钥扫描（2026-09-29 新增，防「凭据副本落在非合规区」复发）
SCAN_PY="$HOME/env/dsh/scripts/security/scan-plaintext-keys.py"
if [[ -f "$SCAN_PY" ]]; then
    SCAN_OUT=$(python3 "$SCAN_PY" 2>&1) || SCAN_RC=$?
    SCAN_RC="${SCAN_RC:-0}"
    SCAN_FPS=$(printf '%s\n' "$SCAN_OUT" | grep -E '^[[:space:]]+fp=' | awk '{print $1}' | sed 's/^fp=//' | paste -sd, - 2>/dev/null)
    SCAN_N=$(printf '%s\n' "$SCAN_OUT" | sed -n 's/^✗ 命中 \([0-9]*\) 个不同值.*/\1/p' | head -1)
    SCAN_N="${SCAN_N:-0}"
    if [[ "$SCAN_RC" != "0" ]]; then
        echo "- ❌ **明文密钥副本命中 ${SCAN_N} 个值**（指纹 ${SCAN_FPS:-见扫描输出}）→ 备份后清理：\`python3 $SCAN_PY --fix\`" >> "$ROUTINE"
        _FPKEY=$(printf '%s' "$SCAN_FPS" | shasum | awk '{print $1}')
        _FPSTAMP="$HOME/.dsh/.plaintext-scan-notified"
        _LAST=""; [[ -f "$_FPSTAMP" ]] && _LAST=$(cat "$_FPSTAMP")
        if [[ "$_LAST" != "$TODAY $_FPKEY" ]]; then
            printf '%s' "$TODAY $_FPKEY" > "$_FPSTAMP"
            bash "$HOME/.files/dsh/bin/lib/notify.sh" alert "明文密钥副本（${SCAN_N} 个值）" "每日扫描在非合规区发现 sk- 型明文凭据副本（值不打印），详见 ~/.dsh/daily-routine.md" --component daily-routine --persona kagemusha --points "指纹：${SCAN_FPS:-见扫描输出}" --cause "凭据副本落在非钥匙串/非挂载卷处（违反 §5）" --advice "跑 python3 $SCAN_PY --fix 备份并脱敏，再按 §5 判定是否轮换" >/dev/null 2>&1 || true
        fi
    else
        echo "- ✅ 明文密钥扫描：非合规区 0 命中" >> "$ROUTINE"
    fi
else
    echo "- ⏭️ 明文密钥扫描：扫描器未安装（${SCAN_PY}）" >> "$ROUTINE"
fi

# 7b. 脚本体检：变量紧跟全角字符（2026-11-03 立 —— dsh-web-restart.sh 因此当场崩过）
LINT_PY="$HOME/.files/dsh/bin/lib/lint-fullwidth-var.py"
if [[ -f "$LINT_PY" ]]; then
    LINT_OUT=$(python3 "$LINT_PY" 2>&1) || LINT_RC=$?
    LINT_RC="${LINT_RC:-0}"
    LINT_N=$(printf '%s\n' "$LINT_OUT" | sed -n 's/^合计：.*中 \([0-9]*\) 处$/\1/p' | tail -1)
    LINT_N="${LINT_N:-0}"
    if [[ "$LINT_RC" != "0" ]]; then
        echo "- ❌ **脚本体检：${LINT_N} 处「变量紧跟全角字符」**（中文标点紧邻变量会被并进变量名，set -u 下当场退出）→ 跑 \`python3 ${LINT_PY} --fix\`" >> "$ROUTINE"
        printf '%s\n' "$LINT_OUT" | head -6 | sed 's/^/    - /' >> "$ROUTINE"
        bash "$HOME/.files/dsh/bin/lib/notify.sh" warn "脚本体检：${LINT_N} 处全角邻近变量" "写日志/播报句里的变量紧跟中文标点，set -u 下会 unbound variable；详见 ~/.dsh/daily-routine.md" --component daily-routine --persona kagemusha --cause "UTF-8 locale 下全角首字节被并进变量名（launchd 常是 C locale ⇒ 长期潜伏）" --advice "跑 python3 ${LINT_PY} --fix（自动备份），复跑应 0 处" >/dev/null 2>&1 || true
    else
        echo "- ✅ 脚本体检：0 处全角邻近变量" >> "$ROUTINE"
    fi
else
    echo "- ⏭️ 脚本体检：lint 未安装（${LINT_PY}）" >> "$ROUTINE"
fi

# 8. 🚫 Google Antigravity 复活哨兵（2026-09-30 加：先生明令禁用；agy 曾被重装 ⇒ 读图时弹 Google 授权页）
AGY_BIN="$HOME/.local/bin/agy"
AGY_STUB_MAX=100000   # 拒绝桩约 476 B；真身约 186 MB
AGY_ALERT=""
if [[ -f "$AGY_BIN" ]]; then
    AGY_SIZE=$(stat -f %z "$AGY_BIN" 2>/dev/null || echo 0)
    [[ "$AGY_SIZE" -gt "$AGY_STUB_MAX" ]] && AGY_ALERT="真身复活（$AGY_BIN = ${AGY_SIZE} B，应为拒绝桩）"
else
    AGY_ALERT="拒绝桩缺失（$AGY_BIN 不存在，可能是别名/重装到别处）"
fi
AGY_DIR="$HOME/.gemini/antigravity-cli"
if [[ -z "$AGY_ALERT" && -d "$AGY_DIR" ]]; then
    AGY_RUNS=$(find "$AGY_DIR" -type f -newer "$AGY_BIN" 2>/dev/null | wc -l | tr -d ' ')
    [[ "${AGY_RUNS:-0}" -gt 0 ]] && AGY_ALERT="隔离后 agy 又有运行痕迹（${AGY_RUNS} 个文件，见 ${AGY_DIR}）"
fi
if [[ -z "$AGY_ALERT" ]] && grep -qE '"antigravity-cli"[[:space:]]*:[[:space:]]*\{[^}]*"enabled"[[:space:]]*:[[:space:]]*true' "$HOME/.modsearch/config.json" 2>/dev/null; then
    AGY_ALERT="modsearch 里 antigravity-cli 又被打开（应为 enabled:false）"
fi
if [[ -n "$AGY_ALERT" ]]; then
    echo "- ❌ **Antigravity 禁用状态被破坏**：$AGY_ALERT" >> "$ROUTINE"
    _AGYKEY=$(printf '%s' "$AGY_ALERT" | shasum | awk '{print $1}')
    _AGYSTAMP="$HOME/.dsh/.agy-sentinel-notified"
    _AGYLAST=""; [[ -f "$_AGYSTAMP" ]] && _AGYLAST=$(cat "$_AGYSTAMP")
    if [[ "$_AGYLAST" != "$TODAY $_AGYKEY" ]]; then
        printf '%s' "$TODAY $_AGYKEY" > "$_AGYSTAMP"
        bash "$HOME/.files/dsh/bin/lib/notify.sh" alert "Antigravity 禁用被破坏" "$AGY_ALERT" --component daily-routine --persona kagemusha --points "先生 2026-09-30 明令禁止 Google Antigravity" --cause "agy 真身被重装/替代，或 modsearch 引擎被重新启用" --advice "把真身挪回 ~/.local/bin/agy.disabled-YYYYMMDD 并恢复拒绝桩；读图走原生 read_image（modlens 插件 2026-09-30 已卸载）" >/dev/null 2>&1 || true
    fi
else
    echo "- ✅ Antigravity 禁用状态正常（拒绝桩在位、隔离后 0 运行痕迹、modsearch 仍关闭）" >> "$ROUTINE"
fi

# 6b. 文档越界守卫（AGENTS §7，2026-11-09）
DG="$HOME/.files/dsh/bin/lib/docs-guard.sh"
if [[ -x "$DG" ]]; then
    DG_OUT=$(bash "$DG" --quiet 2>/dev/null); DG_RC=$?
    if [[ "$DG_RC" -eq 0 ]]; then
        echo "- ✅ 文档位置合规：$DG_OUT" >> "$ROUTINE"
    else
        echo "- ❌ 文档越界（应为 0）：$DG_OUT —— 清单：bash \"$DG\"" >> "$ROUTINE"
    fi
else
    echo "- ⚠️ 文档守卫脚本缺失：$DG" >> "$ROUTINE"
fi

# 输出供 agent 读取
cat "$ROUTINE"
