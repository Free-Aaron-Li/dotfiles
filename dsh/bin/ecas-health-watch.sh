#!/bin/bash
# ~/.files/dsh/bin/ecas-health-watch.sh — ECAS 服务器健康事件 → Mac 通知
#   （先生 2026-09-29 选定方案 A：Mac 侧轮询 → 复用 lib/notify.sh）
#
#   服务器侧的每一路健康监控都只把「状态变化」写成一行 JSONL：
#     · Ubuntu Super Server 看门狗  ubuntu-super:/var/log/ecas/watchdog.jsonl
#       {"ts","check","status":"ok|warn|crit","event":"problem|cleared","detail"}
#     · 云端 MQTT 监控（腾讯云）    ecas:/root/ecas/logs/mqtt-watch.jsonl
#       {"ts","level","kind","detail","ip","client","user"}
#   本脚本每 5 分钟经叠加网把两路拉回来，交给 lib/notify.sh 播报
#   ⇒ 服务器出事时 Mac 弹横幅，点横幅看完整详情（时间/检查项/原因/建议）。
#
#   为什么在 Mac 侧轮询：零凭据、零入站端口（服务器不必开公网口、不必存任何推送 token）。
#   代价：Mac 关机/离线时收不到 —— 但服务器侧仍完整记录在 health_event 表与 .jsonl 里。
#
#   由 launchd 每 300s 触发（com.user.ecas-health-watch，经 lib/job-run.sh --quiet 外壳）。
#   退出码恒 0：作业外壳对非 0 会另发一条 alert，分级由本脚本自己负责。
#
# 用法：ecas-health-watch.sh [tick|status|reset|selftest]
# 测试钩子：ECASW_SSH_CMD / ECASW_NOTIFY_CMD / ECASW_CORE / ECASW_PYTHON / ECASW_STATE
#           ECASW_LOGDIR / ECASW_NOW / ECASW_FIXTURE_UBUNTU / ECASW_FIXTURE_CLOUD
#           ECASW_DISABLE_CLOUD / ECASW_FAIL_CONFIRM / ECASW_DOWN_ALERT_SECS
#           ECASW_URGENT_CHECKS / ECASW_UBUNTU_HOST / ECASW_CLOUD_HOST
set -uo pipefail

MODE="${1:-tick}"
NOW="${ECASW_NOW:-$(date +%s)}"

NOTIFY="${ECASW_NOTIFY_CMD:-$HOME/.files/dsh/bin/lib/notify.sh}"
CORE="${ECASW_CORE:-$HOME/.files/dsh/bin/lib/ecas-health-core.py}"
LOGDIR="${ECASW_LOGDIR:-$HOME/.dsh/logs}"
LOG="$LOGDIR/ecas-health-watch.log"
STATE="${ECASW_STATE:-$HOME/.dsh/ecas-health-state}"
TESTDIR="${ECASW_TESTDIR:-$HOME/.files/dsh/tests}"

PY="${ECASW_PYTHON:-/usr/bin/python3}"
[ -x "$PY" ] || PY="$(command -v python3 || echo python3)"

UBUNTU_HOST="${ECASW_UBUNTU_HOST:-ubuntu-super}"
UBUNTU_PATH="${ECASW_UBUNTU_PATH:-/var/log/ecas/watchdog.jsonl}"
CLOUD_HOST="${ECASW_CLOUD_HOST:-ecas}"
CLOUD_PATH="${ECASW_CLOUD_PATH:-/root/ecas/logs/mqtt-watch.jsonl}"

SSH_TIMEOUT="${ECASW_SSH_TIMEOUT:-8}"
FAIL_CONFIRM="${ECASW_FAIL_CONFIRM:-2}"
DOWN_ALERT_SECS="${ECASW_DOWN_ALERT_SECS:-1200}"
URGENT_CHECKS="${ECASW_URGENT_CHECKS:-db,fresh,conc,flow,collector,api,broker,rtu}"

mkdir -p "$LOGDIR" "$(dirname "$STATE")" 2>/dev/null

log(){ printf '[%s] %s\n' "$(date -r "$NOW" '+%F %T' 2>/dev/null || date '+%F %T')" "$*" >> "$LOG" 2>/dev/null; }

# ---- 取一路事件流：fixture > 注入命令 > 真 ssh（经叠加网） ----
fetch(){ # host path
  local host="$1" path="$2"
  ssh -o ControlMaster=no -o ControlPath=none -o BatchMode=yes \
      -o ConnectTimeout="$SSH_TIMEOUT" -o ServerAliveInterval=5 -o ServerAliveCountMax=2 \
      "$host" "cat -- $path" 2>>"$LOG"
}

