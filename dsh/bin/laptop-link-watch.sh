#!/bin/bash
# ~/.files/dsh/bin/laptop-link-watch.sh — 游戏本链路轻量看门（先生 2026-09-27 令）
#
#   ① 与游戏本通信中断（连续 FAIL_CONFIRM 拍探不通 10.10.10.13:11434）
#        · 另一台叠加网节点也不通 / easytier-core 不在 ⇒ 归因「Mac 侧叠加网故障」→ alert（kagemusha）
#        · 另一台节点还通 + 游戏本主机层（SSH 22）不通 ⇒ 归因「游戏本主机离线」→ 只记日志
#        · 另一台节点还通 + 游戏本主机层通 ⇒ 归因「游戏本在线但 ollama 未运行（ollama_off）」→ 只记日志
#          ★ 2026-09-30（先生令）：此前只有 ollama 层探针，会把「ollama 没起来」误报成「游戏本离线」。
#           实测那次是 Mac 自己的停机请求（hindsight-route.sh:800）杀了 ollama，llama-server 孤儿抱住
#           6.8GB 显存；现由游戏本侧 ollama-vram-guard.ps1 每 3 分钟按功耗/显存自动拉起并清孤儿。
#          ★ 2026-10-05（先生令）：升级 critical 的条件此前漏排除 ollama_off ⇒ 归因明明是
#           「游戏本在线、ollama 未运行」，通知却硬编码成「🔴 Mac 侧叠加网仍未恢复 / Mac 这侧断网」，
#           与事实相反（先生 23:34 收到的正是这条）。现：① ollama_off 永不升级 critical
#           （本地策略停机只记日志，非策略停机发一次 info）；② 升级文案按归因分流。
#   ② Mac 侧叠加网故障（仅归因 mac/mac_noproc）持续 ESCALATE_SECS(默认 1800) → 升级 critical（夜间也不静音）
#      ★ 2026-10-01（先生令）：若本机（Mac）自己已无外网（锚点 ping 不通），远端/叠加网不可用属预期
#        ⇒ 归因 offline：只记日志、不 alert、不升级 critical（离线时弹「叠加网故障+重启命令」没有意义）。
#   ★ 2026-11-16（先生令「收一收」）：本脚本所有通知标题一律以「本地算力链路」开头，
#     并与 ECAS 监控通道告警互指——两条链路共用同一张叠加网，但断的影响面不同
#     （本条只影响 hindsight 本地大模型，不涉及 ECAS 采集/看板），避免 11-16 08:30
#     那次「Mac 侧叠加网仍未恢复」被误读成 ECAS/整网故障。
#   ③ 通信恢复 → alert「✅ 本地算力已启动」+ 算力源明细（档位/模型/端点/游戏本模型表/中断时长/归因）
#   ④ ★ 2026-10-15（先生令「按推荐运行」）：归因 mac/mac_noproc 时**自动重启 EasyTier**，不再只弹提示。
#      机制＝一次性安装 /etc/sudoers.d/easytier-watch（免密只授权这一条 kickstart），看门拍即可自愈；
#      限流：相邻两次 ≥ ET_RESTART_MIN_GAP(600s)、ET_RESTART_WINDOW(3600s) 内最多 ET_RESTART_MAX(3) 次；
#      未装免密授权 ⇒ 命令被拒时降级为 warn（保留手工 RESTART_HINT），不影响既有告警语义。
#
# 由 launchd 每 60s 触发（com.user.laptop-link-watch，经 lib/job-run.sh --quiet 外壳）。
# 探针只用 nc/curl（带硬超时）：easytier 卡死时 ssh 会「握手成功但数据不动」而挂住数分钟。
# 测试钩子：LINKWATCH_LAPTOP_CMD / LINKWATCH_PEER_CMD / LINKWATCH_EASYTIER_CMD / LINKWATCH_NOTIFY_CMD
#           LINKWATCH_STATE / LINKWATCH_LOGDIR / LINKWATCH_NOW / LINKWATCH_TIER_ENV
set -uo pipefail

MODE="${1:-tick}"
NOW="${LINKWATCH_NOW:-$(date +%s)}"

