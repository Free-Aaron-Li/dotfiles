#!/usr/bin/env bash
# dp-* 离线回归：用「假 launchctl 垫片」验证守卫，绝不触碰真实 launchd。
# 背景（2026-09-28 事故）：空 DSH_WEB_LABEL 会把 `launchctl bootout gui/501/<label>`
# 退化成 `launchctl bootout gui/501/`＝卸载整个 GUI 登录域 ⇒ macOS 账户被注销。
# 本测试的两道防线：① 生产代码 _dp_guard 直接拒绝；② 垫片对任何域级目标一律 exit 1 并记账。
set -uo pipefail

ZSHRC="${ZSHRC:-$HOME/.zshrc}"
TMP=$(mktemp -d /tmp/dp-offline.XXXXXX)
SHIM_BIN="$TMP/bin"; mkdir -p "$SHIM_BIN"
LOG="$TMP/launchctl.log"; : > "$LOG"
DOMAIN_LOG="$TMP/domain-attempt.log"; : > "$DOMAIN_LOG"
FUNCS="$TMP/funcs.zsh"
PASS=0; FAIL=0

cleanup() { pkill -f 'dp-offline-orphan-marker' 2>/dev/null; kill $(cat "$TMP/listener.pid" 2>/dev/null) $(cat "$TMP/listener2.pid" 2>/dev/null) $(cat "$TMP/httpd.pid" 2>/dev/null) 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

# ---- 假 launchctl：域级目标（gui/<uid> 或 gui/<uid>/）一律拒绝并记账 ----
cat > "$SHIM_BIN/launchctl" <<'SHIM'
#!/usr/bin/env bash
verb="${1:-}"; shift || true
echo "launchctl $verb $*" >> "$LAUNCHCTL_LOG"
for a in "$@"; do
    if [[ "$a" =~ ^gui/[0-9]+/?$ ]]; then
        echo "!!! 域级操作被垫片拦截: $verb $a" >> "$DOMAIN_ATTEMPT_LOG"
        echo "shim: domain-level '$verb $a' REFUSED (would slay the GUI session)" >&2
        exit 1
    fi
done
case "$verb" in
    print) [[ "${FAKE_JOB_LOADED:-1}" == "1" ]] && exit 0 || exit 113 ;;
    *) exit 0 ;;
esac
SHIM
chmod +x "$SHIM_BIN/launchctl"

# ---- 从 .zshrc 抠出 DSH_WEB_* + _dp_guard + dp-start/stop/status/restart ----
awk '/^DSH_WEB_LABEL=/ {p=1} p {print} /^function dp-restart\(\) \{/ {f=1} f && /^\}$/ {exit}' "$ZSHRC" > "$FUNCS"
if ! grep -q 'function _dp_guard()' "$FUNCS"; then
    echo "❌ 提取到的 dp 段落里没有 _dp_guard（补丁被回退？）"; exit 1
fi
if ! grep -q '_dp_guard || return 1' "$FUNCS"; then
    echo "❌ dp-* 函数未调用 _dp_guard（补丁被回退？）"; exit 1
fi

chk() { # chk <名称> <期望子串> <实际文本>
    if [[ "$3" == *"$2"* ]]; then echo "  ✅ $1"; PASS=$((PASS+1))
    else echo "  ❌ $1（期望含：$2）"; echo "----- 实际输出 -----"; echo "$3"; echo "--------------------"; FAIL=$((FAIL+1)); fi
}
chk_not() { # 期望「不含」
    if [[ "$3" != *"$2"* ]]; then echo "  ✅ $1"; PASS=$((PASS+1))
    else echo "  ❌ $1（不应含：$2）"; FAIL=$((FAIL+1)); fi
}

run_case() { # run_case <label> <port> <fn> [extra_env...]
    local label="$1" port="$2" fn="$3"; shift 3
    # DP_ORPHAN_PATTERN 默认改写为标记串：即使守卫失效，也绝不让 pgrep 命中真实 dsh web 进程
    env "DP_ORPHAN_PATTERN=${DP_ORPHAN_PATTERN:-dp-offline-orphan-marker}" "$@" \
        "DSH_INCIDENT_DIR=${DSH_INCIDENT_DIR:-$TMP/incidents}" \
        PATH="$SHIM_BIN:$PATH" LAUNCHCTL_LOG="$LOG" DOMAIN_ATTEMPT_LOG="$DOMAIN_LOG" \
        CASE_LABEL="$label" CASE_PORT="$port" CASE_FN="$fn" ZSH_FUNCS="$FUNCS" \
        zsh -f -c '
            source "$ZSH_FUNCS"                     # 注意：会重新定义 DSH_WEB_*，故变量必须在其后设置
            DSH_WEB_LABEL="$CASE_LABEL"; DSH_WEB_PORT="$CASE_PORT"
            eval "$CASE_FN"' 2>&1
}

