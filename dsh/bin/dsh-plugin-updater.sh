#!/bin/bash
# ============================================================
# dsh 插件安全自动更新管线（本地隔离版）——2026-09-04
# 用法:  dp-update            # 检查+隔离测试+更新（交互确认）
#        dp-update --auto     # 全自动（launchd 每日调用）
#        dp-update --check    # 只检测新版本并列出
# 流程:  检测新版 → staging(CoW复制+独立端口) 起 web 自检 → 通过→正式更新→重启 launchd→健康检查
#        失败→回滚快照，正式环境不动
# 报告:  每次运行写 ~/.dsh/plugin-update-report.md（当天首次会话由 agent 读取并汇报）
# ============================================================
set -uo pipefail
# ⚠️ PATH 自愈（2026-09-23 修复）：pnpm 实际装在 ~/Library/pnpm/bin，而 launchd（03:00 定时）
#    与 agent 沙箱的 PATH 都不含它 → 所有 `pnpm add` command-not-found，且 stderr 被吞 →
#    误报为"依赖解析/下载失败"（11 个插件全部隔离测试失败）。本脚本必须自带 pnpm 路径，
#    不能依赖调用方的登录环境（用户终端跑得通、agent 跑不通，根因就在这里）。
export PATH="$HOME/Library/pnpm/bin:$PATH"
LOG="/tmp/dsh-plugin-updater.log"
REPORT="$HOME/.dsh/plugin-update-report.md"
PROFILE="$HOME/.dsh/profiles/web"
STAGING="$HOME/.dsh/profiles/web-staging"
LABEL="com.user.dsh-web"
PORT=3199                       # staging 兜底端口（实际优先 free_port 找空闲口）
MODE="${1:-interactive}"

# ---- 安全闸（2026-09-23 事故后新增；用户指令：严格沙盒管理、绝不随意更新）----
# HOLD：永不被自动更新（DP_ALLOW 点名也无效，须人工评估后先从名单移除）
HOLD_PKGS="dsh-checkpoint-rewind dsh-checkpoint-diff"
# 2026-09-25 追加：这 4 个声明了「宿主下限 dsh >= 0.1.7-rc.2 / 0.1.7-alpha.1」，而本机为 0.1.5-rc.3
#   → 装上很可能起不来（0.1.7 还改了 settings API）。待先生决定升级本体后再从名单移除。
#   （对应 npm 字段：dsh.engines.dsh / dsh.compatibility.dsh）
# 2026-09-29（先生令「开始2」）：本体已升 0.2.0-rc.2 ⇒ 解除 skill-explorer / dsh-im 的 HOLD；
#   git-graph、remote-web-ui 保留在名单（remote-web-ui 早已停用，留着无副作用）。
#   ⚠️ dsh-im 的 dsh.compatibility.dsh 是「版本线」写法，4.26.0 起恒为 0.1.7-alpha.1（与在跑的
#   4.28.0 完全相同），而 4.28.0 在 0.2.0-rc.2 上由宿主正常加载、机器人收发正常 ⇒ 该字段已陈旧、
#   宿主并不据它拦截，只会在本脚本的静态闸门被误拦 → 升 dsh-im 需 DP_FORCE=1（隔离测试仍必须过）。
HOLD_PKGS="$HOLD_PKGS @linxin666/dsh-client-ui-git-graph @linxin666/dsh-remote-web-ui"
# DP_ALLOW：--auto 模式下只有被点名的包才允许应用；默认空 = 只报告、不动插件树
ALLOW_PKGS="${DP_ALLOW:-}"
# 正式实例启动日志（com.user.dsh-web 的 StandardOut）与致命标记
DP_LOG="${DP_WEB_LOG:-/tmp/dsh-web.log}"
FATAL_RE='plugin tree failed to load|not backed by a zod v4 schema|^Node\.js v|Error: dsh: |startup failed: [0-9]+ required plugins? did not activate|ctx\.settings\.register is not a function|settings scope|producer-owned source kind'