LAPTOP_IP="${LINKWATCH_LAPTOP_IP:-10.10.10.13}"
OLLAMA_PORT="${LINKWATCH_OLLAMA_PORT:-11434}"
PEER_IP="${LINKWATCH_PEER_IP:-10.10.10.11}"      # ubuntu-Super-Server：用来区分「Mac 侧断」还是「游戏本离线」
PEER_PORT="${LINKWATCH_PEER_PORT:-22}"
LAPTOP_HOST_PORT="${LINKWATCH_LAPTOP_HOST_PORT:-22}"   # ★ 2026-09-30 主机层探针：区分「主机离线」与「ollama 未运行」
LAPTOP_NAME="${LINKWATCH_LAPTOP_NAME:-oranpear}"

NOTIFY="${LINKWATCH_NOTIFY_CMD:-$HOME/.files/dsh/bin/lib/notify.sh}"
LOGDIR="${LINKWATCH_LOGDIR:-$HOME/.dsh/logs}"
LOG="$LOGDIR/laptop-link-watch.log"
STATE="${LINKWATCH_STATE:-$HOME/.dsh/laptop-link-state}"
TIER_ENV="${LINKWATCH_TIER_ENV:-$HOME/.hindsight/profiles/coding-agent.env}"

LAPTOP_CMD="${LINKWATCH_LAPTOP_CMD:-}"           # 0=端点应答；非 0=不通（测试注入）
PEER_CMD="${LINKWATCH_PEER_CMD:-}"
LAPTOP_HOST_CMD="${LINKWATCH_LAPTOP_HOST_CMD:-}"        # 测试注入：主机层探针
STOP_REQUESTED="${LINKWATCH_STOP_REQUESTED:-$HOME/.dsh/laptop-stop-requested}"   # route.sh 主动停机标记
EASYTIER_CMD="${LINKWATCH_EASYTIER_CMD:-}"       # 输出 pid（可为空）

FAIL_CONFIRM="${LINKWATCH_FAIL_CONFIRM:-3}"      # 连续 N 拍不通 → 判中断
ESCALATE_SECS="${LINKWATCH_ESCALATE_SECS:-1800}" # Mac 侧故障持续多久 → 升级 critical
NC_TIMEOUT="${LINKWATCH_NC_TIMEOUT:-5}"
CURL_TIMEOUT="${LINKWATCH_CURL_TIMEOUT:-5}"
EASYTIER_LOG="${LINKWATCH_EASYTIER_LOG:-/tmp/easytier.log}"
NET_ANCHOR="${LINKWATCH_NET_ANCHOR:-223.5.5.5}"   # ★ 2026-10-01 本机外网锚点
NET_ONLINE_CMD="${LINKWATCH_NET_ONLINE_CMD:-}"    # 测试注入：本机外网探针
RESTART_HINT='osascript -e '"'"'do shell script "/bin/launchctl kickstart -k system/com.easytier.daemon" with administrator privileges'"'"''
# ★ 2026-10-15：叠加网卡死时自愈（root LaunchDaemon 是 KeepAlive=true，但卡死时进程不退出 ⇒ 只能 kickstart）
ET_RESTART="${LINKWATCH_ET_RESTART:-1}"                        # 1=自动重启
ET_RESTART_CMD="${LINKWATCH_ET_RESTART_CMD:-/usr/bin/sudo -n /bin/launchctl kickstart -k system/com.easytier.daemon}"
ET_RESTART_MIN_GAP="${LINKWATCH_ET_RESTART_MIN_GAP:-600}"      # 相邻两次自动重启最小间隔（秒）
ET_RESTART_MAX="${LINKWATCH_ET_RESTART_MAX:-3}"                # 每窗口最多自动重启次数
ET_RESTART_WINDOW="${LINKWATCH_ET_RESTART_WINDOW:-3600}"       # 计数窗口（秒）
ET_RESTART_WAIT="${LINKWATCH_ET_RESTART_WAIT:-6}"              # 重启后等待再回探（秒）

