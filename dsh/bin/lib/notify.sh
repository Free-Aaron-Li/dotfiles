#!/bin/bash
# ~/.files/dsh/bin/lib/notify.sh — 黑武士统一通知库（2026-09-26 先生亲定）
#
# 分级（先生裁定）：
#   info / progress / warn → 只入事件流（不横幅、不出声）
#   alert                  → 横幅 + 告警音
#   critical               → 横幅 + 告警音 + 阻塞弹窗（须点「确认」，默认 900s 后自动消失）
# 纪律：
#   同 (级别,标题,正文) 300s 内只投递一次（仍入事件流并标 deduped=true）
#   夜间 23:00–07:00 只留 critical（其余入流并标 muted=true）
# 用法：
#   notify <level> <title> <message> [--component NAME] [--sticky] [--no-sound] [--timeout SECS]
#   notify events [N]        最近 N 条事件（默认 20）
#   notify pending           未确认的 alert/critical
#   notify ack <HASH|all>    确认（供告警 .app 调用）
# 环境覆盖：
#   NOTIFY_NO_DEDUPE=1 NOTIFY_FORCE_MUTE=1 NOTIFY_DRY=1 NOTIFY_NO_SOUND=1
#   NOTIFY_DEDUPE_SECS=300 NOTIFY_DIALOG_SECS=900 DSH_LOG_DIR
if [ "${BASH_SOURCE[0]}" = "$0" ]; then set -uo pipefail; fi

NOTIFY_LOGDIR="${DSH_LOG_DIR:-$HOME/.dsh/logs}"
NOTIFY_EVENTS="$NOTIFY_LOGDIR/notify-events.jsonl"
NOTIFY_ACKED="$NOTIFY_LOGDIR/notify-acks.jsonl"
NOTIFY_STATE="$NOTIFY_LOGDIR/.notify-state"
DEDUPE_SECS="${NOTIFY_DEDUPE_SECS:-300}"
DIALOG_SECS="${NOTIFY_DIALOG_SECS:-900}"
SND_ALERT="/System/Library/Sounds/Glass.aiff"
SND_CRIT="/System/Library/Sounds/Basso.aiff"
NOTIFY_PY=/usr/bin/python3
mkdir -p "$NOTIFY_LOGDIR" 2>/dev/null

_jesc() { "$NOTIFY_PY" -c 'import json,sys;print(json.dumps(sys.argv[1])[1:-1],end="")' "$1" 2>/dev/null; }
gui_ok() { [ "${NOTIFY_DRY:-0}" = "1" ] && return 1; [ "$(/bin/launchctl managername 2>/dev/null)" = "Aqua" ]; }
is_night() {
  [ "${NOTIFY_FORCE_MUTE:-0}" = "1" ] && return 0
  local h; h=$(date +%H); h="${h#0}"; [ -z "$h" ] && h=0
  [ "$h" -ge 23 ] || [ "$h" -lt 7 ]
}
banner() { gui_ok || return 1; /usr/bin/osascript -e 'on run {m,t,s}
display notification m with title t subtitle s
end run' "$2" "$1" "$3" >/dev/null 2>&1; }
dialog() { gui_ok || return 1; /usr/bin/osascript -e 'on run {m,t,d}
display dialog m with title t buttons {"稍后","确认"} default button "确认" with icon caution giving up after (d as integer)
end run' "$2" "$1" "$3" >/dev/null 2>&1; }
log_event() { # level title msg component hash delivered deduped muted
  printf '{"ts":"%s","level":"%s","component":"%s","title":"%s","message":"%s","hash":"%s","delivered":%s,"deduped":%s,"muted":%s,"pid":%s,"host":"%s"}\n' \
    "$(date +%Y-%m-%dT%H:%M:%S%z)" "$1" "$4" "$(_jesc "$2")" "$(_jesc "$3")" "$5" "$6" "$7" "$8" "$$" "$(hostname -s 2>/dev/null)" >>"$NOTIFY_EVENTS"
}

# ---- 供 source 方调用：notify() 以子进程复用本脚本 CLI，行为与命令行完全一致 ----
NOTIFY_SELF="${BASH_SOURCE[0]}"
notify() { "$NOTIFY_SELF" "$@"; }

# ---- 被 source 时只提供函数与变量，不执行主流程（否则会吞掉调用方参数并 exit）----
if [ "${BASH_SOURCE[0]}" != "$0" ]; then return 0; fi

cmd="${1:-}"
case "$cmd" in
  events|pending|ack)
    shift
    "$NOTIFY_PY" - "$NOTIFY_EVENTS" "$NOTIFY_ACKED" "$cmd" "${1:-}" <<'PY'
import json, sys, pathlib, datetime
ev, ak, mode, arg = (pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3], sys.argv[4])
def rows(p):
    if not p.exists(): return []
    out = []
    for line in p.read_text(errors="replace").splitlines():
        try: out.append(json.loads(line))
        except Exception: pass
    return out
