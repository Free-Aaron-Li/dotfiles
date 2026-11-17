#!/bin/bash
# net-guard.sh — 断网分层探测 + 分级自愈（2026-11-15 v2 重写）
# 由 com.user.net-guard（StartInterval=60）经 lib/job-run.sh --quiet 拉起。
#
# v1（2026-11-12）的三个致命缺陷，本版修掉：
#  ① 锁 bug：v1 用 `trap 'rmdir "$LOCK"'` 清理锁，但锁目录里有 pid 文件 ⇒ rmdir 必失败
#     ⇒ 第一次真正跑完后锁永久残留 ⇒ 之后每一拍都在 `mkdir 失败 → exit 0` 静默退出。
#     实测 2026-11-13 00:00 起守卫就是死的（.net-guard.lock 残留至今）。
#  ② 判活只看直连：`if [ "$dir_ok" = 1 ]; then exit 0` ⇒ 「直连通、代理通道死」这类最常见
#     的断网（本次故障）永远判健康，从不报警也从不自愈。
#  ③ 无唤醒感知：故障高度集中在睡醒后 0~40 秒，v1 只能等下一拍。
#
# 本版判活 = 网关 + IP 连通 + DNS(fake-ip) + 直连 + **代理通道** + 端口 + 进程 + TUN 全绿才算健康。
# 自愈阶梯按故障类型分层，且尽量不重启 App：
#   relay 类（直连通、代理死）：踢连接 → 切到自动组/最优节点 → 重建 TUN → 重启 App → Wi-Fi 断电重连
#   tun  类（直连也死）      ：重建 TUN → 重启 App → Wi-Fi 断电重连
#   lan  类（网关不通）      ：只告警，不动 Clash
set -uo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"
: "${HOME:=/Users/lijc}"
LOGD="${DSH_LOG_DIR:-$HOME/.dsh/logs}"
LOG="$LOGD/net-guard.log"
CAPD="$LOGD/net-guard-captures"
LOCK="$LOGD/.net-guard.lock"
BAD="$LOGD/.net-guard-bad"
LAST="$LOGD/.net-guard-last"
TSF="$LOGD/.net-guard-ts"
NOTIFY="$HOME/.files/dsh/bin/lib/notify.sh"
SOCK="/var/run/clash-verge-service/users/$(id -u)/verge-mihomo.sock"
CDIR="$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
APP_PROC="Clash Verge.app/Contents/MacOS/clash-verge"
MIXED="${NET_GUARD_MIXED:-127.0.0.1:7897}"
MASTER="${NET_GUARD_MASTER:-狗狗加速.com}"
DRILL="${NET_GUARD_DRILL:-0}"
DRYRUN="${NET_GUARD_DRYRUN:-0}"
mkdir -p "$LOGD" "$CAPD" 2>/dev/null || true

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG" 2>/dev/null; }
notif() {  # notif <level> <title> <msg> [extra args...]
  local lv="$1" t="$2" m="$3"; shift 3
  if [ "$DRILL" = 1 ]; then log "DRILL 通知：$lv $t $m $*"; return 0; fi
  "$NOTIFY" "$lv" "$t" "$m" "$@" >/dev/null 2>&1 || true
}
throttle_ok() {  # throttle_ok <kind> <secs>
  local f="$TSF.$1" now last=0
  now=$(date +%s)
  [ -f "$f" ] && last=$(cat "$f" 2>/dev/null || echo 0)
  if [ $((now - last)) -lt "${2:-600}" ]; then return 1; fi
  printf '%s' "$now" >"$f" 2>/dev/null
  return 0
}

# ---------- 锁（v2：pid 存活判定 + rm -rf，绝不留残锁） ----------
acquire_lock() {
  if [ -d "$LOCK" ]; then
    local lp; lp=$(cat "$LOCK/pid" 2>/dev/null || true)
    if [ -n "$lp" ] && kill -0 "$lp" 2>/dev/null; then
      log "上一拍仍在运行（pid $lp），跳过"
      exit 0
    fi
    log "清理残留锁（pid ${lp:-none} 已不存在）"
    rm -rf "$LOCK" 2>/dev/null || true
  fi
  mkdir "$LOCK" 2>/dev/null || { log "锁竞争失败，跳过"; exit 0; }
  printf '%s' "$$" >"$LOCK/pid" 2>/dev/null || true
  trap 'rm -rf "$LOCK" 2>/dev/null || true' EXIT
}