mkdir -p "$LOGDIR" 2>/dev/null
log(){ echo "[$(date -r "$NOW" '+%F %T')] $*" >> "$LOG"; }
nlog(){ local lvl="$1" title="$2" msg="$3"; shift 3
  [ -x "$NOTIFY" ] || return 0
  "$NOTIFY" "$lvl" "$title" "$msg" --component laptop-link "$@" >>"$LOG" 2>&1 || true; }

# ---------- 状态文件（整份读写，键固定） ----------
f_state=""; f_fail="0"; f_ok="0"; f_down_since=""; f_esc="0"; f_attr=""; f_last_up=""
f_et_n=""; f_et_win=""; f_et_last=""
st_load(){ [ -f "$STATE" ] || return 0
  f_state=$(awk -F= '$1=="state"{print $2; exit}' "$STATE")
  f_fail=$(awk -F= '$1=="fail_streak"{print $2; exit}' "$STATE")
  f_ok=$(awk -F= '$1=="ok_streak"{print $2; exit}' "$STATE")
  f_down_since=$(awk -F= '$1=="down_since"{print $2; exit}' "$STATE")
  f_esc=$(awk -F= '$1=="escalated"{print $2; exit}' "$STATE")
  f_attr=$(awk -F= '$1=="last_attr"{print $2; exit}' "$STATE")
  f_last_up=$(awk -F= '$1=="last_up"{print $2; exit}' "$STATE")
  f_et_n=$(awk -F= '$1=="et_restarts"{print $2; exit}' "$STATE")
  f_et_win=$(awk -F= '$1=="et_restart_win"{print $2; exit}' "$STATE")
  f_et_last=$(awk -F= '$1=="et_last_restart"{print $2; exit}' "$STATE"); }
st_save(){ mkdir -p "$(dirname "$STATE")" 2>/dev/null
  { echo "state=${f_state:-init}"; echo "fail_streak=${f_fail:-0}"; echo "ok_streak=${f_ok:-0}"
    echo "down_since=${f_down_since:-}"; echo "escalated=${f_esc:-0}"
    echo "last_attr=${f_attr:-}"; echo "last_up=${f_last_up:-}"
    echo "et_restarts=${f_et_n:-0}"; echo "et_restart_win=${f_et_win:-0}"
    echo "et_last_restart=${f_et_last:-0}"; } > "$STATE"; }
num(){ case "$1" in ''|*[!0-9]*) echo "${2:-0}";; *) echo "$1";; esac; }

fmt_dur(){ local s; s=$(num "$1" -1); [ "$s" -lt 0 ] && { echo "未知"; return; }
  if [ "$s" -lt 60 ]; then echo "${s} 秒"; elif [ "$s" -lt 3600 ]; then echo "$((s/60)) 分 $((s%60)) 秒"
  else echo "$((s/3600)) 小时 $(((s%3600)/60)) 分"; fi; }
hm(){ date -r "$(num "$1" "$NOW")" '+%H:%M' 2>/dev/null; }

# ---------- 探针 ----------
tcp_ok(){ nc -z -G "$NC_TIMEOUT" -w "$NC_TIMEOUT" "$1" "$2" >/dev/null 2>&1; }
laptop_http_ok(){ [ -n "$LAPTOP_CMD" ] && { "$LAPTOP_CMD" >/dev/null 2>&1; return $?; }
  curl -fs -m "$CURL_TIMEOUT" -o /dev/null "http://$LAPTOP_IP:$OLLAMA_PORT/api/version" 2>/dev/null; }
peer_ok(){ [ -n "$PEER_CMD" ] && { "$PEER_CMD" >/dev/null 2>&1; return $?; }; tcp_ok "$PEER_IP" "$PEER_PORT"; }
laptop_host_ok(){ [ -n "$LAPTOP_HOST_CMD" ] && { "$LAPTOP_HOST_CMD" >/dev/null 2>&1; return $?; }
  tcp_ok "$LAPTOP_IP" "$LAPTOP_HOST_PORT"; }
net_online(){ [ -n "$NET_ONLINE_CMD" ] && { "$NET_ONLINE_CMD" >/dev/null 2>&1; return $?; }
  ping -c 1 -t 2 "$NET_ANCHOR" >/dev/null 2>&1; }