def acked():
    return {r.get("hash") for r in rows(ak)}
if mode == "events":
    n = int(arg or 20)
    rs = rows(ev)[-n:]
    if not rs: print("（无事件）")
    for d in rs:
        mark = "!" if d.get("level") in ("alert", "critical") else " "
        flags = "".join(x for x, k in (("D", "deduped"), ("M", "muted")) if d.get(k))
        print(f'{mark} {d.get("ts","")[5:16]} {(d.get("level") or ""):8s} {(d.get("component") or "?"):12s} {d.get("title","")} — {(d.get("message") or "")[:90]} {flags}')
elif mode == "pending":
    a = acked(); hit = 0
    for d in rows(ev):
        if d.get("level") in ("alert", "critical") and d.get("hash") not in a:
            hit += 1
            print(f'! {d.get("ts","")} [{d.get("level")}] {d.get("title","")} — {(d.get("message") or "")[:120]}  hash={d.get("hash")}')
    if not hit: print("（无未确认告警）")
elif mode == "ack":
    a = acked()
    targets = [d.get("hash") for d in rows(ev) if d.get("level") in ("alert", "critical") and d.get("hash") not in a] if arg in ("", "all") else [arg]
    with ak.open("a", encoding="utf-8") as f:
        for h in targets:
            f.write(json.dumps({"ts": datetime.datetime.now().astimezone().isoformat(timespec="seconds"), "hash": h}) + "\n")
    print(f"已确认 {len(targets)} 条")
PY
    exit $?
    ;;
esac

level="${1:-info}"; title="${2:-黑武士}"; msg="${3:-}"
shift 3 2>/dev/null || shift $#
component="dsh"; sticky=0; timeout="$DIALOG_SECS"
while [ $# -gt 0 ]; do case "$1" in
  --component) component="${2:-dsh}"; shift 2;;
  --sticky)    sticky=1; shift;;
  --no-sound)  export NOTIFY_NO_SOUND=1; shift;;
  --timeout)   timeout="${2:-$DIALOG_SECS}"; shift 2;;
  *)           shift;;
esac; done
case "$level" in info|progress|warn|alert|critical) ;; *) level=info;; esac

h="$(printf '%s|%s|%s' "$level" "$title" "$msg" | /usr/bin/shasum -a 256 | cut -c1-16)"
now=$(date +%s); deduped=false
if [ "${NOTIFY_NO_DEDUPE:-0}" != "1" ] && [ -f "$NOTIFY_STATE" ]; then
  prev=$(awk -v k="$h" '$1==k{print $2}' "$NOTIFY_STATE" 2>/dev/null | tail -1)
  [ -n "$prev" ] && [ $((now - prev)) -lt "$DEDUPE_SECS" ] && deduped=true
fi
{ awk -v k="$h" -v cut=$((now - DEDUPE_SECS * 4)) '$1!=k && $2>cut' "$NOTIFY_STATE" 2>/dev/null; echo "$h $now"; } >"$NOTIFY_STATE.tmp" 2>/dev/null && mv "$NOTIFY_STATE.tmp" "$NOTIFY_STATE" 2>/dev/null

delivered=false; muted=false
case "$level" in
  alert|critical)
    if [ "$level" = "alert" ] && is_night && [ "$sticky" = "0" ]; then muted=true
    elif [ "$deduped" = "true" ]; then :
    else
      if gui_ok; then
        banner "$title" "$msg" "$component" && delivered=true
        if [ "${NOTIFY_NO_SOUND:-0}" != "1" ]; then
          if [ "$level" = "critical" ]; then /usr/bin/afplay "$SND_CRIT" >/dev/null 2>&1 & else /usr/bin/afplay "$SND_ALERT" >/dev/null 2>&1 & fi
        fi
      fi
      [ "$level" = "critical" ] && dialog "$title" "$msg" "$timeout"
    fi
    ;;
esac
log_event "$level" "$title" "$msg" "$component" "$h" "$delivered" "$deduped" "$muted"
exit 0