run_one(){ # name label host path fixture schema
  local name="$1" label="$2" host="$3" path="$4" fx="${5:-}" schema="$6"
  local tmp rc=0 content=""
  tmp="$(mktemp "${TMPDIR:-/tmp}/ecasw.$name.XXXXXX")" || return 0
  if [ -n "$fx" ]; then
    content="$(cat -- "$fx" 2>>"$LOG")"; rc=$?
  elif [ -n "${ECASW_SSH_CMD:-}" ]; then
    content="$("$ECASW_SSH_CMD" "$host" "$path" 2>>"$LOG")"; rc=$?
  else
    content="$(fetch "$host" "$path")"; rc=$?
  fi
  printf '%s\n' "$content" > "$tmp"
  local fok=1; [ "$rc" -eq 0 ] || fok=0
  local DNOTE=""
  if [ "$fok" = "0" ]; then
    log "源 $name 取流失败 rc=${rc}（${label}）"
    if [ "$name" = "ubuntu" ]; then
      # 旁证（2026-11-10）：Mac→云端若可达，说明不是本机断网，而是本地服务器/叠加网本地端
      if ssh -o ControlMaster=no -o ControlPath=none -o BatchMode=yes \
             -o ConnectTimeout=6 "$CLOUD_HOST" 'echo ok' >/dev/null 2>&1; then
        DNOTE="旁证：Mac→腾讯云可达，问题在本地服务器或叠加网本地端"
      else
        DNOTE="旁证：Mac→腾讯云也不可达，优先查本机网络/叠加网"
      fi
      log "$DNOTE"
    fi
  fi
  "$PY" "$CORE" --source "$name" --label "$label" --schema "$schema" --file "$tmp" \
      --state "$STATE" --now "$NOW" --fetch-ok "$fok" \
      --fail-confirm "$FAIL_CONFIRM" --down-alert-secs "$DOWN_ALERT_SECS" \
      --urgent-checks "$URGENT_CHECKS" --down-note "$DNOTE" >> "$ACT" 2>>"$LOG"
  rm -f "$tmp"
}

# ---- 把动作喂给 notify.sh（字段顺序由 ecas-health-core.py 固定） ----
dispatch(){
  [ -s "$ACT" ] || return 0
  local level persona title msg points cause advice detail sound comp
  local -a args
  while IFS=$'\t' read -r level persona title msg points cause advice detail sound comp; do
    [ -n "${level:-}" ] || continue
    args=("$level" "$title" "$msg" "--component" "${comp:-ecas-health}" "--persona" "${persona:-anna}")
    [ -n "${points:-}" ] && args+=(--points "$points")
    [ -n "${cause:-}" ]  && args+=(--cause "$cause")
    [ -n "${advice:-}" ] && args+=(--advice "$advice")
    [ -n "${detail:-}" ] && args+=(--detail "$detail")
    [ "${sound:-1}" = "0" ] && args+=(--no-sound)
    if [ -x "$NOTIFY" ]; then
      "$NOTIFY" "${args[@]}" >>"$LOG" 2>&1 || log "notify 退出码非 0（level=${level}）"
    else
      log "notify 不可执行：${NOTIFY}（丢弃 level=${level}：${title}）"
    fi
    log "已播报 level=$level persona=$persona :: $title"
  done < "$ACT"
}

tick(){
  ACT="$(mktemp "${TMPDIR:-/tmp}/ecasw.act.XXXXXX")" || return 0
  log "tick 开始"
  run_one ubuntu "$UBUNTU_HOST" "$UBUNTU_HOST" "$UBUNTU_PATH" "${ECASW_FIXTURE_UBUNTU:-}" watchdog
  if [ "${ECASW_DISABLE_CLOUD:-0}" = "1" ]; then
    log "云端源已按开关跳过"
  else
    run_one cloud "腾讯云" "$CLOUD_HOST" "$CLOUD_PATH" "${ECASW_FIXTURE_CLOUD:-}" mqttwatch
  fi
  dispatch
  rm -f "$ACT"
  log "tick 结束"
}

status(){
  echo "== ECAS 健康看门（Mac 侧轮询） =="
  echo "状态文件 : $STATE"
  echo "日志     : $LOG"
  echo "轮询间隔 : launchd StartInterval（见 ~/Library/LaunchAgents/com.user.ecas-health-watch.plist）"
  echo
  if [ -f "$STATE" ]; then
    echo "-- 状态（键=值；h 行为已登记指纹，只计数） --"
    grep -v '^h ' "$STATE" | sed 's/^/   /'
    printf '   已登记事件指纹 %s 条\n' "$(grep -c '^h ' "$STATE" 2>/dev/null || echo 0)"
  else
    echo "   （状态文件还不存在：下一次 tick 会建立基线，不补报历史事件）"
  fi
  echo
  echo "-- 两路源实测（只读，不播报） --"
  local n
  n="$(fetch "$UBUNTU_HOST" "$UBUNTU_PATH" 2>/dev/null | grep -c . )"
  echo "   $UBUNTU_HOST:$UBUNTU_PATH → ${n:-0} 行"
  n="$(fetch "$CLOUD_HOST" "$CLOUD_PATH" 2>/dev/null | grep -c . )"
  echo "   $CLOUD_HOST:$CLOUD_PATH → ${n:-0} 行"
  echo
  echo "-- 最近 10 条日志 --"
  tail -10 "$LOG" 2>/dev/null | sed 's/^/   /'
  echo
  echo "-- 最近 10 条通知（本组件） --"
  "$NOTIFY" events 30 2>/dev/null | grep -i 'ecas-health' | tail -10 | sed 's/^/   /'
}

case "$MODE" in
  tick)     tick ;;
  status)   status ;;
  reset)    rm -f "$STATE"; log "状态已重置"; echo "已重置 ${STATE}（下次 tick 重建基线）" ;;
  selftest) exec bash "$TESTDIR/ecas-health-watch-test.sh" ;;
  *)        echo "用法: $(basename "$0") [tick|status|reset|selftest]" >&2; exit 2 ;;
esac
exit 0