easytier_pid(){ if [ -n "$EASYTIER_CMD" ]; then "$EASYTIER_CMD" 2>/dev/null | head -1
  else pgrep -f 'easytier-core' 2>/dev/null | head -1; fi; }
laptop_models(){ [ -n "$LAPTOP_CMD" ] && { echo "（测试注入）"; return; }
  local m="" x
  for x in $(curl -fs -m "$CURL_TIMEOUT" "http://$LAPTOP_IP:$OLLAMA_PORT/api/tags" 2>/dev/null \
    | grep -o '"name":"[^"]*"' | cut -d'"' -f4); do m="${m}${m:+, }${x}"; done
  echo "${m:-（模型表未取到）}"; }
tier_info(){ local t m u
  t=$(grep -E '^HINDSIGHT_ROUTE_TIER=' "$TIER_ENV" 2>/dev/null | head -1 | cut -d= -f2)
  m=$(grep -E '^HINDSIGHT_API_LLM_MODEL=' "$TIER_ENV" 2>/dev/null | head -1 | cut -d= -f2)
  u=$(grep -E '^HINDSIGHT_API_LLM_BASE_URL=' "$TIER_ENV" 2>/dev/null | head -1 | cut -d= -f2)
  echo "${t:-未知}|${m:-未知}|${u:-未知}"; }
tier_label(){ case "$1" in day) echo "白天档（算力源=游戏本）";; night) echo "夜间档（算力源=游戏本，降噪限频）"
  ;; mac) echo "本机 Mac 兜底档（算力源=本机 qwen3-4b-16k）";; *) echo "未知档";; esac; }
attr_label(){ case "$1" in mac|mac_noproc) echo "Mac 侧叠加网故障（EasyTier 卡死 / 未运行，已重启）"
  ;; laptop) echo "游戏本主机离线（已回线）" ;;
  ollama_off) echo "游戏本在线，ollama 服务未运行（停机后未拉起 / 孤儿 runner 占显存）" ;;
  offline) echo "本机（Mac）无外网 ⇒ 远端算力不可用属预期" ;; *) echo "未记录" ;; esac; }
et_log_tail(){ [ "$EASYTIER_LOG" = "-" ] && { echo "（未读）"; return; }
  local t; t=$(tail -1 "$EASYTIER_LOG" 2>/dev/null | tr -d '\r' | cut -c1-160)
  echo "${t:-（读不到 /tmp/easytier.log）}"; }

# ---------- 播报 ----------
alert_mac_fault(){ local pid="$1" pe="$2" tier
  tier=$(tier_info | cut -d'|' -f1)
  nlog alert "⚠️ 本地算力链路中断（Mac 侧叠加网故障）" \
    "游戏本与另一台叠加网节点同时不可达 ⇒ 断的是 Mac 这侧，不是游戏本离线；本地算力已落本机兜底" \
    --persona kagemusha \
    --points "影响面：仅本地算力（hindsight）链路，不涉及 ECAS 采集/看板；easytier-core pid=${pid:-（未运行）}；ubuntu 节点($PEER_IP:$PEER_PORT)=$( [ "$pe" = 1 ] && echo 通 || echo 不通 )；hindsight 档位=${tier}（$(tier_label "$tier")）；/tmp/easytier.log 末行：$(et_log_tail)" \
    --cause "EasyTier 进程可能卡死（2026-09-27 08:35 那次：进程活着、0% CPU、13 分钟零日志、重连计数冻结在 1428）" \
    --advice "重启一条命令即可（会弹管理员授权框）：${RESTART_HINT}" ; }

