#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 .dshfix/*.orig 打成 *.new —— 逐字锚点替换，每个锚点必须恰好命中 1 次。

用途：2026-11-03 先生令「补上缺陷」，改三处：
  1) ~/.files/dsh/bin/dsh-web.sh        —— 启动前二进制可用性前置（不再静默 exec 失败）
  2) ~/.files/dsh/bin/lib/dsh-web-guard.sh —— 让位时记录 3080 持有者身份
  3) ~/.zshrc                            —— dp-status 说真话（不再报 "PID: ?"）
  4) ~/.files/dsh/tests/dp-offline-test.sh —— 新增 C9（dp-status 真话回归）
"""
import sys

HERE = "/Users/lijc/env/harness/.dshfix"


def patch(src_name, out_name, pairs):
    text = open(f"{HERE}/{src_name}", encoding="utf-8").read()
    for i, (old, new) in enumerate(pairs, 1):
        n = text.count(old)
        if n != 1:
            print(f"❌ {src_name} 锚点 #{i} 命中 {n} 次（要求 1 次）：\n{old[:160]!r}")
            sys.exit(1)
        text = text.replace(old, new, 1)
    open(f"{HERE}/{out_name}", "w", encoding="utf-8").write(text)
    print(f"✅ {src_name} → {out_name}（{len(pairs)} 处替换）")


# ---------------------------------------------------------------- 1) dsh-web.sh
WEB_HEAD_OLD = """# 注意：升级会还原 dsh-client-connection 补丁（createApiClient?.()），需重打。
"""
WEB_HEAD_NEW = """# 注意：升级会还原 dsh-client-connection 补丁（createApiClient?.()），需重打。
#
# 2026-11-03 加固（先生令）：升级被打断会留下半装的包 + 被摘掉的 bin 软链（2026-11-02 事故），
#   旧逻辑随后直接 `exec /opt/homebrew/bin/dsh` ⇒ `No such file or directory`，不告警、不失败标记，
#   `dp-start` 表现为「点了没反应」。现加「二进制可用性前置」：
#   lib/dsh-web-preflight.sh 先自检+自愈（重建软链 / 按版本重装），自愈不通就 exit 78 + alert。
"""

WEB_TAIL_OLD = """log "=== dsh web 启动 ==="
auto_upgrade
exec /opt/homebrew/bin/dsh web --no-open >> "$LOG" 2>&1
"""

WEB_TAIL_NEW = """# —— dsh 二进制可用性前置（2026-11-03）：失败就明确失败，不再静默 exec 不存在的路径 ——
PREFLIGHT="$HOME/.files/dsh/bin/lib/dsh-web-preflight.sh"
ensure_dsh_bin() {
    if [ ! -x "$PREFLIGHT" ]; then
        log "WARN 缺 preflight 脚本（$PREFLIGHT），跳过可用性前置"
        return 0
    fi
    if /bin/bash "$PREFLIGHT" >> "$LOG" 2>&1; then return 0; fi
    log "❌ FATAL dsh 二进制不可用（preflight 退出非 0，详见上方 [preflight] 行）——放弃本次启动"
    bash "$HOME/.files/dsh/bin/lib/notify.sh" alert \\
        "DSH 无法启动：dsh 二进制缺失/不可执行" \\
        "preflight 自愈失败，launchd 本轮放弃启动（dp-start 会表现为没反应）" \\
        --component dsh-web --persona kagemusha \\
        --cause "多为 npm 全局升级被中断，把 /opt/homebrew/bin/dsh 软链摘掉" \\
        --advice "手工修：npm install -g @deepseek-ai/dsh@<当前版本>，再 dp-restart" >/dev/null 2>&1 || true
    return 78
}

ensure_dsh_bin || exit 78

log "=== dsh web 启动 ==="
auto_upgrade
# 升级会替换整个包目录（npm 先摘 bin 软链再接回），中途被打断就回到半装态 ⇒ 升级后再验一次
ensure_dsh_bin || exit 78
exec /opt/homebrew/bin/dsh web --no-open >> "$LOG" 2>&1
"""

patch("dsh-web.sh.orig", "dsh-web.sh.new", [(WEB_HEAD_OLD, WEB_HEAD_NEW), (WEB_TAIL_OLD, WEB_TAIL_NEW)])

# ------------------------------------------------------- 2) dsh-web-guard.sh
GUARD_HEAD_OLD = """say() { [ "${DSH_WEB_GUARD_VERBOSE:-0}" = "1" ] && echo "[guard] $*"; return 0; }
"""
GUARD_HEAD_NEW = """say() { [ "${DSH_WEB_GUARD_VERBOSE:-0}" = "1" ] && echo "[guard] $*"; return 0; }