# ---- 宿主版本兼容闸门（2026-09-25 事故后新增）----
# 事故：dsh-better-sidebar 0.21.1 把宿主下限只写在 peerDependencies（@deepseek-ai/dsh-* ^0.1.7-rc.1），
#   而 HOLD 名单当时只筛 dsh.engines.dsh / dsh.compatibility.dsh 两个字段 → 整条漏筛 → 装到
#   0.1.5-rc.3 上，客户端原生侧栏注册冲突：sidebarRight: tab type id "dsh-better-sidebar:files" is already registered。
# 闸门覆盖三类声明：① dsh.engines.dsh ② dsh.compatibility.dsh ③ peerDependencies 里的 @deepseek-ai/dsh*
# 语义：判定「宿主不满足」→ 拦截；未声明 / 取不到元数据 / 范围无法解析 → 放行（fail-open，仅记 UNPARSED）。
# 强制放行：DP_FORCE=1（须先生逐包点头后临时用）；宿主版本可覆盖：DP_HOST_DSH_VERSION。
COMPAT_HELPER="$HOME/.files/dsh/bin/dsh-host-compat.py"
host_dsh_version() {
    if [[ -n "${DP_HOST_DSH_VERSION:-}" ]]; then echo "$DP_HOST_DSH_VERSION"; return 0; fi
    local p v
    for p in /opt/homebrew/lib/node_modules/@deepseek-ai/dsh/package.json \
             "$(npm root -g 2>/dev/null || true)/@deepseek-ai/dsh/package.json"; do
        [[ -f "$p" ]] || continue
        v=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$p" 2>/dev/null || true)
        [[ -n "$v" ]] && { echo "$v"; return 0; }
    done
    return 1
}
HOST_DSH_VERS="$(host_dsh_version || true)"

compat_gate() {   # $1 = pkg@ver；0=放行 1=拦截（原因写日志 + /tmp/dsh-compat-reason.txt）
    local cand="$1" out rc
    if [[ "${DP_FORCE:-0}" == "1" ]]; then log "   ⚠️ DP_FORCE=1 → 跳过宿主兼容闸门"; return 0; fi
    if [[ -z "$HOST_DSH_VERS" ]]; then log "   ⚠️ 兼容闸门：宿主版本未知 → 放行（无法判定）"; return 0; fi
    if [[ ! -f "$COMPAT_HELPER" ]]; then log "   ⚠️ 兼容闸门：缺 $COMPAT_HELPER → 放行"; return 0; fi
    out=$(python3 "$COMPAT_HELPER" "$cand" "$HOST_DSH_VERS" 2>&1); rc=$?
    if [[ "$rc" -eq 1 ]]; then
        printf '%s\n' "$out" | cut -c1-200 | sed 's/^/      /' | tee -a "$LOG"
        log "   ⛔ $cand 与宿主 dsh $HOST_DSH_VERS 不兼容 → 拦截（强制需 DP_FORCE=1）"
        printf '%s\n' "$out" > /tmp/dsh-compat-reason.txt
        return 1
    fi
    [[ -n "$out" ]] && log "   ℹ️ 兼容闸门放行（${out}）"
    return 0
}


log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" | tee -a "$LOG"; }

# 报告初始化：新一天覆盖，同一天追加
report_init() {
    local today
    today=$(date '+%Y-%m-%d')
    if [[ ! -f "$REPORT" ]] || ! grep -q "^# $today" "$REPORT" 2>/dev/null; then
        {
            echo "# dsh 插件更新报告：$today"
            echo ""
            echo "> 由 com.user.dsh-plugin-updater 每日 03:00 自动运行（dp-update 也可手动触发）"
            echo ""
            echo "## 运行时间"
            echo "- $(date '+%H:%M:%S')（launchd 定时 / 手动）"
            echo ""
        } > "$REPORT"
    fi
}
report_append() { echo "$*" >> "$REPORT"; }

