#!/usr/bin/env bash
# dsh-web-login-url.sh — 取「当前 DSH web 进程」的**有效**登录 URL（带 token），并给出登录/容器场景处置
#
# 背景：DSH web 的裸地址（不带 ?token=）一律返回 401
#       "dsh web authentication required; reopen the URL printed by dsh web."
#       正确第一步是访问 dsh web 启动时打印的带 token URL，服务器据此种下一张
#       签名 cookie（默认 30 天，client-connection 的 cookieMaxAgeDays）。token 每次
#       进程启动都重新随机生成、没有环境变量能固定它 ⇒ 只能"现取现用"。
#       本脚本会按日志新旧逐个候选实测 HTTP，挑出真正返回 303 的那一条。
#
# 用法：
#   dsh-web-login-url.sh                        自动找日志并实测，打印可用登录 URL（本机 + LAN）
#   dsh-web-login-url.sh --open                 找到并**实测可用**后再用默认浏览器打开（未验证的拒绝打开）
#   dsh-web-login-url.sh --open --wait 15       宿主刚起、token 还没落进日志时，最多轮询重扫 15 秒
#   dsh-web-login-url.sh --force-open           强行打开最新候选（哪怕实测 401，通常只会看到空页）
#   dsh-web-login-url.sh --container dsh        从 `docker logs dsh` 取（DSH 跑在容器里）
#   dsh-web-login-url.sh --host 192.168.1.9 --port 3080    重写访问地址（token 不变）
#   dsh-web-login-url.sh --check                只体检：裸地址/token URL 状态码 + 容器持久化提示
#   dsh-web-login-url.sh --lan                  优先打印 LAN 那条（手机/其它机器访问用）
#   dsh-web-login-url.sh --log /path/to.log     指定日志文件
#
# 兼容 bash 3.2（macOS 自带 /bin/bash）与 bash 5（Homebrew）。
# 退出码：0 找到可用 URL；1 没找到；2 用法/参数错误
set -uo pipefail

CONTAINER=""; HOST_OVERRIDE=""; PORT_OVERRIDE=""; LOG_PATH=""
DO_OPEN=0; DO_CHECK=0; LAN_ONLY=0; FORCE_OPEN=0; WAIT=0

# 用法行只取文件顶部的注释块（到 `set -uo pipefail` 为止），加行不用改行号区间
usage() { awk '/^set -uo pipefail/{exit} NR>1{sub(/^# ?/,""); print}' "$0" | sed '/^$/d'; }
say()  { printf '%s\n' "$*"; }
warn() { printf '⚠️  %s\n' "$*" >&2; }
probe() { curl -s -o /dev/null -m 6 -w '%{http_code}' "$1" 2>/dev/null || echo 000; }
URL_RE='https?://[^ )"]*[?&]token=[A-Za-z0-9._~-]+'

while [ $# -gt 0 ]; do
  case "$1" in
    --container|-c) CONTAINER="${2:-}"; [ -n "$CONTAINER" ] || { echo "缺少容器名" >&2; exit 2; }; shift 2 ;;
    --host)         HOST_OVERRIDE="${2:-}"; shift 2 ;;
    --port)         PORT_OVERRIDE="${2:-}"; shift 2 ;;
    --log)          LOG_PATH="${2:-}"; shift 2 ;;
    --open|-o)      DO_OPEN=1; shift ;;
    --wait)         WAIT="${2:-}"; [ -n "$WAIT" ] || { echo "缺少秒数" >&2; exit 2; }; shift 2 ;;
    --force-open)   DO_OPEN=1; FORCE_OPEN=1; shift ;;
    --check)        DO_CHECK=1; shift ;;
    --lan)          LAN_ONLY=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *) echo "未知参数：$1（--help 看用法）" >&2; exit 2 ;;
  esac
done

case "$WAIT" in
  ''|*[!0-9]*) echo "--wait 需要整数秒（如 --wait 15）" >&2; exit 2 ;;
esac