# 2026-11-03（先生令）：让位时必须留下「谁占着端口」的证据。
# 事故背景：一个手工 `dsh web` 起的宿主长期压着 3080，守卫每分钟让位，日志里只有一句
# 「已有宿主在服务（HTTP 401）」，看不出持有者是谁、是不是 launchd 那位 ⇒ dp-start 空转无从判断。
# cwd 是判别关键：launchd 拉起的宿主 cwd 是 /，手工从终端起的是家目录。
holder_info() {
    local port pid exe ppid cwd
    port=$(printf '%s' "$URL" | sed -E 's#^[a-z]+://##; s#^[^:]*:([0-9]+).*$#\\1#')
    case "$port" in ''|*[!0-9]*) port=3080 ;; esac
    pid=$(lsof -tiTCP:"$port" -sTCP:LISTEN 2>/dev/null | head -1)
    if [ -z "$pid" ]; then printf 'pid=? ppid=? cwd=? exe=?'; return 0; fi
    exe=$(lsof -p "$pid" -a -d txt 2>/dev/null | awk 'NR==2{print $NF}')
    cwd=$(lsof -p "$pid" -a -d cwd 2>/dev/null | awk 'NR==2{print $NF}')
    ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    printf 'pid=%s ppid=%s cwd=%s exe=%s' "$pid" "${ppid:-?}" "${cwd:-?}" "${exe:-?}"
}
"""

GUARD_HEALTHY_OLD = """if [ -n "$CODE" ] && [ "$CODE" != "000" ]; then
    printf '%s verdict=healthy code=%s try=%s/%s url=%s\\n' "$(date '+%F %T')" "$CODE" "$TRIES_USED" "$TRIES" "$URL" > "$HB" 2>/dev/null
    say "已有宿主在应答（code=$CODE）"
    echo "3080 已有宿主在服务（HTTP $CODE）→ 让位"
    exit 0