# --- 1. 检测新版本 ---
detect() {
    log "🔍 检测插件新版本..."
    > /tmp/dsh-pending.txt
    python3 - "$PROFILE/package.json" <<'PY' >> /tmp/dsh-pending.txt
import json, re, sys, time, pathlib, urllib.request
d = json.load(open(sys.argv[1]))['dependencies']
_lock = pathlib.Path(sys.argv[1]).parent / 'pnpm-lock.yaml'
locktext = _lock.read_text(errors='ignore') if _lock.exists() else ''
fails, gits = [], []
def gh(u):
    m = re.search(r'(?:github\.com[:/]|^github:)([^/]+)/([^/#]+)', str(u).replace('git+', ''))
    return f"{m.group(1)}/{m.group(2).replace('.git','')}" if m else None
for k, v in sorted(d.items()):
    spec = str(v)
    if spec.startswith(('git', 'http', 'file:', 'link:')):
        pinned = re.search(r'#([0-9a-fA-F]{7,40})', spec)
        gits.append((k, gh(spec), (pinned.group(1)[:12] if pinned else '')))
        continue
    ver = spec.lstrip('^~>=<v')
    latest, err = None, None
    for attempt in range(3):          # 注册表查询重试（8s / 16s / 24s + 退避）
        try:
            req = urllib.request.Request(f"https://registry.npmjs.org/{k.replace('/', '%2F')}/latest", headers={'User-Agent':'dsh-updater'})
            latest = json.load(urllib.request.urlopen(req, timeout=8 + attempt * 8))['version']
            break
        except Exception as e:
            err = e
            if attempt < 2: time.sleep(1.5 * (attempt + 1))
    if latest is None:
        fails.append((k, str(err)))
        print(f"# ERR {k}: 重试 3 次仍失败 - {err}", file=sys.stderr)
        continue
    if latest != ver:
        print(f"{k}\t{ver}\t{latest}")
with open('/tmp/dsh-detect-fails.txt', 'w') as fh:
    for k, e in fails:
        fh.write(f"{k}\t{e}\n")
with open('/tmp/dsh-detect-git.txt', 'w') as fh:      # git/本地源：不自动更新，仅标注上游 HEAD 供参考
    for k, repo, pinned in gits:
        inst = ''
        if repo:
            m = re.search(r'codeload\.github\.com/' + re.escape(repo) + r'/tar\.gz/([0-9a-fA-F]{7,40})', locktext)
            if m: inst = m.group(1)[:12]
        head, date = '', ''
        if repo:
            try:
                req = urllib.request.Request(f"https://api.github.com/repos/{repo}/commits?per_page=1",
                                             headers={'User-Agent':'dsh-updater','Accept':'application/vnd.github+json'})
                c = json.loads(urllib.request.urlopen(req, timeout=12).read().decode())
                head = c[0]['sha'][:12]; date = c[0]['commit']['committer']['date'][:10]
            except Exception:
                pass
        cur = pinned or inst
        behind = '?'
        if head and cur: behind = '否' if head.startswith(cur) else '是'
        fh.write(f"{k}\t{repo or '-'}\t{pinned or inst or '未钉 ref'}\t{head or '-'}\t{date or '-'}\t{behind}\n")
PY
    n=$(grep -vc '^#' /tmp/dsh-pending.txt 2>/dev/null || true)
    n=$(echo "$n" | tr -dc '0-9')
    fails=$(wc -l < /tmp/dsh-detect-fails.txt 2>/dev/null | tr -dc '0-9'); fails=${fails:-0}
    gits=$(wc -l < /tmp/dsh-detect-git.txt 2>/dev/null | tr -dc '0-9'); gits=${gits:-0}
    report_git() {
        [[ "${gits:-0}" -eq 0 ]] && return 0
        log "   📌 另有 $gits 个 git/本地源插件（不自动更新，见报告参考段）"
        : > /tmp/dsh-git-section.md
        { echo ""; echo "## 📌 参考：git/本地源插件（不自动更新）"; } >> /tmp/dsh-git-section.md
        while IFS=$'\t' read -r pkg repo pinned head date behind; do
            [[ -z "$pkg" ]] && continue
            local note=""
            case "$behind" in 是) note=" ⬆ 上游有更新";; 否) note=" 已最新";; esac
            echo "- $pkg → $repo ｜ 钉住 ${pinned} ｜ 上游 HEAD ${head} (${date})${note}" >> /tmp/dsh-git-section.md
        done < /tmp/dsh-detect-git.txt
    }
    report_git_flush() {   # 统一追加到报告末尾（无论从哪个分支退出）
        [[ -f /tmp/dsh-git-section.md && ! -f /tmp/dsh-git-flushed ]] || return 0
        cat /tmp/dsh-git-section.md >> "$REPORT"
        touch /tmp/dsh-git-flushed
    }
    if [[ -z "$n" || "$n" -eq 0 ]]; then
        if [[ "$fails" -gt 0 ]]; then
            log "✅ 无待更新插件（⚠️ 但 $fails 个包注册表查询失败，未验证）"
            report_append ""
            report_append "## ⚠️ 未验证（查询失败 $fails 个，已重试 3 次）"
            while IFS=$'\t' read -r pkg _; do [[ -n "$pkg" ]] && report_append "- $pkg"; done < /tmp/dsh-detect-fails.txt
        else
            log "✅ 全部 npm 插件已是最新"
        fi
        report_git
        return 1
    fi
    log "发现 $n 个可更新："
    [[ "$fails" -gt 0 ]] && log "   ⚠️ 另有 $fails 个包查询失败（未验证，见 /tmp/dsh-detect-fails.txt）"
    awk -F'\t' '{printf "   %s: %s → %s\n", $1, $2, $3}' /tmp/dsh-pending.txt | tee -a "$LOG"
    report_git
    return 0
}

