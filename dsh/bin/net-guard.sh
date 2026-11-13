#!/bin/bash
# ~/.files/dsh/bin/net-guard.sh — Clash Verge TUN/fake-ip 层卡死探针（2026-11-12 建立）
#
# 背景：本机 macOS 27 上出现过「断网但进程活着」的故障：
#   clash-verge 与 verge-mihomo 都在，7897 端口在听，局域网/EasyTier 正常，
#   但 38 条公网路由全指向 utun5(198.18.0.1) 的 fake-ip + dns-hijack 链路一旦卡死，
#   公网即全黑洞；换 Wi-Fi 无效（路由表不变），只有重启 Mac 才恢复。
#   既有 clash-watch.sh 只查「7897 是否在听」，端口在听但不再转发时它完全看不出来。
#
# 本脚本做的事：分层探针（网关 / 字面 IP / DNS / DIRECT 域名 / 代理端口），
#   判定为 TUN 层卡死 → 取证 → 自动重启 Clash Verge → 复测；失败则 alert 并给手动步骤。
#
# 用法：net-guard.sh            常态（launchd，60s 一次；需连续两次判定才动手）
#       net-guard.sh --check    只打印探针结果，不取证、不动手
#       net-guard.sh --heal     无条件执行一次自愈（排障用）
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LOGD="${DSH_LOG_DIR:-$HOME/.dsh/logs}"
LOG="$LOGD/net-guard.log"
CAPD="$LOGD/net-guard-captures"
LOCK="$LOGD/.net-guard.lock"
SOCK="/var/run/clash-verge-service/users/$(id -u)/verge-mihomo.sock"
CDIR="$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
APP_PROC="Clash Verge.app/Contents/MacOS/clash-verge"
MIXED="127.0.0.1:7897"

mkdir -p "$LOGD" "$CAPD" 2>/dev/null

log()  { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG" 2>/dev/null; }
notif() {   # NET_GUARD_DRILL=1 时只写日志不发通知（演练用）
  if [ "${NET_GUARD_DRILL:-0}" = "1" ]; then log "DRILL 通知：$*"; return 0; fi
  [ -x "$HERE/lib/notify.sh" ] && bash "$HERE/lib/notify.sh" "$@" >/dev/null 2>&1
  return 0
}

# 同一类通知限流：每 kind 每 N 秒一次
throttle_ok() {
  k="$1"; secs="$2"; f="$LOGD/.net-guard-ts.$k"; now=$(date +%s); last=0
  [ -f "$f" ] && last=$(cat "$f" 2>/dev/null || echo 0)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ $((now - last)) -ge "$secs" ]; then printf '%s' "$now" >"$f" 2>/dev/null; return 0; fi
  return 1
}

# ---------- 分层探针 ----------
tun_dev() {   # 取承载 198.18.0.1 的 utun 设备名（mihomo 自行选号，会变）
  ifconfig 2>/dev/null | awk '/^utun[0-9]+:/{d=$1; sub(":","",d)} /inet 198\.18\.0\.1 /{print d; exit}'
}