rewrite_url() {
  url="$1"
  [ -z "$HOST_OVERRIDE$PORT_OVERRIDE" ] && { printf '%s' "$url"; return; }
  scheme="${url%%://*}"; rest="${url#*://}"
  case "$rest" in *@*) rest="${rest#*@}";; esac
  hostport="${rest%%[/?]*}"; path="${rest#"$hostport"}"
  host="${hostport%%:*}"; port=""
  case "$hostport" in *:*) port="${hostport##*:}";; esac
  [ -n "$HOST_OVERRIDE" ] && host="$HOST_OVERRIDE"
  [ -n "$PORT_OVERRIDE" ] && port="$PORT_OVERRIDE"
  printf '%s://%s%s%s' "$scheme" "$host" "${port:+:$port}" "$path"
}
is_local() { case "$1" in *//127.0.0.1:*|*//localhost:*|*//\[::1\]:*) return 0 ;; *) return 1 ;; esac; }

# ── 1. 候选来源 ───────────────────────────────────────────────────────────────
if [ -n "$CONTAINER" ]; then
  if ! command -v docker >/dev/null 2>&1; then warn "找不到 docker 命令"; exit 1; fi
  cand_sources="docker:$CONTAINER"
else
  files=""
  add_file() {
    [ -f "$1" ] || return 0
    d="$(cd "$(dirname "$1")" 2>/dev/null && pwd -P)" || return 0
    rp="$d/$(basename "$1")"
    case " $files " in *" $rp "*) return 0 ;; esac
    files="$files $rp"
  }
  if [ -n "$LOG_PATH" ]; then add_file "$LOG_PATH"; else
    add_file /tmp/dsh-web.log
    t="${TMPDIR:-/tmp}"
    for f in "$t"/dsh-market-restart-*.out.log /private/var/folders/*/*/T/dsh-market-restart-*.out.log; do add_file "$f"; done
  fi
  cand_sources="files:$files"
fi

# ── 2. 逐个候选实测（文件按 mtime 新→旧，文件内按最后一条往前）────────────────
# 2026-11-19 修（先生报「刚 dp-restart 过，dp-open 却说日志里没有它的 token」）：
#   `dp-start` 是「端口一应答就返回」，而 `dsh web: …?token=…` 那行是在监听成功之后才写进
#   /tmp/dsh-web.log 的 ⇒ dp-open 紧接着读日志时，最新候选还是上一个（已死）进程的 token，
#   探活全 401，于是误判「没有可用 URL」。扫描因此包成函数，配 --wait N 轮询重扫等新 token
#   落盘（几秒），比让人再 dp-restart（换 token + 打断在跑会话）便宜得多。
chosen=""; chosen_status=""; fallback=""; fallback_status=""; tried=0

emit_candidates() {
  if [ -n "$CONTAINER" ]; then
    docker logs --timestamps "$CONTAINER" 2>&1 | grep -oE "$URL_RE" | awk '!seen[$0]++' | tail -r
  else
    for f in $(ls -t $files 2>/dev/null); do
      grep -oE "$URL_RE" "$f" 2>/dev/null | awk '!seen[$0]++' | tail -r | sed "s#^#$f$(printf '\t')#"
    done
  fi
}

scan_once() {
  chosen=""; chosen_status=""; fallback=""; fallback_status=""; tried=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      *"$(printf '\t')"*) u="${line#*"$(printf '\t')"}" ;;
      *) u="$line" ;;
    esac
    [ -n "$u" ] || continue
    if [ "$LAN_ONLY" = 1 ]; then is_local "$u" && continue; fi
    tried=$((tried + 1))
    st="$(probe "$u")"
    if [ "$st" = "303" ] || [ "$st" = "200" ]; then chosen="$u"; chosen_status="$st"; break; fi
    if [ -z "$fallback" ]; then fallback="$u"; fallback_status="$st"; fi
    [ "$tried" -ge 40 ] && break
  done <<EOF
$(emit_candidates)
EOF
}

scan_until_verified() {
  waited=0
  while :; do
    scan_once
    [ -n "$chosen" ] && return 0
    [ "$WAIT" -le 0 ] && return 0
    [ "$waited" -ge "$WAIT" ] && return 0
    [ "$waited" = 0 ] && warn "宿主可能刚起、token 还没落盘：最多再等 ${WAIT} 秒重扫…"
    sleep 2
    waited=$((waited + 2))
  done
}

scan_until_verified

if [ -z "$chosen" ] && [ -z "$fallback" ]; then
  say "没找到带 token 的登录 URL。自己取的办法："
  say "  • 容器：docker logs <容器名> 2>&1 | grep -oE 'https?://[^ )\"]*token=[A-Za-z0-9._~-]+' | tail -2"
  say "  • 本机：grep -o 'dsh web: .*' /tmp/dsh-web.log | tail -2"
  say "  • 或重跑一次 dsh web（启动时会打印 dsh web: http://…?token=…）"
  say "  • 刚启动/刚重启宿主的，token 通常晚几秒才落盘：加 --wait 15 再来一次"
  exit 1
fi

verified=1
[ -z "$chosen" ] && { chosen="$fallback"; chosen_status="$fallback_status"; verified=0; }

final="$(rewrite_url "$chosen")"
local_final=""; is_local "$chosen" && local_final="$final"
lan_final=""
if [ -z "$local_final" ]; then
  # 只拿到 LAN 那条，再看有没有本机候选
  while IFS= read -r line; do
    case "$line" in *"$(printf '\t')"*) u="${line#*"$(printf '\t')"}" ;; *) u="$line" ;; esac
    is_local "$u" || continue
    st="$(probe "$u")"
    if [ "$st" = "303" ] || [ "$st" = "200" ]; then local_final="$(rewrite_url "$u")"; break; fi
  done <<EOF