escalate_mac_fault(){ local pid="$1" dur="$2" attr="${3:-mac}"
  # ★ 2026-10-05 先生令：升级文案必须按归因分流。此前文案硬编码「Mac 侧叠加网」，
  #   而升级条件漏排除 ollama_off ⇒ 归因明明是「游戏本在线、ollama 未运行」，
  #   通知却写成「Mac 这侧断网」，与事实相反（先生 2026-10-05 23:34 收到的正是这条）。
  case "$attr" in
    mac|mac_noproc)
      nlog critical "🔴 本地算力链路中断仍未恢复（Mac 侧叠加网故障）" \
        "Mac 这侧断网已持续 ${dur}，本地算力一直跑本机兜底（游戏本算力用不上）；"
        "只影响 hindsight 本地大模型，不涉及 ECAS 采集/看板" \
        --persona kagemusha \
        --points "easytier-core pid=${pid:-（未运行）}；见 ~/.dsh/logs/laptop-link-watch.log；先前那条 alert 里的重启命令可直接粘到终端；若同时看到「ECAS 监控通道失联」，两条链路共用同一张叠加网 ⇒ 优先按叠加网本地端排查" \
        --cause "Mac 侧叠加网故障持续未恢复（多为 EasyTier 卡死且无自动重启）" \
        --advice "执行：${RESTART_HINT}" ;;
    *)
      nlog critical "🔴 远端本地算力持续不可用（归因 ${attr}）" \
        "已持续 ${dur}；归因=${attr}（$(attr_label "$attr")）——不是 Mac 侧叠加网断线" \
        --persona kagemusha \
        --points "游戏本 ${LAPTOP_IP}:${LAPTOP_HOST_PORT}（主机层）/ ${LAPTOP_IP}:${OLLAMA_PORT}（ollama 层）；见 ~/.dsh/logs/laptop-link-watch.log" \
        --cause "归因 ${attr}：$(attr_label "$attr")" \
        --advice "游戏本主机在线时可用：ssh test_@${LAPTOP_IP} 'schtasks /Run /TN ollama-day-start'（会话活跃时 route.sh 也会自动拉起）" ;;
  esac; }

announce_recovery(){ local dur="$1" pid="$2" pe="$3" ds="$4"
  local ti tier model url label why
  ti=$(tier_info); tier=$(echo "$ti" | cut -d'|' -f1); model=$(echo "$ti" | cut -d'|' -f2); url=$(echo "$ti" | cut -d'|' -f3)
  label=$(tier_label "$tier")
  why=$(attr_label "$f_attr")
  local src
  if [ "$tier" = mac ]; then
    src="游戏本链路已就绪，但 hindsight 仍在【本机 Mac 兜底】（${model}）—— route.sh 下一拍会按窗口/显存判定切回游戏本"
  else
    src="算力源：游戏本 ${model} @ ${url}"
  fi
  nlog alert "✅ 本地算力已启动" \
    "与游戏本 ${LAPTOP_NAME}（${LAPTOP_IP}:${OLLAMA_PORT}）通信恢复 —— ${src}" \
    --persona anna \
    --points "中断 ${dur}（$(hm "$ds") → $(hm "$NOW")）；上次中断归因：${why}；当前档位：${tier} = ${label}；游戏本可用模型：$(laptop_models)；easytier-core pid=${pid:-（未运行）}；另一叠加网节点($PEER_IP:$PEER_PORT)=$( [ "$pe" = 1 ] && echo 通 || echo 不通 )" \
    --cause "叠加网与游戏本 ollama 端点（/api/version）重新应答" \
    --advice "无需操作；若长时间仍走本机兜底，看 ~/.dsh/hindsight-route.log 的档位判定" ; }