dsh_ancestor() {
    local p n=0; p=$(ps -o ppid= -p $$ 2>/dev/null | tr -d ' ')
    while [[ -n "$p" && "$p" != "1" && "$p" != "0" ]]; do
        case "$(ps -o command= -p "$p" 2>/dev/null)" in *bin/dsh*|*"/dsh web"*) return 0 ;; esac
        n=$((n+1)); [[ $n -gt 20 ]] && break
        p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
    done
    return 1
}

echo "== C1 空标签（本次事故根因）⇒ 必须拒绝且一次 launchctl 都不调用 =="
: > "$LOG"; : > "$DOMAIN_LOG"
out=$(run_case '' 3097 'dp-stop' DP_ALLOW_IN_DSH=1)
chk "输出提示标签非法" "DSH_WEB_LABEL 非法" "$out"
chk_not "垫片零调用" "launchctl" "$(cat "$LOG")"

echo "== C2 标签形如 foo ⇒ 拒绝 =="
: > "$LOG"
out=$(run_case 'foo' 3097 'dp-stop' DP_ALLOW_IN_DSH=1)
chk "拒绝非 com.user.*" "DSH_WEB_LABEL 非法" "$out"
chk_not "垫片零调用" "launchctl" "$(cat "$LOG")"

echo "== C3 端口非数字 ⇒ 拒绝 =="
: > "$LOG"
out=$(run_case 'com.user.__offline__' 'abc' 'dp-stop' DP_ALLOW_IN_DSH=1)
chk "拒绝非法端口" "DSH_WEB_PORT 非法" "$out"
chk_not "垫片零调用" "launchctl" "$(cat "$LOG")"

echo "== C4 正常路径（假标签+临时端口+孤儿标记）⇒ 走完并释放端口 =="
: > "$LOG"; : > "$DOMAIN_LOG"
python3 -c '
import socket,sys,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(("127.0.0.1",int(sys.argv[1]))); s.listen(1); time.sleep(300)
' 3097 & echo $! > "$TMP/listener.pid"
bash -c 'exec -a dp-offline-orphan-marker sleep 120' & sleep 1
out=$(run_case 'com.user.__offline__' 3097 'dp-stop' DP_ALLOW_IN_DSH=1 DP_ORPHAN_PATTERN=dp-offline-orphan-marker)
chk "报成功" "✅ 已停止（端口 3097 已释放）" "$out"
chk "调用了作业级 print" "print gui/$(id -u)/com.user.__offline__" "$(cat "$LOG")"
chk "调用了作业级 bootout" "bootout gui/$(id -u)/com.user.__offline__" "$(cat "$LOG")"
chk "清掉了孤儿标记进程" "清理孤儿 dsh web 进程" "$out"
if lsof -nP -iTCP:3097 -sTCP:LISTEN >/dev/null 2>&1; then echo "  ❌ 端口 3097 仍被占用"; FAIL=$((FAIL+1)); else echo "  ✅ 端口 3097 已释放"; PASS=$((PASS+1)); fi
chk_not "全程无域级尝试" "!!!" "$(cat "$DOMAIN_LOG")"

echo "== C5 端口本来就是空的 ⇒ 也报成功 =="
: > "$LOG"
out=$(run_case 'com.user.__offline__' 3096 'dp-stop' DP_ALLOW_IN_DSH=1)
chk "报成功" "✅ 已停止（端口 3096 已释放）" "$out"

echo "== C6 DSH 宿主内默认拒绝（未设 DP_ALLOW_IN_DSH）=="
: > "$LOG"; : > "$DOMAIN_LOG"
if dsh_ancestor; then
    out=$(run_case 'com.user.__offline__' 3097 'dp-stop')
    chk "拒绝在宿主内执行" "检测到在 DSH 宿主进程内执行" "$out"
    chk_not "垫片零调用" "launchctl" "$(cat "$LOG")"