$(emit_candidates)
EOF
fi

if [ "$verified" = 1 ]; then
  say "可用登录 URL（HTTP $chosen_status 已实测）："
else
  warn "没能实测出可用 URL（最后一条返回 HTTP ${chosen_status}）——可能宿主刚重启过、日志太旧，或容器内地址从宿主不可达。"
  say "  · 宿主刚起的话 token 常晚几秒才落进日志：加 --wait 15 重取一次，不要急着重启宿主"
  say "最新候选登录 URL（未验证）："
fi
say "  本机：${local_final:-$final}"
if [ -n "$lan_final" ] && [ "$lan_final" != "$local_final" ]; then say "  LAN ：$lan_final"; fi
say ""

if [ "$DO_CHECK" = 1 ]; then
  base="${local_final:-$final}"
  origin="$(printf '%s' "$base" | sed -E 's#(https?://[^/]+).*#\1/#')"
  say "体检："
  say "  裸地址 ${origin} → HTTP $(probe "$origin")   （401 = 还没登录，正常）"
  say "  token  ${base} → HTTP $(probe "$base")   （303 = 登录成功并种下 cookie）"
  if [ -e /.dockerenv ]; then
    home="${HOME:-/root}"
    if [ -d "$home/.dsh" ]; then
      d1=$(stat -f %d "$home/.dsh" 2>/dev/null || stat -c %d "$home/.dsh" 2>/dev/null)
      d2=$(stat -f %d "$home" 2>/dev/null || stat -c %d "$home" 2>/dev/null)
      if [ -n "$d1" ] && [ "$d1" = "$d2" ]; then
        warn "看起来在容器内，且 \$HOME/.dsh 与 home 在同一文件系统（很可能是容器可写层）："
        warn "  重建容器会让 cookie 签名密钥变化 ⇒ 旧 cookie 全部失效、必须重新登录。"
        warn "  建议：docker run -v <你的卷>:$home/.dsh …（把 Harness home 挂成持久卷）"
      else
        say "  ✓ \$HOME/.dsh 看起来是独立挂载（重建容器后 cookie 仍有效）"
      fi
    else
      warn "容器内没找到 \$HOME/.dsh —— Harness home 可能在别处，记得挂成持久卷"
    fi
  fi
  say ""
fi

if [ "$DO_OPEN" = 1 ]; then
  target="${local_final:-$final}"
  # 2026-11-19 修（先生报「dp-start && dp-token 有时打不开网页」）：
  # 旧实现无条件 open 未验证的候选 ⇒ 打开的是已死进程的 token，浏览器只给一个
  # authentication required 空页，看起来就是「打不开」。现在未验证一律不打开，除非 --force-open。
  if [ "$verified" != 1 ] && [ "$FORCE_OPEN" != 1 ]; then
    warn "拒绝自动打开未验证的 URL —— 它多半只会给你一个 authentication required 空页"
    say "  · 刚重启过宿主：token 往往晚几秒才落进日志，加 --wait 15 重取（别急着再重启）"
    say "  · 想强行打开：加 --force-open"
    say "  · 宿主若是从终端手工起的（cwd 不是 /），它的 token 只在那条终端的滚屏里、永远不进日志 ⇒ 去那个终端取，或改认 launchd 托管那个端口"
    say "  · 重来一次只会换掉 token，还会打断正在跑的会话"
    exit 1
  fi
  if command -v open >/dev/null 2>&1; then open "$target" && say "已用默认浏览器打开。"
  elif command -v xdg-open >/dev/null 2>&1; then xdg-open "$target" && say "已用默认浏览器打开。"
  else warn "找不到 open/xdg-open，请手动打开上面的 URL"; fi
  say ""
fi

cat <<'TIP'
下一步（登录一次即可，之后裸地址也能用，直到 cookie 过期或签名密钥变化）：
  1) 在浏览器里打开上面的 token URL → 看到界面就是登录成功（服务器已种下 30 天签名 cookie）。
  2) DSH.app 是「Safari → 文件 → 添加到程序坞」生成的网页 App，start_url 是不带 token 的裸
     地址、且没有地址栏 ⇒ 要让它也登录：删掉旧的 DSH.app，用这条 token URL 重新「添加到程序坞」。
     （网页 App 的 cookie 存储与 Safari 是分开的，只在 Safari 里登录不管用。）
  3) cookie 绑定 host:port ⇒ 127.0.0.1 / localhost / LAN IP / 换端口 各算一个身份，各自登录一次。
  4) Docker 长期方案：把 Harness home 挂成持久卷（-v <卷>:$HOME/.dsh），否则每次重建容器都要重登。
  5) 没有「关闭认证」的开关；token→cookie 就是设计路径。
TIP
exit 0