# ---------- 叠加网自愈（2026-10-15 先生令） ----------
et_auto_restart(){ local pid="$1" attr="$2" n win last gap rc ok2 pe2
  if [ "$ET_RESTART" != 1 ]; then log "自动重启 EasyTier：已关闭（LINKWATCH_ET_RESTART=${ET_RESTART}）"; return 0; fi
  n=$(num "$f_et_n" 0); win=$(num "$f_et_win" 0); last=$(num "$f_et_last" 0)
  [ "$win" = 0 ] && win="$NOW"
  if [ $((NOW - win)) -ge "$ET_RESTART_WINDOW" ]; then win="$NOW"; n=0; fi
  gap=$((NOW - last))
  if [ "$last" != 0 ] && [ "$gap" -lt "$ET_RESTART_MIN_GAP" ]; then
    f_et_n="$n"; f_et_win="$win"
    log "自动重启 EasyTier：跳过（距上次 ${gap}s < ${ET_RESTART_MIN_GAP}s）"; return 0; fi
  if [ "$n" -ge "$ET_RESTART_MAX" ]; then
    f_et_n="$n"; f_et_win="$win"
    log "自动重启 EasyTier：跳过（本窗口已 ${n} 次 ≥ ${ET_RESTART_MAX}）→ 需人工：${RESTART_HINT}"; return 0; fi
  log "自动重启 EasyTier：执行（attr=$attr pid=${pid:-NONE}）→ $ET_RESTART_CMD"
  rc=0; $ET_RESTART_CMD >>"$LOG" 2>&1 || rc=$?
  n=$((n + 1)); f_et_n="$n"; f_et_win="$win"; f_et_last="$NOW"
  if [ "$rc" -ne 0 ]; then
    log "自动重启 EasyTier：命令失败 rc=${rc}（多为未安装免密授权 /etc/sudoers.d/easytier-watch）"
    nlog warn "本地算力链路·叠加网自动重启被拒" \
      "看门已判定 Mac 侧叠加网故障，但自动重启 EasyTier 被拒（sudo 需要密码 / 未装授权）⇒ 仍需手工重启" \
      --persona kagemusha \
      --points "attr=${attr}；easytier-core pid=${pid:-NONE}；见 ~/.dsh/logs/laptop-link-watch.log" \
      --cause "缺少 /etc/sudoers.d/easytier-watch 免密 kickstart 授权（命令 rc=${rc}）" \
      --advice "终端执行：${RESTART_HINT}"
    return 0; fi
  log "自动重启 EasyTier：kickstart 已执行，等待 ${ET_RESTART_WAIT}s 回探…"
  sleep "$ET_RESTART_WAIT"
  ok2=0; laptop_http_ok && ok2=1
  pe2=0; peer_ok && pe2=1
  if [ "$ok2" = 1 ]; then
    log "自动重启 EasyTier：成功（${ET_RESTART_WAIT}s 后端点已应答，peer=${pe2}）"
    nlog info "本地算力链路·叠加网已自动重启并恢复" \
      "看门判定 Mac 侧叠加网故障后自动 kickstart EasyTier，${ET_RESTART_WAIT}s 内游戏本端点恢复应答" \
      --persona anna \
      --points "本窗口第 ${n}/${ET_RESTART_MAX} 次；attr=${attr}；peer=$pe2" \
      --cause "EasyTier 疑似卡死（root LaunchDaemon KeepAlive 对「活着但卡死」无效）" \
      --advice "无需操作"
  else
    log "自动重启 EasyTier：已执行但 ${ET_RESTART_WAIT}s 后仍不通（peer=${pe2}）"
    nlog warn "本地算力链路·叠加网重启后仍未恢复" \
      "已 kickstart EasyTier，但游戏本端点仍无应答（可能游戏本侧离线或隧道未重新协商）" \
      --persona kagemusha \
      --points "本窗口第 ${n}/${ET_RESTART_MAX} 次；attr=${attr}；peer=$pe2" \
      --cause "EasyTier 卡死未解 / 游戏本离线" \
      --advice "看下一拍日志 ~/.dsh/logs/laptop-link-watch.log；必要时手工：${RESTART_HINT}"
  fi
  return 0; }