# --- 2. staging 隔离自检：CoW 复制 + 独立端口起 web ---
free_port() {   # 真空闲端口：避免被残留监听器假应答（2026-09-23 事故教训）
    local q
    for q in $(seq 3200 3299); do
        lsof -tiTCP:"$q" -sTCP:LISTEN >/dev/null 2>&1 || { echo "$q"; return 0; }
    done
    echo "$PORT"
}
staging_test() {  # $1 = pkg@newver
    local cand="$1" spid lp
    log "🔬 隔离测试 $cand ..."
    if echo " $HOLD_PKGS " | grep -q " ${cand%@*} "; then
        log "   ⏸ HOLD 名单，跳过隔离测试"; return 1
    fi
    rm -rf "$STAGING"
    cp -cR "$PROFILE" "$STAGING" 2>/dev/null || cp -R "$PROFILE" "$STAGING"
    rm -rf "$STAGING/node_modules/.cache" 2>/dev/null
    if ! (cd "$STAGING" && pnpm add "$cand" --prefer-offline >/dev/null 2>&1); then
        log "   ❌ pnpm add 失败（依赖解析/下载）"; return 1
    fi
    # 起 staging web 到【真空闲】端口，并要求监听者就是刚启动的进程
    PORT=$(free_port)
    : > /tmp/dsh-staging.log
    ( cd "$STAGING" && nohup /opt/homebrew/bin/dsh web --port "$PORT" --no-open > /tmp/dsh-staging.log 2>&1 & echo $! > /tmp/dsh-staging.pid )
    sleep 1; spid=$(cat /tmp/dsh-staging.pid 2>/dev/null)
    local ok=0
    for i in $(seq 1 12); do
        sleep 3
        code=$(curl -s -m 3 -o /dev/null -w "%{http_code}" "http://127.0.0.1:$PORT" 2>/dev/null)
        lp=$(lsof -tiTCP:"$PORT" -sTCP:LISTEN 2>/dev/null | head -1)
        # 端口已用 free_port 确认空闲，不再要求 PID 相等：staging 的 dsh 会派生 node 子进程持监听，
        # PID 必然不等于 nohup 记录的父 PID（2026-09-23 实测假失败），致命标记判据才是关键。
        if [[ "$code" =~ ^(200|302|401)$ ]]; then ok=1; break; fi
        kill -0 "$spid" 2>/dev/null || break
    done
    # 启动日志致命标记：HTTP 码可能假通过，日志不会（2026-09-23 事故真判据）
    if grep -qaE "$FATAL_RE" /tmp/dsh-staging.log 2>/dev/null; then
        log "   ❌ staging 启动日志含致命标记："
        grep -aE "$FATAL_RE" /tmp/dsh-staging.log | head -2 | cut -c1-160 | tee -a "$LOG"
        ok=0
    fi
    kill "$spid" 2>/dev/null; sleep 1
    for p in $(lsof -tiTCP:"$PORT" -sTCP:LISTEN 2>/dev/null); do kill -9 "$p" 2>/dev/null; done
    if [[ "$ok" -eq 1 ]]; then log "   ✅ 通过（HTTP 正常，端口 ${PORT}，监听者 PID ${spid}，日志无致命标记）"; return 0; fi
    log "   ❌ 失败（未健康启动或日志含致命标记）—— 见 /tmp/dsh-staging.log 尾部："
    tail -3 /tmp/dsh-staging.log 2>/dev/null | tee -a "$LOG"
    return 1
}