gw=""
probe_gw() {   # 局域网/网关是否可达
  gw=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2; exit}')
  [ -z "$gw" ] && return 1
  ping -c 1 -W 800 -t 2 "$gw" >/dev/null 2>&1
}
probe_ip() {   # 字面 IP 的 TCP 连通（不经 DNS）
  nc -z -G 2 -w 2 223.5.5.5 443 >/dev/null 2>&1 && return 0
  nc -z -G 2 -w 2 1.1.1.1 443 >/dev/null 2>&1
}
probe_dns() {  # mihomo 内部 DNS（fake-ip）是否还给答案
  d=$(dig +short +time=2 +tries=1 @127.0.0.1 -p 5335 www.baidu.com 2>/dev/null | grep -E '^[0-9]+\.' | head -1)
  [ -n "$d" ]
}
probe_direct() {  # 系统 DNS + TUN 路径的 HTTP（走规则默认/直连）
  c=$(curl -s -m 6 -o /dev/null -w '%{http_code}' http://captive.apple.com/hotspot-detect.html 2>/dev/null)
  [ "$c" = "200" ] && return 0
  c=$(curl -s -m 6 -o /dev/null -w '%{http_code}' http://www.baidu.com 2>/dev/null)
  [ "$c" = "200" ]
}
probe_proxy() {   # 代理端口转发是否还活着
  c=$(curl -s -m 8 -x "http://$MIXED" -o /dev/null -w '%{http_code}' https://api.telegram.org 2>/dev/null)
  case "$c" in 200|301|302|404) return 0 ;; esac
  return 1
}
probe_port()  { nc -z -G 2 -w 2 127.0.0.1 7897 >/dev/null 2>&1; }
app_alive()   { pgrep -f "$APP_PROC" >/dev/null 2>&1; }
tun_enabled() { grep -qs 'enable_tun_mode: true' "$CDIR/verge.yaml"; }

# ---------- 取证 ----------
capture() {
  f="$CAPD/$(date '+%Y%m%d-%H%M%S').txt"
  {
    echo "== net-guard capture $(date '+%F %T') =="
    echo "-- boottime";      sysctl -n kern.boottime 2>&1
    echo "-- default route"; route -n get default 2>&1
    echo "-- route 1.1.1.1"; route -n get 1.1.1.1 2>&1
    echo "-- route 223.5.5.5"; route -n get 223.5.5.5 2>&1
    echo "-- tun dev";       d=$(tun_dev); echo "${d:-none}"; [ -n "$d" ] && ifconfig "$d" 2>&1
    echo "-- utun routes";   netstat -rn -f inet 2>/dev/null | grep utun | head -60
    echo "-- scutil dns";    scutil --dns 2>/dev/null | head -40
    echo "-- dig @5335";     dig +short +time=2 +tries=1 @127.0.0.1 -p 5335 www.baidu.com 2>&1
    echo "-- dig system";    dig +short +time=2 +tries=1 www.baidu.com 2>&1
    echo "-- ping gw";       ping -c 2 -W 800 -t 3 "$gw" 2>&1 | tail -3
    echo "-- http captive";  curl -s -m 6 -o /dev/null -w '%{http_code} %{time_total}s\n' http://captive.apple.com/hotspot-detect.html 2>&1
    echo "-- http baidu";    curl -s -m 6 -o /dev/null -w '%{http_code} %{time_total}s\n' http://www.baidu.com 2>&1
    echo "-- proxy tg";      curl -s -m 8 -x "http://$MIXED" -o /dev/null -w '%{http_code}\n' https://api.telegram.org 2>&1
    echo "-- tcp 223.5.5.5:443"; nc -z -G 2 -w 2 223.5.5.5 443 >/dev/null 2>&1; echo "rc=$?"
    echo "-- tun config";    curl -s --max-time 4 --unix-socket "$SOCK" http://localhost/configs 2>/dev/null | head -c 900
    echo; echo "-- conn count"; curl -s --max-time 4 --unix-socket "$SOCK" http://localhost/connections 2>/dev/null | grep -o '"id":"' | wc -l
    echo "-- procs";         ps -Ao pid,etime,command 2>/dev/null | grep -E 'verge-mihomo|Clash Verge|easytier' | grep -v grep
    echo "-- verge log tail"; L=$(ls -t "$CDIR/logs/"*.log 2>/dev/null | head -1); [ -n "$L" ] && { echo "$L"; tail -25 "$L"; }
  } >"$f" 2>&1
  log "取证 → $f"
  ls -t "$CAPD"/*.txt 2>/dev/null | tail -n +21 | xargs rm -f 2>/dev/null
  printf '%s' "$f"
}

# ---------- 自愈 ----------
heal() {
  t0=$(date +%s)
  log "自愈开始：重启 Clash Verge"
  notif warn "断网自愈：重启 Clash Verge" "TUN/fake-ip 层卡死（进程存活、7897 在听、公网不通），已自动重启 Clash Verge" \
        --component net-guard --persona anna --cause "Clash Verge TUN 转发/DNS 路径卡死" --advice "自愈失败会再告警并给手动步骤"

  perl -e 'alarm 8; exec @ARGV' osascript -e 'quit app "Clash Verge"' >/dev/null 2>&1
  n=0
  while [ "$n" -lt 15 ]; do app_alive || break; sleep 1; n=$((n + 1)); done
  if app_alive; then
    pkill -f "$APP_PROC" >/dev/null 2>&1; log "osascript 退出无效，已 pkill"; sleep 3
  fi

  if route -n get 1.1.1.1 2>/dev/null | grep -q '198\.18\.0\.1'; then
    log "⚠️ 进程已退但 TUN 路由仍残留（$(tun_dev) 未销毁）"
  fi

  open -a "Clash Verge" >/dev/null 2>&1
  n=0
  while [ "$n" -lt 40 ]; do probe_port && probe_direct && break; sleep 2; n=$((n + 1)); done
  el=$(( $(date +%s) - t0 ))

  if probe_direct; then
    log "自愈成功（${el}s）direct_ok=1 proxy_ok=$([ "$(probe_proxy; echo $?)" = 0 ] && echo 1 || echo 0)"
    notif info "网络已恢复" "自动重启 Clash Verge 后恢复，耗时 ${el}s" --component net-guard --persona anna
    return 0
  fi

  log "自愈失败（${el}s）：公网仍不通"
  dv=$(tun_dev)
  steps="sudo networksetup -setdnsservers Wi-Fi empty"
  [ -n "$dv" ] && steps="sudo ifconfig $dv destroy
$steps"
  steps="$steps
sudo dscacheutil -flushcache && sudo killall -HUP mDNSResponder"
  notif alert "网络仍未恢复，需手动处理" \
    "自动重启 Clash Verge 未能恢复公网（耗时 ${el}s）。请在终端依次执行以下命令，或直接重启 Mac。" \
    --component net-guard --persona kagemusha \
    --steps "$steps" \
    --advice "取证已存 ~/.dsh/logs/net-guard-captures/"
  return 1
}

# ---------- 主流程 ----------
MODE="${1:-run}"
if ! mkdir "$LOCK" 2>/dev/null; then
  # 上一轮还在跑 → 跳过；但锁超过 5 分钟视为残留（被 SIGKILL 时 EXIT trap 不执行）
  if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +5 2>/dev/null)" ]; then
    rmdir "$LOCK" 2>/dev/null
    mkdir "$LOCK" 2>/dev/null || exit 0
    log "清理了超过 5 分钟的残留锁"
  else
    exit 0
  fi
fi
printf '%s' "$$" >"$LOCK/pid" 2>/dev/null
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

if [ "$MODE" = "--heal" ]; then
  gw=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2; exit}')
  capture >/dev/null; heal; exit $?
fi

gw_ok=0; probe_gw && gw_ok=1
ip_ok=0;   probe_ip   && ip_ok=1
dns_ok=0;  probe_dns  && dns_ok=1
dir_ok=0;  probe_direct && dir_ok=1
prx_ok=0;  probe_proxy  && prx_ok=1
port_ok=0; probe_port && port_ok=1

if [ "$MODE" = "--check" ]; then
  printf 'gw=%s(%s) ip=%s dns=%s direct=%s proxy=%s port7897=%s app=%s tun=%s\n' \
    "$gw_ok" "${gw:-none}" "$ip_ok" "$dns_ok" "$dir_ok" "$prx_ok" "$port_ok" \
    "$(app_alive && echo up || echo down)" "$(tun_enabled && echo on || echo off)"
  exit 0
fi

# 健康
if [ "$dir_ok" = 1 ]; then
  [ -f "$LOGD/.net-guard-bad" ] && rm -f "$LOGD/.net-guard-bad"
  exit 0
fi

# 没开 TUN / Verge 没跑 → 不是本脚本的活
if ! tun_enabled; then log "TUN 未启用，跳过（direct_ok=0）"; exit 0; fi
if ! app_alive; then
  log "Clash Verge 未运行，跳过（由 clash-watch 负责拉起）"
  exit 0
fi

# 网关也不通 → 局域网问题，不重启 Verge
if [ "$gw_ok" = 0 ]; then
  log "网关不可达（gw=${gw:-none}）→ 判为局域网问题，不动 Clash"
  throttle_ok lan 600 && notif alert "本机网络中断：网关不可达" "默认网关 ${gw:-未知} ping 不通，不是 Clash 的问题" \
      --component net-guard --persona anna --advice "检查 Wi-Fi/网线、路由器"
  exit 0
fi

# 端口在、转发不通 = 典型 TUN 卡死；连续两次判定才动手
if [ -f "$LOGD/.net-guard-bad" ]; then
  log "二次确认：ip=${ip_ok} dns=${dns_ok} direct=${dir_ok} proxy=${prx_ok} —— 判定 TUN/DNS 层卡死"
  capture >/dev/null
  heal
  rm -f "$LOGD/.net-guard-bad"
  exit 0
fi

: >"$LOGD/.net-guard-bad"
log "一次告警级判定（ip=${ip_ok} dns=${dns_ok} proxy=${prx_ok}，第一次不处理，15s 后复核）"
sleep 15
if probe_direct; then
  log "复核已恢复，撤销判定"
  rm -f "$LOGD/.net-guard-bad"
  exit 0
fi
log "复核仍不通 → 取证并自愈"
capture >/dev/null
heal
rm -f "$LOGD/.net-guard-bad"
exit 0
