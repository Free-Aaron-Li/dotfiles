#!/bin/bash
# dsh-web-guard.sh —— DSH 宿主单例守卫（根治方案 C，2026-10-16 先生令）
#
# 背景：插件市场 dshmarket 的「分离式自重启」会杀掉 launchd 托管的宿主、另起一个不受监管的
# 宿主；launchd 的 KeepAlive 同时按节流反复拉起自己的实例，个个撞 EADDRINUSE（上游自认：
# lib/restart.js:84「launchd has no marker at all」，macOS 下 detectedSupervisor() 恒为 null）。
#
# 语义（退出码）：
#   0 = 3080 上已有宿主在应答 —— 调用方必须让位，不要启动第二个实例
#   1 = 3080 无宿主应答 —— 调用方可以继续启动
#   2 = 被显式绕过 / 探测工具缺失 —— 调用方可以继续启动
#
# 判据：只要探测到「任何 HTTP 响应」就认定端口已被占用（fail-closed，宁可让位也不抢端口）；
#       只有 curl 拿不到任何响应（code 000/空）才放行。
#
# 环境变量：
#   DSH_WEB_GUARD=0          绕过守卫（人工排障用）
#   DSH_WEB_GUARD_URL        探测地址，缺省 http://127.0.0.1:3080/
#   DSH_WEB_GUARD_TRIES      探测次数，缺省 3
#   DSH_WEB_GUARD_TIMEOUT    单次超时秒，缺省 5
#   DSH_WEB_GUARD_SLEEP      重试间隔秒，缺省 2
#   DSH_WEB_GUARD_HEARTBEAT  心跳文件（单行覆盖写），缺省 /tmp/dsh-web-guard.heartbeat
#   DSH_WEB_GUARD_VERBOSE=1  额外诊断输出
set -uo pipefail

URL="${DSH_WEB_GUARD_URL:-http://127.0.0.1:3080/}"
TRIES="${DSH_WEB_GUARD_TRIES:-3}"
TIMEOUT="${DSH_WEB_GUARD_TIMEOUT:-5}"
SLEEP_S="${DSH_WEB_GUARD_SLEEP:-2}"
HB="${DSH_WEB_GUARD_HEARTBEAT:-/tmp/dsh-web-guard.heartbeat}"
say() { [ "${DSH_WEB_GUARD_VERBOSE:-0}" = "1" ] && echo "[guard] $*"; return 0; }

# 2026-11-03（先生令）：让位时必须留下「谁占着端口」的证据。
# 事故背景：一个手工 `dsh web` 起的宿主长期压着 3080，守卫每分钟让位，日志里只有一句
# 「已有宿主在服务（HTTP 401）」，看不出持有者是谁、是不是 launchd 那位 ⇒ dp-start 空转无从判断。
# cwd 是判别关键：launchd 拉起的宿主 cwd 是 /，手工从终端起的是家目录。
holder_info() {
    local port pid exe ppid cwd
    port=$(printf '%s' "$URL" | sed -E 's#^[a-z]+://##; s#^[^:]*:([0-9]+).*$#\1#')
    case "$port" in ''|*[!0-9]*) port=3080 ;; esac
    pid=$(lsof -tiTCP:"$port" -sTCP:LISTEN 2>/dev/null | head -1)
    if [ -z "$pid" ]; then printf 'pid=? ppid=? cwd=? exe=?'; return 0; fi
    exe=$(lsof -p "$pid" -a -d txt 2>/dev/null | awk 'NR==2{print $NF}')
    cwd=$(lsof -p "$pid" -a -d cwd 2>/dev/null | awk 'NR==2{print $NF}')
    ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    printf 'pid=%s ppid=%s cwd=%s exe=%s' "$pid" "${ppid:-?}" "${cwd:-?}" "${exe:-?}"
}

if [ "${DSH_WEB_GUARD:-1}" = "0" ]; then
    printf '%s verdict=bypass code=- url=%s\n' "$(date '+%F %T')" "$URL" > "$HB" 2>/dev/null
    echo "守卫被 DSH_WEB_GUARD=0 绕过 → 放行"
    exit 2
fi
if ! command -v curl >/dev/null 2>&1; then
    printf '%s verdict=no-curl code=- url=%s\n' "$(date '+%F %T')" "$URL" > "$HB" 2>/dev/null
    echo "无 curl，守卫放弃判定 → 放行"
    exit 2
fi

CODE=""; i=0
while [ "$i" -lt "$TRIES" ]; do
    i=$((i+1))
    CODE=$(curl -s -o /dev/null -m "$TIMEOUT" -w '%{http_code}' "$URL" 2>/dev/null || true)
    [ -n "$CODE" ] && [ "$CODE" != "000" ] && break
    [ "$i" -lt "$TRIES" ] && sleep "$SLEEP_S"
done
TRIES_USED=$i

if [ -n "$CODE" ] && [ "$CODE" != "000" ]; then
    HOLDER=$(holder_info)
    printf '%s verdict=healthy code=%s try=%s/%s url=%s holder=%s\n' "$(date '+%F %T')" "$CODE" "$TRIES_USED" "$TRIES" "$URL" "$HOLDER" > "$HB" 2>/dev/null
    say "已有宿主在应答（code=$CODE ${HOLDER}）"
    echo "3080 已有宿主在服务（HTTP ${CODE}；持有者 ${HOLDER}）→ 让位"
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

printf '%s verdict=free code=%s try=%s/%s url=%s\n' "$(date '+%F %T')" "${CODE:-000}" "$TRIES_USED" "$TRIES" "$URL" > "$HB" 2>/dev/null
say "无宿主应答（code=${CODE:-000}）"
echo "3080 无宿主应答 → 放行启动"
exit 1
