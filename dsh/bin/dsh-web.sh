#!/bin/bash
# dsh web 包装脚本 —— 供 launchd 托管（com.user.dsh-web）
# 目的：让 dsh web 完全后台运行，脱离任何终端（ghostty 退出不影响），崩溃由 launchd KeepAlive 自启。
# 2026-09-04 建立 launchd 托管；2026-09-05 加「启动前自动 npm 升级」：
#   launchd 每次拉起（开机/崩溃重启/kickstart）时，先查 registry 最新版，
#   有新版则 npm install -g 升级（保持 npm 单实例，不引入 npx 多实例坑），再启动 web。
# 注意：升级会还原 dsh-client-connection 补丁（createApiClient?.()），需重打。
#
# 2026-11-03 加固（先生令）：升级被打断会留下半装的包 + 被摘掉的 bin 软链（2026-11-02 事故），
#   旧逻辑随后直接 `exec /opt/homebrew/bin/dsh` ⇒ `No such file or directory`，不告警、不失败标记，
#   `dp-start` 表现为「点了没反应」。现加「二进制可用性前置」：
#   lib/dsh-web-preflight.sh 先自检+自愈（重建软链 / 按版本重装），自愈不通就 exit 78 + alert。

export PATH="/Users/lijc/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
# 2026-09-18 修复：必须含 ~/.local/bin —— 否则 launchd 拉起的 dsh web 进程内找不到 memsearch/uvx 等用户级工具，
# memsearch-dsh 插件会误报 "Installed memsearch CLI is incompatible with this plugin; --default-collection support is required"。
export HOME="/Users/lijc"
# 2026-09-28（先生令「取消并删除」Google/Antigravity 认证）：关掉 Hindsight 的代码库播种调查。
#   该 survey 的 harness 回退链是 claude-code → codex → antigravity-cli → opencode；前三者本机都没有，
#   于是落到 Google 的 Antigravity CLI（~/.local/bin/agy）⇒ agy 无登录态就拉起浏览器 Google 授权页。
#   记忆播种（gitlog/会话）不受影响，只停掉这条会触发 Google 认证的调查。
export HINDSIGHT_CODEBASE_SURVEY=0
LOG="/tmp/dsh-web.log"

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG"; }

# ---- 启动前自动升级（失败不阻断启动）----
# 2026-09-25 修复「降级陷阱」：旧逻辑只判 CURRENT != LATEST，一旦手动升到 next 线
#   （如 0.1.7-rc.2），每次 launchd 启动都会被 latest 标签（0.1.5-rc.3）降级回去。
#   现在 ① semver 严格比较，只有远端**更新**才升 ② 目标标签可配 DSH_UPGRADE_TAG（默认 latest；
#   想跟随预发布线则设 next）。绝不回退。
auto_upgrade() {
    local CURRENT REMOTE TAG DECISION
    TAG="${DSH_UPGRADE_TAG:-latest}"
    CURRENT=$(python3 -c "import json; print(json.load(open('/opt/homebrew/lib/node_modules/@deepseek-ai/dsh/package.json'))['version'])" 2>/dev/null)
    REMOTE=$(curl -s -m 8 "https://registry.npmjs.org/@deepseek-ai/dsh/$TAG" 2>/dev/null | python3 -c "import sys,json; print(json.load(sys.stdin).get('version',''))" 2>/dev/null)
    if [[ -z "$REMOTE" ]]; then log "版本检查: 查询失败（tag=${TAG}），继续用 $CURRENT 启动"; return 0; fi
    DECISION=$(python3 - "$CURRENT" "$REMOTE" <<'PYX'
import re, sys
def parse(v):
    m = re.match(r'^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.\-]+))?', v or '')
    if not m: return None
    pre = m.group(4)
    return (int(m.group(1)), int(m.group(2)), int(m.group(3)), pre.split('.') if pre else None)
def cp(a, b):
    if a is None and b is None: return 0
    if a is None: return 1
    if b is None: return -1
    for x, y in zip(a, b):
        if x == y: continue
        xn, yn = x.isdigit(), y.isdigit()
        if xn and yn: return -1 if int(x) < int(y) else 1
        if xn: return -1
        if yn: return 1
        return -1 if x < y else 1
    return (len(a) > len(b)) - (len(a) < len(b))
a, b = parse(sys.argv[1]), parse(sys.argv[2])
if a is None or b is None: print('UNKNOWN')
elif a[:3] != b[:3]: print('UP' if a[:3] < b[:3] else 'DOWN')
else: print('UP' if cp(a[3], b[3]) < 0 else 'DOWN')
PYX
)
    case "$DECISION" in
      UP)
        log "发现新版: ${CURRENT} -> ${REMOTE}（tag=${TAG}），自动升级..."
        mkdir -p "$HOME/.npm-upgrade-cache"
        # 2026-11-19（11-02 同型复发，先生令修）：npm 全局安装的顺序是「先摘 bin 软链、再解包、
        # 最后接回」。dp-stop 的 SIGTERM 若落在这中间，就留下半装态（/opt/homebrew/bin/dsh 消失），
        # 而末尾那行「升级后再验一次」与本脚本一起被杀，永远跑不到。故在安装段挂信号兜底：
        # 中断即先自愈、再 exit 75，绝不让脚本继续 exec 出不受 launchd 监管的孤儿宿主。
        _upgrade_interrupted() {
            log "WARN 升级被中断（收到 TERM/INT），先自愈 dsh 二进制再退出"
            [ -x "$PREFLIGHT" ] && /bin/bash "$PREFLIGHT" >> "$LOG" 2>&1
            exit 75
        }
        trap '_upgrade_interrupted' INT TERM
        npm install -g "@deepseek-ai/dsh@$REMOTE" --cache "$HOME/.npm-upgrade-cache" >> "$LOG" 2>&1
        NPM_RC=$?
        trap - INT TERM
        if [ "$NPM_RC" -eq 0 ]; then
            log "升级成功 -> $REMOTE"
            bash "$HOME/.files/dsh/bin/lib/notify.sh" warn "DSH 本体已自动升级" "${CURRENT} → ${REMOTE}（tag=${TAG}）；本次启动即使用新版本" --component dsh-core --persona anna --cause "launchd 启动前检测到远端更新（semver 只升不降）" --advice "如需回退：npm install -g @deepseek-ai/dsh@${CURRENT}" >/dev/null 2>&1 || true
            local PATCH="/opt/homebrew/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai/dsh-client-connection/lib/client.js"
            # 只在目标串确实存在时重打（2026-09-25：上游已移除该串，旧逻辑必然误报 WARN）
            if [[ -f "$PATCH" ]] && grep -q 'transport?\.createApiClient()' "$PATCH" 2>/dev/null && ! grep -q 'createApiClient?\.()' "$PATCH" 2>/dev/null; then
                sed -i '' 's/transport?\.createApiClient()/transport?.createApiClient?.()/' "$PATCH" 2>/dev/null
                grep -q 'createApiClient?\.()' "$PATCH" && log "remote-web-ui 补丁已重打" || log "WARN 补丁重打失败，需人工处理"
            fi
        else
            log "WARN 自动升级失败（rc=${NPM_RC}），继续用当前版本启动"
        fi ;;
      DOWN) log "版本检查: 当前 $CURRENT 高于 ${TAG}（${REMOTE}）→ 保持不回退（2026-09-25 修复降级陷阱）" ;;
      *)    log "版本检查: 当前 $CURRENT / $TAG=${REMOTE}（无需升级）" ;;
    esac
}