# ---------- 探针 ----------
mi()      { curl -s -m 6 --unix-socket "$SOCK" "http://localhost$1" 2>/dev/null; }
mi_patch() { curl -s -m 6 -X PATCH --unix-socket "$SOCK" -H 'Content-Type: application/json' -d "$2" "http://localhost$1" 2>/dev/null; }
mi_put()  { curl -s -m 6 -X PUT --unix-socket "$SOCK" -H 'Content-Type: application/json' -d "$2" "http://localhost$1" 2>/dev/null; }

tun_dev() { ifconfig 2>/dev/null | awk '/^utun/{d=$1; sub(":","",d)} /inet 198\.18\.0\.1 /{print d; exit}'; }
probe_gw() {
  GW=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2; exit}')
  [ -n "${GW:-}" ] || return 1
  ping -c 1 -W 800 -t 2 "$GW" >/dev/null 2>&1
}
probe_ip() {
  nc -z -G 2 -w 2 223.5.5.5 443 >/dev/null 2>&1 && return 0
  nc -z -G 2 -w 2 1.1.1.1 443 >/dev/null 2>&1
}
probe_dns() {  # fake-ip 引擎：随机新域名必须拿到 198.18.x
  local out
  out=$(dig +short +time=2 +tries=1 @127.0.0.1 -p 5335 "ng${RANDOM}${RANDOM}.$(date +%s).example.org" 2>/dev/null | head -1)
  case "${out:-}" in 198.18.*) return 0;; esac
  return 1
}
probe_dns_real() {  # 真实解析路径（走 DoH/DoT 上游）
  local out
  out=$(dig +short +time=2 +tries=1 @127.0.0.1 -p 5335 www.apple.com 2>/dev/null | head -1)
  [ -n "${out:-}" ]
}
probe_direct() {
  local c
  c=$(curl -s -m 6 -o /dev/null -w '%{http_code}' http://captive.apple.com/hotspot-detect.html 2>/dev/null || echo 000)
  [ "$c" = 200 ] && return 0
  c=$(curl -s -m 6 -o /dev/null -w '%{http_code}' http://www.baidu.com 2>/dev/null || echo 000)
  [ "$c" = 200 ]
}
probe_proxy() {
  local c
  c=$(curl -s -m 8 -o /dev/null -w '%{http_code}' -x "http://$MIXED" https://api.telegram.org 2>/dev/null || echo 000)
  case "$c" in 200|301|302|404) return 0;; esac
  c=$(curl -s -m 8 -o /dev/null -w '%{http_code}' -x "http://$MIXED" https://www.gstatic.com/generate_204 2>/dev/null || echo 000)
  case "$c" in 204|200) return 0;; esac
  PROXY_CODE="${c:-000}"
  return 1
}
probe_port() { nc -z -G 1 -w 1 127.0.0.1 "${MIXED##*:}" >/dev/null 2>&1; }
app_alive()  { pgrep -f "$APP_PROC" >/dev/null 2>&1; }
tun_enabled() { grep -qs 'enable_tun_mode: true' "$CDIR/verge.yaml"; }
probe_tunroute() {  # 内核路由是否真的走 TUN：enable_tun_mode=true 不代表路由已挂到 TUN 上
  local line gw ifc dev
  line="$(route -n get 1.1.1.1 2>/dev/null)" || return 1
  gw="$(printf '%s\n' "$line" | awk '/gateway:/{print $2}')"
  ifc="$(printf '%s\n' "$line" | awk '/interface:/{print $2}')"
  dev="$(tun_dev)"
  [ "$gw" = "198.18.0.1" ] && return 0
  [ -n "$dev" ] && [ "$ifc" = "$dev" ] && return 0
  return 1
}

# ---------- mihomo 操作 ----------
urlenc() { python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$1" 2>/dev/null; }
master_now() { mi /proxies | python3 -c '
import sys,json
d=json.load(sys.stdin).get("proxies",{})
print((d.get(sys.argv[1]) or {}).get("now") or "")' "$MASTER" 2>/dev/null; }
proxy_delay() {  # proxy_delay <name> -> 数字或空
  local e; e=$(urlenc "$1")
  curl -s -m 8 --unix-socket "$SOCK" \
    "http://localhost/proxies/$e/delay?timeout=5000&url=$(urlenc 'http://www.gstatic.com/generate_204')" 2>/dev/null \
    | python3 -c 'import sys,json
try:
    d=json.load(sys.stdin); print(d.get("delay") or "")
except Exception: print("")' 2>/dev/null; }
pick_auto_group() {  # 优先 Fallback，其次 URLTest
  mi /proxies | python3 -c '
import sys,json
d=json.load(sys.stdin).get("proxies",{})
best=None
for n,p in d.items():
    t=p.get("type")
    if t in ("Fallback","URLTest") and (p.get("all") or []):
        best=n
        if t=="Fallback": break
print(best or "")' 2>/dev/null; }
kick_conns() { curl -s -m 6 -X DELETE --unix-socket "$SOCK" http://localhost/connections >/dev/null 2>&1; }

# ---------- 健康评估 ----------
evaluate() {
  GW_OK=0; IP_OK=0; DNS_OK=0; DNSR_OK=0; DIR_OK=0; PRX_OK=0; PORT_OK=0; APP_OK=0; TUN_OK=0; TRT_OK=0
  probe_gw && GW_OK=1
  probe_ip && IP_OK=1
  probe_dns && DNS_OK=1
  probe_dns_real && DNSR_OK=1
  probe_direct && DIR_OK=1
  probe_proxy && PRX_OK=1
  probe_port && PORT_OK=1
  app_alive && APP_OK=1
  tun_enabled && TUN_OK=1
  probe_tunroute && TRT_OK=1
}
status_line() {
  printf 'gw=%s(%s) ip=%s dns=%s dns_real=%s direct=%s proxy=%s port7897=%s app=%s tun=%s tun_route=%s\n' \
    "$GW_OK" "${GW:-none}" "$IP_OK" "$DNS_OK" "$DNSR_OK" "$DIR_OK" "$PRX_OK" "$PORT_OK" \
    "$( [ "$APP_OK" = 1 ] && echo up || echo down )" "$( [ "$TUN_OK" = 1 ] && echo on || echo off )" \
    "$( [ "$TRT_OK" = 1 ] && echo on || echo OFF )"
}
healthy() { [ "$GW_OK$IP_OK$DNS_OK$DIR_OK$PRX_OK$PORT_OK$APP_OK$TUN_OK$TRT_OK" = 111111111 ]; }

# ---------- 取证 ----------
capture() {
  local f="$CAPD/$(date '+%Y%m%d-%H%M%S').txt"
  {
    echo "== net-guard capture $(date '+%F %T') =="
    echo "-- uptime/boot --"; uptime; sysctl -n kern.boottime 2>/dev/null
    echo "-- pmset last wake/sleep --"; pmset -g log 2>/dev/null | grep -iE "Entering Sleep|Wake from|DarkWake" | tail -6
    echo "-- status --"; status_line
    echo "-- master group --"; echo "now=$(master_now)"
    echo "-- wifi power --"; networksetup -getairportpower en0 2>/dev/null
    echo "-- dns service --"; networksetup -getdnsservers "Wi-Fi" 2>/dev/null
    echo "-- scutil resolver #1 --"; scutil --dns 2>/dev/null | head -12
    echo "-- default route --"; route -n get default 2>/dev/null
    echo "-- tun iface --"; ifconfig "$(tun_dev)" 2>/dev/null | head -8
    echo "-- utun routes --"; netstat -rn -f inet 2>/dev/null | grep -E "utun|198\.18" | head -10
    echo "-- dig fake-ip --"; dig +short +time=2 +tries=1 @127.0.0.1 -p 5335 "probe$(date +%s).example.org" 2>/dev/null
    echo "-- dig real --"; dig +short +time=2 +tries=1 @127.0.0.1 -p 5335 www.apple.com 2>/dev/null | head -3
    echo "-- curl timings --"
    curl -s -m 8 -o /dev/null -w 'direct=%{http_code} t=%{time_total}\n' http://captive.apple.com/hotspot-detect.html 2>/dev/null
    curl -s -m 8 -o /dev/null -w 'proxy =%{http_code} t=%{time_total}\n' -x "http://$MIXED" https://api.telegram.org 2>/dev/null
    echo "-- proxy delay (master) --"; echo "$(master_now) → $(proxy_delay "$(master_now)")ms"
    echo "-- connections --"; mi /connections | python3 -c 'import sys,json;d=json.load(sys.stdin);print("count",len(d.get("connections") or []))' 2>/dev/null
    echo "-- mihomo configs(tun) --"; mi /configs | python3 -c 'import sys,json;d=json.load(sys.stdin);print(json.dumps(d.get("tun"),ensure_ascii=False))' 2>/dev/null
    echo "-- verge log tail --"; tail -n 15 "$CDIR/logs/latest.log" 2>/dev/null
  } >"$f" 2>&1
  ls -1t "$CAPD"/*.txt 2>/dev/null | tail -n +21 | xargs -r rm -f 2>/dev/null
  log "取证 → $f"
}

# ---------- 自愈 ----------
wait_recover() {  # wait_recover <secs>
  local i
  for i in $(seq 1 "${1:-20}"); do
    sleep 1
    probe_port && probe_direct && probe_tunroute && return 0
  done
  return 1
}
heal_relay() {
  log "自愈[relay]：踢掉现有连接（强制重拨）"
  kick_conns; sleep 2
  evaluate; [ "$PRX_OK" = 1 ] && { log "relay 自愈成功：踢连接后代理恢复"; return 0; }

  local auto_g; auto_g=$(pick_auto_group)
  if [ -n "$auto_g" ] && [ "$auto_g" != "$(master_now)" ]; then
    log "自愈[relay]：切换代理组 $MASTER → $auto_g"
    mi_put "/proxies/$(urlenc "$MASTER")" "{\"name\":\"$auto_g\"}" >/dev/null 2>&1
    sleep 3; evaluate; [ "$PRX_OK" = 1 ] && { log "relay 自愈成功：已切到自动组 $auto_g"; return 0; }
  fi
  return 1
}
heal_tun() {
  # 先便宜地试「只开 TUN」：TUN 被关掉 / 路由没挂上时这一步就够
  log "自愈[tun]：先尝试直接启用 TUN 并等路由落位"
  mi_patch /configs '{"tun":{"enable":true}}' >/dev/null 2>&1
  wait_recover 8 && { log "tun 自愈成功：直接启用 TUN 后恢复"; return 0; }

  log "自愈[tun]：重建 TUN（关→开，不重启 App）"
  mi_patch /configs '{"tun":{"enable":false}}' >/dev/null 2>&1
  sleep 3
  mi_patch /configs '{"tun":{"enable":true}}' >/dev/null 2>&1
  wait_recover 25 && { log "tun 自愈成功：TUN 重建后恢复"; return 0; }
  return 1
}
heal_app() {
  log "自愈[app]：重启 Clash Verge"
  perl -e 'alarm 8; exec @ARGV' osascript -e 'quit app "Clash Verge"' >/dev/null 2>&1 || true
  local i
  for i in $(seq 1 15); do sleep 1; app_alive || break; done
  app_alive && pkill -f "$APP_PROC" >/dev/null 2>&1
  sleep 2
  open -a "Clash Verge" >/dev/null 2>&1 || true
  wait_recover 40 && { evaluate; [ "$PRX_OK" = 1 ] && { log "app 自愈成功：重启 Verge 后恢复"; return 0; }; }
  return 1
}
heal_wifi() {
  log "自愈[wifi]：Wi-Fi 断电重连"
  networksetup -setairportpower en0 off >/dev/null 2>&1
  sleep 4
  networksetup -setairportpower en0 on >/dev/null 2>&1
  local i
  for i in $(seq 1 30); do sleep 2; route -n get default >/dev/null 2>&1 && break; done
  wait_recover 30 && { evaluate; [ "$PRX_OK" = 1 ] && { log "wifi 自愈成功：Wi-Fi 重连后恢复"; return 0; }; }
  return 1
}
maybe_heal() {  # 防抖：240s 内只自愈一次，避免 60s 一拍反复重启
  if ! throttle_ok heal 240; then
    log "距上次自愈不足 240s → 本轮只记日志不动手（防抖）"
    return 1
  fi
  heal "$1"
}
manual_steps() {
  local t; t=$(tun_dev)
  printf 'sudo ifconfig %s destroy；sudo networksetup -setdnsservers Wi-Fi empty；dscacheutil -flushcache && killall -HUP mDNSResponder' "${t:-utun1024}"
}
heal() {  # heal <class>
  local class="${1:-relay}" step
  if [ "$DRYRUN" = 1 ]; then log "DRYRUN：本应执行 $class 类自愈阶梯"; return 1; fi
  notif warn "断网自愈中" "检测到${class}类断网（进程/端口仍在），开始自动修复" \
    --component net-guard --persona anna --cause "Clash Verge ${class} 路径失效" \
    --advice "自愈失败会再告警并给手动步骤"
  if [ "$class" = relay ]; then
    heal_relay && { notif info "网络已恢复" "代理通道已自动恢复（未重启 App）" --component net-guard --persona anna; return 0; }
    heal_tun   && { notif info "网络已恢复" "重建 TUN 后恢复" --component net-guard --persona anna; return 0; }
  else
    heal_tun   && { notif info "网络已恢复" "重建 TUN 后恢复" --component net-guard --persona anna; return 0; }
  fi
  heal_app  && { notif info "网络已恢复" "重启 Clash Verge 后恢复" --component net-guard --persona anna; return 0; }
  heal_wifi && { notif info "网络已恢复" "Wi-Fi 重连后恢复" --component net-guard --persona anna; return 0; }
  evaluate
  notif alert "断网自愈失败：需要手动处理" "自动阶梯（踢连接→切组→重建TUN→重启Verge→Wi-Fi重连）全部未恢复" \
    --component net-guard --persona kagemusha --cause "TUN/路由/DNS 残留或节点全部不可用" \
    --steps "$(manual_steps)" --sticky
  return 1
}

# ---------- 主流程 ----------
acquire_lock
MODE="${1:-run}"
evaluate
NOW=$(date +%s)
PREV=$(cat "$LAST" 2>/dev/null || echo 0)
GAP=$((NOW - PREV))
printf '%s' "$NOW" >"$LAST" 2>/dev/null || true
WAKE=0
[ "$PREV" -gt 0 ] && [ "$GAP" -gt 150 ] && WAKE=1

case "$MODE" in
  --check)
    status_line
    [ "$WAKE" = 1 ] && echo "wake_gap=${GAP}s"
    exit 0;;
  --capture)
    capture; exit 0;;
  --heal)
    capture >/dev/null 2>&1
    if [ "$GW_OK" = 0 ]; then log "--heal：网关不通，拒绝对 Clash 动手"; exit 1; fi
    if [ "$DIR_OK" = 1 ] && [ "$PRX_OK" = 0 ]; then heal relay
    elif [ "$DIR_OK" = 0 ]; then heal tun
    else log "--heal：各项正常，无需处理"; exit 0; fi
    exit $?;;
esac

# 健康 → 清标记退出
if healthy; then
  [ -f "$BAD" ] && rm -f "$BAD"
  exit 0
fi
log "不健康：$(status_line)$( [ "$WAKE" = 1 ] && echo " wake_gap=${GAP}s" )"

# 不是本脚本的活
if [ "$TUN_OK" = 0 ]; then log "TUN 未启用，跳过"; exit 0; fi
if [ "$APP_OK" = 0 ]; then log "Clash Verge 未运行，交给 clash-watch"; exit 0; fi

# 局域网问题不动 Clash
if [ "$GW_OK" = 0 ]; then
  log "网关不可达（gw=${GW:-none}）→ 局域网问题"
  throttle_ok lan 600 && notif alert "本机网络中断：网关不可达" "默认网关 ${GW:-未知} ping 不通，不是 Clash 的问题" \
    --component net-guard --persona anna --advice "检查 Wi-Fi/网线、路由器"
  exit 0
fi

if [ "$DIR_OK" = 1 ] && [ "$PRX_OK" = 0 ]; then CLASS=relay; else CLASS=tun; fi
log "判定 $CLASS 类断网（直连=${DIR_OK} 代理=${PRX_OK} dns=${DNS_OK}）"

# 唤醒后或长期未跑：单拍即修复（故障高度集中在睡醒后 0~40s）
if [ "$WAKE" = 1 ]; then
  log "疑似唤醒（gap=${GAP}s）→ 立即取证并自愈"
  capture >/dev/null 2>&1
  maybe_heal "$CLASS"; exit $?
fi

# 常规：两拍确认，避免瞬时抖动
if [ -f "$BAD" ]; then
  log "二次确认：$(status_line) → 取证并自愈"
  capture >/dev/null 2>&1
  maybe_heal "$CLASS"; rm -f "$BAD"; exit $?
fi
: >"$BAD"
log "一次判定，15s 后复核"
sleep 15
evaluate
if healthy; then log "复核已恢复，撤销判定"; rm -f "$BAD"; exit 0; fi
if [ "$DIR_OK" = 1 ] && [ "$PRX_OK" = 0 ]; then CLASS=relay; else CLASS=tun; fi
log "复核仍不健康 → 取证并自愈（$CLASS）"
capture >/dev/null 2>&1
maybe_heal "$CLASS"; rm -f "$BAD"; exit $?