fi
"""
GUARD_HEALTHY_NEW = """if [ -n "$CODE" ] && [ "$CODE" != "000" ]; then
    HOLDER=$(holder_info)
    printf '%s verdict=healthy code=%s try=%s/%s url=%s holder=%s\\n' "$(date '+%F %T')" "$CODE" "$TRIES_USED" "$TRIES" "$URL" "$HOLDER" > "$HB" 2>/dev/null
    say "已有宿主在应答（code=$CODE $HOLDER）"
    echo "3080 已有宿主在服务（HTTP $CODE；持有者 $HOLDER）→ 让位"
    # 变化主动提示（2026-09-27 先生令）：让位对象不是 launchd 那位时，每换一次持有者播一条 warn——
    #   否则「dp-start 点了没反应」这件事永远只有先生自己发现（2026-11-02 事故正是如此）。
    # 判别关键：launchd 拉起的宿主 cwd 是 /，手工从终端起的是家目录。
    HT_PID=${HOLDER#pid=}; HT_PID=${HT_PID%% *}
    HT_CWD=${HOLDER#*cwd=}; HT_CWD=${HT_CWD%% *}
    case "${HT_PID}" in ''|*[!0-9]*) HT_PID="" ;; esac
    FLAG=/tmp/dsh-web-guard.foreign-alert
    if [ -n "${HT_PID}" ] && [ "${HT_CWD}" != "/" ] && [ "$(cat "$FLAG" 2>/dev/null)" != "${HT_PID}" ]; then
        printf '%s' "${HT_PID}" > "$FLAG" 2>/dev/null
        bash "$HOME/.files/dsh/bin/lib/notify.sh" warn "3080 被非托管进程占用，launchd 宿主在空转" "PID ${HT_PID}（cwd=${HT_CWD}）占着 3080；单例守卫持续让位 ⇒ dp-start 不会生效" --component dsh-web --persona kagemusha --cause "宿主不是 launchd 拉起的（多为手工 dsh web）" --advice '交还托管：bash ~/.files/dsh/bin/dsh-web-restart.sh "把宿主交还 launchd"' >/dev/null 2>&1 || true
    fi
    exit 0
fi
"""

patch("dsh-web-guard.sh.orig", "dsh-web-guard.sh.new", [(GUARD_HEAD_OLD, GUARD_HEAD_NEW), (GUARD_HEALTHY_OLD, GUARD_HEALTHY_NEW)])

# ----------------------------------------------------------------- 3) .zshrc
DP_STATUS_OLD = """function dp-status() {
    _dp_guard || return 1
    if launchctl print "gui/$(id -u)/$DSH_WEB_LABEL" >/dev/null 2>&1; then
        local pid=$(launchctl print "gui/$(id -u)/$DSH_WEB_LABEL" 2>/dev/null | awk '/pid =/{print $3; exit}')
        echo "✅ dsh web 由 launchd 托管中 (PID: ${pid:-?})，日志: /tmp/dsh-web.log"
    else
        echo "❌ dsh web 未托管运行 —— 执行 dp-start"
    fi
}
"""
DP_STATUS_NEW = """# 2026-11-03 修（先生令）：旧版只要 launchctl 认得这个作业就报「✅ 托管中 (PID: ?)」——
#   2026-11-02 事故里作业其实每分钟空转（守卫让位 exit 0，job state=exited），3080 上是手工
#   `dsh web` 起的非托管进程，dp-status 却一路 ✅ ⇒ 误判「托管正常」。现在按「有没有真 PID +
#   3080 到底被谁占着」分三种如实报告。
function dp-status() {
    _dp_guard || return 1
    local uid=$(id -u) port="$DSH_WEB_PORT" pid holder
    if launchctl print "gui/$uid/$DSH_WEB_LABEL" >/dev/null 2>&1; then
        pid=$(launchctl print "gui/$uid/$DSH_WEB_LABEL" 2>/dev/null | awk '/pid =/{print $3; exit}')
        if [[ -n "$pid" ]]; then
            echo "✅ dsh web 由 launchd 托管中 (PID: $pid)，日志: /tmp/dsh-web.log"
            return 0
        fi
        holder=$(lsof -tiTCP:$port -sTCP:LISTEN 2>/dev/null | head -1)
        if [[ -n "$holder" ]]; then
            echo "⚠️  launchd 作业在，但当前没有进程；3080 被一个【非托管】进程占着（PID: $holder）"
            echo "    ⇒ 单例守卫 dsh-web-guard.sh 每拍让位，dp-start 等于空操作（日志: /tmp/dsh-web.log）"
            echo "    交还托管：bash ~/.files/dsh/bin/dsh-web-restart.sh \\"把宿主交还 launchd\\"（会中断当前会话）"
        else
            echo "⚠️  launchd 作业在，但当前没有进程，端口 $port 也空闲 ⇒ 执行 dp-start（或等 KeepAlive 下一拍）"
        fi
        return 0
    fi
    echo "❌ dsh web 未托管运行 —— 执行 dp-start"
}
"""

patch("zshrc.orig", "zshrc.new", [(DP_STATUS_OLD, DP_STATUS_NEW)])

# --------------------------------------------------- 4) dp-offline-test.sh
TEST_CLEANUP_OLD = """cleanup() { pkill -f 'dp-offline-orphan-marker' 2>/dev/null; kill $(cat "$TMP/listener.pid" 2>/dev/null) 2>/dev/null; rm -rf "$TMP"; }
"""
TEST_CLEANUP_NEW = """cleanup() { pkill -f 'dp-offline-orphan-marker' 2>/dev/null; kill $(cat "$TMP/listener.pid" 2>/dev/null) $(cat "$TMP/listener2.pid" 2>/dev/null) 2>/dev/null; rm -rf "$TMP"; }
"""

TEST_TAIL_OLD = """echo
echo "结果：$PASS 通过 / $FAIL 失败（垫片日志 $LOG）"
"""
TEST_TAIL_NEW = """echo "== C9 dp-status 必须说真话（2026-11-02 事故：作业空转却报 ✅ PID: ?）=="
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

echo
echo "结果：$PASS 通过 / $FAIL 失败（垫片日志 $LOG）"
"""

patch("dp-offline-test.sh.orig", "dp-offline-test.sh.new", [(TEST_CLEANUP_OLD, TEST_CLEANUP_NEW), (TEST_TAIL_OLD, TEST_TAIL_NEW)])
print("全部补丁生成完成")