else
    echo "  ⏭  当前不在 DSH 宿主内（从终端跑），跳过此用例"
fi

echo "== C7 负向对照：老的危险命令必须被垫片拦住（证明这道网真的有用）=="
: > "$DOMAIN_LOG"
ctrl=$(PATH="$SHIM_BIN:$PATH" LAUNCHCTL_LOG="$LOG" DOMAIN_ATTEMPT_LOG="$DOMAIN_LOG" zsh -f -c 'launchctl bootout "gui/$(id -u)/"' 2>&1); rc=$?
[[ $rc -ne 0 ]] && { echo "  ✅ 域级 bootout 被拒（rc=${rc}）"; PASS=$((PASS+1)); } || { echo "  ❌ 垫片没拦住域级 bootout"; FAIL=$((FAIL+1)); }
chk "域级尝试被记账" "!!!" "$(cat "$DOMAIN_LOG")"

echo "== C8 dp-stop 先做现场快照（证据保全；2026-09-29 先生令「必须严肃处理」）=="
: > "$LOG"; : > "$DOMAIN_LOG"
out=$(run_case 'com.user.__offline__' 3095 'dp-stop' DP_ALLOW_IN_DSH=1)
chk "停机仍报成功（快照不得阻断）" "✅ 已停止（端口 3095 已释放）" "$out"
snap=$(ls -1d "$TMP/incidents"/*-dp-stop 2>/dev/null | tail -1)
if [[ -n "$snap" && -f "$snap/MANIFEST.txt" ]]; then
    echo "  ✅ 现场快照已生成：$(basename "$snap")"; PASS=$((PASS+1))
    chk "清单记录了原因" "原因: dp-stop" "$(cat "$snap/MANIFEST.txt")"
else
    echo "  ❌ 未生成现场快照（$TMP/incidents）"; FAIL=$((FAIL+1))
fi

echo "== C9 dp-status 必须说真话（2026-11-02 事故：作业空转却报 ✅ PID: ?）=="
: > "$LOG"; : > "$DOMAIN_LOG"
python3 -c '
import socket,sys,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(("127.0.0.1",int(sys.argv[1]))); s.listen(1); time.sleep(300)
' 3098 & echo $! > "$TMP/listener2.pid"
sleep 1
out=$(run_case 'com.user.__offline__' 3098 'dp-status' DP_ALLOW_IN_DSH=1 FAKE_JOB_LOADED=1)
chk "作业空转+3080 被占 ⇒ 报【非托管】" "非托管" "$out"
chk_not "不得再出现误导的 PID: ?" "PID: ?" "$out"
chk "提示交还托管的方法" "dsh-web-restart.sh" "$out"

out=$(run_case 'com.user.__offline__' 3099 'dp-status' DP_ALLOW_IN_DSH=1 FAKE_JOB_LOADED=1)
chk "端口空闲 ⇒ 报无进程" "当前没有进程" "$out"

out=$(run_case 'com.user.__offline__' 3099 'dp-status' DP_ALLOW_IN_DSH=1 FAKE_JOB_LOADED=0)
chk "作业未加载 ⇒ 报未托管" "未托管运行" "$out"

echo "== C10 dp-start 幂等（2026-11-19：端口已有 HTTP 应答就不许重启宿主、不许换 token）=="
: > "$LOG"; : > "$DOMAIN_LOG"
python3 -c '
import http.server, socketserver, sys
class H(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a): pass
socketserver.TCPServer.allow_reuse_address = True
socketserver.TCPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
' 3094 & echo $! > "$TMP/httpd.pid"
sleep 2
out=$(run_case 'com.user.__offline__' 3094 'dp-start' DP_ALLOW_IN_DSH=1 FAKE_JOB_LOADED=1)
chk "已在服务 ⇒ 明说跳过重启" "跳过重启" "$out"
chk "报出持有者指纹" "持有者：pid=" "$out"
chk_not "不得 kickstart 重启健康宿主" "kickstart" "$(cat "$LOG")"
chk_not "不得 bootstrap" "bootstrap" "$(cat "$LOG")"

echo
echo "结果：$PASS 通过 / $FAIL 失败（垫片日志 ${LOG}）"
[[ $FAIL -eq 0 ]] || exit 1
echo "✅ 全部通过：dp-* 守卫有效，且从未触碰真实 launchd"