# —— 单例守卫（根治方案 C，2026-10-16 先生令）——
# 3080 上已有宿主在应答时让位：避免与 launchd KeepAlive 抢端口（EADDRINUSE 风暴）。
# 命中时不得写「=== dsh web 启动 ===」，否则 dsh-startup-watch 会误判为新启动。
GUARD="$HOME/.files/dsh/bin/lib/dsh-web-guard.sh"
if [ -x "$GUARD" ]; then
    GUARD_OUT=$("$GUARD" 2>/dev/null); GUARD_RC=$?
    if [ "$GUARD_RC" -eq 0 ]; then
        log "[守卫] ${GUARD_OUT:-3080 已有宿主在服务}，本次启动让位（exit 0）"
        exit 0
    fi
fi

# —— dsh 二进制可用性前置（2026-11-03）：失败就明确失败，不再静默 exec 不存在的路径 ——
PREFLIGHT="$HOME/.files/dsh/bin/lib/dsh-web-preflight.sh"
ensure_dsh_bin() {
    if [ ! -x "$PREFLIGHT" ]; then
        log "WARN 缺 preflight 脚本（${PREFLIGHT}），跳过可用性前置"
        return 0
    fi
    if /bin/bash "$PREFLIGHT" >> "$LOG" 2>&1; then return 0; fi
    log "❌ FATAL dsh 二进制不可用（preflight 退出非 0，详见上方 [preflight] 行）——放弃本次启动"
    bash "$HOME/.files/dsh/bin/lib/notify.sh" alert \
        "DSH 无法启动：dsh 二进制缺失/不可执行" \
        "preflight 自愈失败，launchd 本轮放弃启动（dp-start 会表现为没反应）" \
        --component dsh-web --persona kagemusha \
        --cause "多为 npm 全局升级被中断，把 /opt/homebrew/bin/dsh 软链摘掉" \
        --advice "手工修：npm install -g @deepseek-ai/dsh@<当前版本>，再 dp-restart" >/dev/null 2>&1 || true
    return 78
}

ensure_dsh_bin || exit 78

log "=== dsh web 启动 ==="
auto_upgrade
# 升级会替换整个包目录（npm 先摘 bin 软链再接回），中途被打断就回到半装态 ⇒ 升级后再验一次。
# 注意（2026-11-19）：本行只在脚本活着时有效；被 dp-stop 的 SIGTERM 杀掉时由 auto_upgrade 内的
# trap 兜底自愈，命令行侧再由 lib/dsh-keywrap.sh 自愈一次。
ensure_dsh_bin || exit 78
exec /opt/homebrew/bin/dsh web --no-open >> "$LOG" 2>&1