# ---------- status ----------
do_status(){ st_load
  local pid pe host up=0 ti
  pid=$(easytier_pid); peer_ok && pe=1 || pe=0
  if laptop_http_ok; then up=1; fi; tcp_ok "$LAPTOP_IP" "$OLLAMA_PORT" && host=1 || host=0
  local lhost=0 nonet=0; laptop_host_ok && lhost=1; net_online || nonet=1
  ti=$(tier_info)
  echo "游戏本端点 ${LAPTOP_IP}:${OLLAMA_PORT}: $( [ "$up" = 1 ] && echo 应答 || echo 不通 )（TCP 层：$( [ "$host" = 1 ] && echo 通 || echo 不通 )）"
  echo "游戏本主机 ${LAPTOP_IP}:${LAPTOP_HOST_PORT}: $( [ "$lhost" = 1 ] && echo 通 || echo 不通 )$( [ "$up" = 0 ] && [ "$lhost" = 1 ] && echo "（主机层通而端点不通 ⇒ 只是 ollama 未运行）" )"
  echo "另一叠加网节点 ${PEER_IP}:${PEER_PORT}: $( [ "$pe" = 1 ] && echo 通 || echo 不通 )"
  echo "本机外网（锚点 ${NET_ANCHOR}）: $( [ "$nonet" = 0 ] && echo 通 || echo 不通 )$( [ "$nonet" = 1 ] && echo "（离线 ⇒ 远端/叠加网不可用属预期，看门不告警）" )"
  echo "easytier-core pid: ${pid:-NONE}"
  echo "看门状态: ${f_state:-init}（连续失败 ${f_fail:-0} / 连续成功 ${f_ok:-0}）$( [ -n "$f_down_since" ] && echo "，中断始于 $(hm "$f_down_since")（$(fmt_dur $((NOW - $(num "$f_down_since" "$NOW") )))）" )"
  echo "上次中断归因: ${f_attr:-（无）}"
  echo "hindsight 档位: $(echo "$ti" | cut -d'|' -f1) = $(tier_label "$(echo "$ti" | cut -d'|' -f1)")｜模型 $(echo "$ti" | cut -d'|' -f2) @ $(echo "$ti" | cut -d'|' -f3)"
  echo "游戏本可用模型: $(laptop_models)"; }

