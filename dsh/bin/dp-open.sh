#!/bin/bash
# dp-open.sh — 一条命令打开 DSH web 登录页（2026-11-19；起因：先生「dp-* 有时打不开网页」）
# 行为：
#   ① 端口已有 HTTP 应答 → 不重启（重启只会换掉 token、还会打断在跑的任务）
#   ② 端口无应答 → 交回 launchd 拉起（bootstrap/kickstart），最多等 90s
#   ③ 打开一律交给 dsh-web-login-url.sh --open：逐个候选实测，未验证的绝不打开（fail-closed）
#      宿主刚起时 token 可能还没落进日志 ⇒ 交给 --wait 轮询重扫（默认 15s，别为此重重启一次）
# 用法：dp-open          确保宿主在跑 + 打开实测可用的登录页
#       dp-open --check  只看状态（不打开浏览器）
#       dp-open --no-start  宿主没起也不启动，只尝试打开
#       dp-open --port N 指定端口（默认 $DSH_WEB_PORT 或 3080）
#       dp-open --wait N 等 token 落盘的最长秒数（默认 15）
# 不经 _dp_guard：本脚本只 bootstrap/kickstart，从不 bootout，不会卸载 GUI 域。
set -uo pipefail

LABEL="com.user.dsh-web"
PLIST="$HOME/Library/LaunchAgents/com.user.dsh-web.plist"
PORT="${DSH_WEB_PORT:-3080}"
START=1; CHECK=0; WAIT="${DP_OPEN_WAIT:-15}"

while [ $# -gt 0 ]; do
    case "$1" in
        --no-start) START=0; shift ;;
        --port)     PORT="${2:-}"; shift 2 ;;
        --wait)     WAIT="${2:-}"; shift 2 ;;
        --check)    CHECK=1; shift ;;
        -h|--help)  awk '/^set -uo pipefail/{exit} NR>1{sub(/^# ?/,""); print}' "$0" | sed '/^$/d'; exit 0 ;;
        *)          echo "未知参数：$1（--help 看用法）" >&2; exit 2 ;;
    esac
done

LOGIN="$HOME/.files/dsh/bin/dsh-web-login-url.sh"
[ -x "$LOGIN" ] || { echo "❌ 找不到 $LOGIN" >&2; exit 1; }
case "$PORT" in ''|*[!0-9]*) echo "❌ 端口非法：$PORT" >&2; exit 2 ;; esac
case "$WAIT" in ''|*[!0-9]*) echo "❌ --wait 需要整数秒：$WAIT" >&2; exit 2 ;; esac

probe() {  # 只接受恰好三位状态码；连接失败一律 000
    local c
    c=$(curl -s -o /dev/null -m 2 -w '%{http_code}' "http://127.0.0.1:${PORT}/" 2>/dev/null)
    case "$c" in [0-9][0-9][0-9]) printf '%s' "$c" ;; *) printf '000' ;; esac
}

holder() {  # 谁在占端口：pid + cwd（cwd=/ 是 launchd，cwd=$HOME 多半是手工起的）
    local pid cwd
    pid=$(lsof -tiTCP:${PORT} -sTCP:LISTEN 2>/dev/null | head -1)
    [ -z "$pid" ] && return 0
    cwd=$(lsof -p "$pid" -a -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)
    printf 'pid=%s cwd=%s' "$pid" "${cwd:-?}"
}

code=$(probe)
if [ "$code" != "000" ]; then
    echo "ℹ️  端口 ${PORT} 已有宿主在服务（HTTP ${code}），跳过重启（重启只会换掉 token）"
    printf '    持有者：%s\n' "$(holder)"
else
    if [ "$START" = 0 ]; then
        echo "❌ 端口 ${PORT} 没有宿主在听（--no-start 指定不启动）" >&2
        exit 1
    fi
    if launchctl print "gui/$(id -u)/${LABEL}" >/dev/null 2>&1; then
        echo "🔄 launchd 已托管但端口无应答，kickstart 重启…"
        launchctl kickstart -k "gui/$(id -u)/${LABEL}"
    else
        echo "🚀 launchd 加载并启动 dsh web…"
        launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null || launchctl enable "gui/$(id -u)/${LABEL}"
        launchctl kickstart "gui/$(id -u)/${LABEL}"
    fi
    i=0
    while [ "$i" -lt 45 ]; do
        sleep 2; i=$((i + 1))
        code=$(probe)
        [ "$code" != "000" ] && break
    done
    if [ "$code" = "000" ]; then
        echo "❌ 90s 内端口 ${PORT} 仍无 HTTP 应答 —— 看 /tmp/dsh-web.log" >&2
        exit 1
    fi
    echo "✅ 宿主已就绪（HTTP ${code}，等了约 $((i * 2))s）"
fi

if [ "$CHECK" = 1 ]; then
    exec /bin/bash "$LOGIN" --check --port "${PORT}"
fi
exec /bin/bash "$LOGIN" --open --port "${PORT}" --wait "${WAIT}"