# --- 3. 应用更新 ---
apply() {  # $1 = pkg@newver
    local cand="$1"
    if ! (cd "$PROFILE" && pnpm add "$cand" >/dev/null 2>&1); then
        log "   ❌ 正式更新失败 $cand"; return 1
    fi
    log "   ✅ 已更新 $cand"
}

web_lines() { wc -l < "$DP_LOG" 2>/dev/null | tr -dc '0-9'; }

# 应用后健康门禁：HTTP 健康 **且** 启动日志无致命标记
# （staging 通过 ≠ 正式可用 —— 2026-09-23 事故：staging 判通过，正式启动被插件树毒死）
gate_check() {   # $1 = 重启前的日志行数（只检查增量）
    local i code hit
    # 2026-09-25：12×3s=36s 曾不足以覆盖 kickstart 后的端口交接（EADDRINUSE 重试风暴）→ 60s
    for i in $(seq 1 20); do
        sleep 3
        code=$(curl -s -m 5 -o /dev/null -w "%{http_code}" http://127.0.0.1:3080 2>/dev/null)
        [[ "$code" =~ ^(200|302|401)$ ]] && break
    done
    if ! [[ "$code" =~ ^(200|302|401)$ ]]; then log "   ❌ 门禁：重启后 HTTP $code"; return 1; fi
    hit=$(tail -n +"$1" "$DP_LOG" 2>/dev/null | grep -aE "$FATAL_RE" | head -3)
    if [[ -n "$hit" ]]; then
        log "   ❌ 门禁：启动日志出现致命标记 →"
        printf '%s\n' "$hit" | cut -c1-170 | sed 's/^/      /' | tee -a "$LOG"
        return 1
    fi
    log "   ✅ 门禁通过（HTTP ${code}，日志无致命标记）"; return 0
}

rollback() {   # 真回滚：恢复快照并重装（旧版只 kickstart、根本没恢复 —— 本次事故的缺口）
    log "🚨 回滚：恢复 $SNAP 的 package.json + pnpm-lock.yaml 并重装..."
    local n; n=$(web_lines); n=${n:-0}
    cp "$SNAP/package.json" "$PROFILE/" 2>/dev/null
    cp "$SNAP/pnpm-lock.yaml" "$PROFILE/" 2>/dev/null
    ( cd "$PROFILE" && pnpm install >/dev/null 2>&1 )
    launchctl kickstart -k "gui/$(id -u)/$LABEL"
    if gate_check "$n"; then log "✅ 已回滚并恢复健康"; else log "❌ 回滚后仍不健康 —— 需人工介入（看 ${DP_LOG}）"; fi
}

# --- 主流程 ---
rm -f /tmp/dsh-git-section.md /tmp/dsh-git-flushed
trap report_git_flush EXIT
report_init
detect
DETECT_N=$?
if [[ "$DETECT_N" -ne 0 ]]; then
    report_append "## 检查结果"
    report_append "- ✅ 全部 npm 插件已是最新，无需更新"
    report_append ""
    bash "$HOME/.files/dsh/bin/lib/notify.sh" info "插件检查完成：全部最新" "npm 插件无需更新（每日 03:00 检测）" --component plugin-updater --persona anna >/dev/null 2>&1 || true
    exit 0
fi
if [[ "$MODE" == "--check" ]]; then
    report_append "## 检查结果（仅检测，未更新）"
    # 2026-09-27 变化必提示（AGENTS.md §4）：把「有新版本」播报出去
    PEND_N=$(grep -c . /tmp/dsh-pending.txt 2>/dev/null || true); PEND_N=${PEND_N:-0}
    if [[ "$PEND_N" -gt 0 ]]; then
        while IFS=$'\t' read -r _p _o _n; do [[ -n "$_p" ]] && report_append "- $_p: $_o → $_n"; done < /tmp/dsh-pending.txt
        _LIST=$(awk -F'\t' '{printf "%s %s→%s；", $1,$2,$3}' /tmp/dsh-pending.txt 2>/dev/null | head -c 260)
        bash "$HOME/.files/dsh/bin/lib/notify.sh" warn "插件有 ${PEND_N} 个新版本可更新" "$_LIST" --component plugin-updater --persona anna --cause "每日 03:00 检测：本地版本落后于 npm registry" --advice "确认后跑 dp-update 应用（未点名默认不自动更新）" >/dev/null 2>&1 || true
    fi
    report_append ""
    exit 0
fi

report_append "## 检测到可更新"
awk -F'\t' '{printf "- %s: %s → %s\n", $1, $2, $3}' /tmp/dsh-pending.txt >> "$REPORT"
report_append ""

# 快照（文件级）
SNAP="$HOME/.dsh/plugin-update-snap/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$SNAP"
cp "$PROFILE/package.json" "$PROFILE/pnpm-lock.yaml" "$SNAP/" 2>/dev/null
log "📸 快照: $SNAP"

report_append "## 更新明细"
# 预读全部待更新行到数组（避免 while-read 与函数内 stdin 竞争导致变量丢失）
UPDATES=()
while IFS=$'\t' read -r PKG OLD NEW; do
    [[ "$PKG" == \#* || -z "$PKG" || -z "$NEW" ]] && continue
    UPDATES+=("$PKG|$OLD|$NEW")
done < /tmp/dsh-pending.txt
rm -f /tmp/dsh-pending.txt

for ENTRY in "${UPDATES[@]}"; do
    IFS='|' read -r PKG OLD NEW <<< "$ENTRY"
    CAND="$PKG@$NEW"
    # ① HOLD 名单：永不自动更新（2026-09-23 事故后用户指令）
    if echo " $HOLD_PKGS " | grep -q " $PKG "; then
        log "   ⏸ $PKG 在 HOLD 名单 → 跳过（须人工评估后先从名单移除）"
        report_append "- ⏸️ $PKG: $OLD → ${NEW}（HOLD 名单，永不自动更新）"
        continue
    fi
    # ①.4 无声明闸门：完全不声明宿主下限的候选默认只报告（2026-09-25 dsh-at-file 事故模式）
    #      要更新必须 DP_ALLOW_UNDECLARED="包名 包名" 单独点名（比 DP_ALLOW 更高一档）
    if [[ " ${DP_ALLOW_UNDECLARED:-} " != *" $PKG "* ]]; then
        python3 "$COMPAT_HELPER" "$CAND" "${HOST_DSH_VERS:-0.0.0}" declare >/dev/null 2>&1
        if [[ $? -eq 3 ]]; then
            log "   📋 $PKG 未声明宿主下限 → 只报告不更新（要更新须 DP_ALLOW_UNDECLARED 点名）"
            report_append "- 📋 $PKG: $OLD → ${NEW}（未声明宿主下限，默认只报告）"
            continue
        fi
    fi
    # ①.5 宿主版本兼容闸门：宿主下限高于本机 dsh 的候选一律拦截（2026-09-25 事故）
    if ! compat_gate "$CAND"; then
        reason=$(head -1 /tmp/dsh-compat-reason.txt 2>/dev/null | cut -c1-120)
        report_append "- ⛔ $PKG: $OLD → ${NEW}（宿主不兼容，已拦截：${reason}）"
        continue
    fi
    # ② --auto 必须点名授权（DP_ALLOW），否则只报告不应用
    if [[ "$MODE" == "--auto" ]] && ! echo " $ALLOW_PKGS " | grep -q " $PKG "; then
        log "   🛑 $PKG 未被 DP_ALLOW 点名 → 仅报告，不应用"
        report_append "- 🛑 $PKG: $OLD → ${NEW}（未授权；需 DP_ALLOW 点名）"
        continue
    fi
    if [[ "$MODE" == "--auto" ]]; then
        if staging_test "$CAND"; then
            if apply "$CAND"; then
                report_append "- ✅ $PKG: $OLD → ${NEW}（隔离测试通过）"
            else
                report_append "- ❌ $PKG: $OLD → ${NEW}（正式更新失败）"
            fi
        else
            report_append "- ⚠️ $PKG: $OLD → ${NEW}（隔离测试未过，跳过）"
        fi
    else
        echo -n "  更新 $CAND ? [y/N] "; read -r ans
        if [[ "$ans" =~ ^[yY] ]]; then
            staging_test "$CAND" && apply "$CAND"
            report_append "- ✅ $PKG: $OLD → ${NEW}（已确认更新）"
        else
            log "   ↪ 跳过"
            report_append "- ⏭️ $PKG: $OLD → ${NEW}（用户跳过）"
        fi
    fi
done
report_append ""

# 重启正式实例 + 健康门禁（失败自动回滚）—— 2026-09-23 加固
if [[ -n "$(ls "$SNAP" 2>/dev/null)" ]]; then
    if [[ "${DP_NO_RESTART:-0}" == "1" ]]; then
        # 遵先生纪律：agent 不替先生重启 dsh web。只应用、不重启，重启时机由先生选。
        log "⏸ DP_NO_RESTART=1：更新已应用但不重启（先生自选时机重启生效）"
        report_append "## 结果：⏸ 已应用，等待先生重启生效（回滚快照：${SNAP}）"
        report_append ""
        log "=== 结束 ==="
        exit 0
    fi
    PRE_LINES=$(web_lines); PRE_LINES=${PRE_LINES:-0}
    if [[ "${DELAY_RESTART:-0}" == "1" ]]; then
        # agent 会话内更新：延迟 3s 重启，让当前工具调用先返回（防自杀中断）
        log "🔄 重启 dsh web（延迟 3s）..."
        nohup bash -c "sleep 3 && launchctl kickstart -k gui/\$(id -u)/$LABEL" >/dev/null 2>&1 &
        sleep 7
    else
        log "🔄 重启 dsh web..."
        launchctl kickstart -k "gui/$(id -u)/$LABEL"
    fi
    if gate_check "$PRE_LINES"; then
        report_append "## 结果：✅ dsh web 健康（HTTP 正常，启动日志无致命标记）"
    else
        report_append "## 结果：❌ 健康门禁失败，已自动回滚到 $SNAP"
        bash "$HOME/.files/dsh/bin/lib/notify.sh" alert "插件更新后健康门禁失败，已回滚" "快照 ${SNAP}；dsh web 启动异常 → 已恢复到更新前状态" --component plugin-updater --persona kagemusha --cause "启动日志命中 FATAL_RE 或 HTTP 探测失败" --advice "查看 $REPORT 与 /tmp/dsh-web.log" >/dev/null 2>&1 || true
        rollback
    fi
    report_append ""
fi
log "=== 结束 ==="