# ---------- tick ----------
do_tick(){ st_load
  local pid pe up=0 host=0 lhost=0 nonet=0 prev esc ds dur attr
  pid=$(easytier_pid); peer_ok && pe=1 || pe=0
  if laptop_http_ok; then up=1; host=1; else tcp_ok "$LAPTOP_IP" "$OLLAMA_PORT" && host=1; fi
  laptop_host_ok && lhost=1
  net_online || nonet=1
  prev="${f_state:-init}"; f_fail=$(num "$f_fail" 0); f_ok=$(num "$f_ok" 0); esc=$(num "$f_esc" 0)
  ds="$f_down_since"

  if [ "$up" = 1 ]; then
    f_ok=$((f_ok + 1))
    if [ "$prev" = down ]; then
      announce_recovery "$(fmt_dur $((NOW - $(num "$ds" "$NOW"))))" "$pid" "$pe" "$ds"
      log "链路恢复：游戏本应答（中断 $(fmt_dur $((NOW - $(num "$ds" "$NOW"))))，归因 ${f_attr:-未知}）→ 已播报「本地算力已启动」"
      ds=""; esc=0; f_attr=""
    else
      log "链路正常：游戏本应答（连续 ${f_ok} 拍）"
    fi
    f_state=up; f_fail=0; f_last_up="$NOW"
  else
    f_fail=$((f_fail + 1)); f_ok=0
    if [ "$prev" != down ] && [ "$f_fail" -ge "$FAIL_CONFIRM" ]; then
      f_state=down; ds="$NOW"; esc=0
      attr=laptop
      if [ "$host" = 0 ]; then
        if [ "$pe" = 1 ]; then
          [ "$lhost" = 1 ] && attr=ollama_off || attr=laptop    # ★ 主机层通 ⇒ 只是 ollama 没起来
        else
          attr=mac
        fi
      fi
      [ -z "$pid" ] && attr=mac_noproc
      if [ "$nonet" = 1 ] && { [ "$attr" = mac ] || [ "$attr" = mac_noproc ]; }; then attr=offline; fi   # ★ 本机离线 ⇒ 预期，不告警
      f_attr="$attr"
      if [ "$attr" = mac ] || [ "$attr" = mac_noproc ]; then
        alert_mac_fault "$pid" "$pe"
        log "⚠️ 判为 Mac 侧叠加网故障（attr=${attr}，host=${host}，peer=${pe}）→ 已 alert"
        et_auto_restart "$pid" "$attr"      # ★ 2026-10-15：不再只弹提示，直接自愈（限流见函数内）
      elif [ "$attr" = offline ]; then
        log "本机（Mac）无外网（锚点 ${NET_ANCHOR} 不通）⇒ 远端算力不可用属预期 → 只记日志、不告警、不升级"
      elif [ "$attr" = ollama_off ]; then
        log "游戏本在线但 ollama 未运行（主机层 ${LAPTOP_IP}:${LAPTOP_HOST_PORT}=通、11434 不通；peer=$pe pid=${pid:-NONE}）→ 只记日志$( [ -f "$STOP_REQUESTED" ] && echo "（本地策略已请求停机 ⇒ 预期，等看门狗/route.sh 拉起）" )"
      else
        if [ "$host" = 1 ]; then
          log "游戏本 11434 端口可连、但 HTTP 探针无应答（ollama 过载/卡住；主机层=${lhost}）→ 只记日志、不升级"
        else
          log "游戏本主机不可达（另一叠加网节点仍通 ⇒ 游戏本自身离线；ollama 层=${host}，主机层=${lhost}）→ 只记日志（route.sh/cloud-notice 已有播报）"
        fi
      fi
    elif [ "$prev" = down ]; then
      local dsecs; dsecs=$((NOW - $(num "$ds" "$NOW")))
      if [ "$f_attr" = ollama_off ]; then
        # ★ 2026-10-05 先生令：归因「游戏本在线、ollama 未运行」＝空闲停机的预期状态，
        #   绝不升级 critical、绝不复用「Mac 侧叠加网」文案。此前第 223 行只排除了 laptop/offline，
        #   漏了 ollama_off ⇒ 先生每次落到本机兜底都收到一条说「Mac 这侧断网」的假告警。
        #   策略停机（route.sh 写了 ${STOP_REQUESTED}）只记日志；非策略停机才发一次 info。
        if [ "$esc" != 1 ] && [ -n "$ds" ] && [ "$dsecs" -ge "$ESCALATE_SECS" ]; then
          if [ -f "$STOP_REQUESTED" ]; then
            log "游戏本 ollama 未运行已持续 $(fmt_dur $dsecs)（本地策略已请求停机 ⇒ 预期，等会话活跃时自动拉起）→ 不告警、不升级"
          else
            nlog info "游戏本 ollama 未运行（已 $(fmt_dur $dsecs)）" \
              "游戏本主机在线（${LAPTOP_IP}:${LAPTOP_HOST_PORT}=通）但 11434 不通 ⇒ 是「停机后未拉起」，不是 Mac 断网、也不是游戏本离线" \
              --persona kagemusha \
              --points "见 ~/.dsh/logs/laptop-link-watch.log；route.sh 会在会话活跃时 schtasks 拉起" \
              --cause "游戏本 ollama 未运行（空闲停机后未拉起 / 孤儿 runner 占显存）" \
              --advice "会话活跃时 route.sh 自动拉起；也可手动：ssh test_@${LAPTOP_IP} 'schtasks /Run /TN ollama-day-start'"
            log "游戏本 ollama 未运行已持续 $(fmt_dur $dsecs)（非策略停机）→ 已发 info（不升级 critical）"
          fi
          esc=1
        else
          log "仍不通（第 ${f_fail} 拍失败，归因 ${f_attr:-未知}）"
        fi
      elif [ "$esc" != 1 ] && [ "$f_attr" != laptop ] && [ "$f_attr" != offline ] && [ -n "$ds" ] && [ "$dsecs" -ge "$ESCALATE_SECS" ]; then
        escalate_mac_fault "$pid" "$(fmt_dur $dsecs)" "$f_attr"; esc=1
        log "🔴 远端本地算力不可用（归因 ${f_attr}）已持续 $(fmt_dur $dsecs) → 升级 critical"
      else
        log "仍不通（第 ${f_fail} 拍失败，归因 ${f_attr:-未知}）"
      fi
    else
      log "探不通（第 ${f_fail}/${FAIL_CONFIRM} 拍，host=${host}，peer=${pe}，pid=${pid:-NONE}）"
    fi
  fi
  f_down_since="$ds"; f_esc="$esc"; st_save; }

case "$MODE" in
  tick) do_tick ;;
  status) do_status ;;
  *) echo "用法: laptop-link-watch.sh [tick|status]（tick 为默认，由 launchd 每 60s 调用）" >&2; exit 2 ;;
esac
