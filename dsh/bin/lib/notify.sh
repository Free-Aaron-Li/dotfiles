#!/bin/bash
# ~/.files/dsh/bin/lib/notify.sh — 黑武士统一通知库（2026-09-26 先生亲定 / 同日升级：人格化 + 可点详情）
#
# 分级（先生裁定）：
#   info / progress / warn → 只入事件流（不横幅、不出声）
#   alert                  → 横幅 + 告警音
#   critical               → 横幅 + 告警音 + 阻塞弹窗（须点「知道了」或「查看详情」）
# 人格（先生 2026-09-26 令，按等级/主题择人回答，措辞与 emoji 随之变化）：
#   anna       日常/进度/健康类（温柔 · 👩）
#   kagemusha  安全/越界/失败类（冷酷 · 🥷）
#   finance    花费/预算/云端账目类（账房·守拙 · 💰）
# 点击横幅 → 详情窗口（现象 / 关键点 / 原因 / 建议），不再跳「脚本编辑器」：
#   由 ~/Applications/黑武士通知.app 自己发通知（归属本 App），App 失联时自动回落 osascript 横幅。
# 纪律：
#   同 (级别,标题,正文) 300s 内只投递一次（仍入事件流并标 deduped=true）
#   夜间 23:00–07:00 只留 critical（其余入流并标 muted=true）
# 用法：
#   notify <level> <title> <message> [--component NAME] [--persona anna|kagemusha|finance]
#          [--points "点1；点2"] [--cause "原因"] [--advice "建议"] [--detail "说明"]
#          [--sticky] [--no-sound] [--timeout SECS]
#   子命令：notify events [N] / notify pending / notify ack <HASH|all>
# 环境覆盖：
#   NOTIFY_NO_DEDUPE=1 NOTIFY_FORCE_MUTE=1 NOTIFY_DRY=1 NOTIFY_NO_SOUND=1
#   NOTIFY_DEDUPE_SECS=300 NOTIFY_DIALOG_SECS=900 NOTIFY_APP_BIN DSH_LOG_DIR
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
NOTIFY_APP_BIN="${NOTIFY_APP_BIN:-$HOME/Applications/黑武士通知.app/Contents/MacOS/KagemushaNotify}"
mkdir -p "$NOTIFY_LOGDIR" 2>/dev/null

_jesc() { "$NOTIFY_PY" -c 'import json,sys;print(json.dumps(sys.argv[1])[1:-1],end="")' "$1" 2>/dev/null; }
gui_ok() { [ "${NOTIFY_DRY:-0}" = "1" ] && return 1; [ "$(/bin/launchctl managername 2>/dev/null)" = "Aqua" ]; }
is_night() {
  [ "${NOTIFY_FORCE_MUTE:-0}" = "1" ] && return 0
  local h; h=$(date +%H); h="${h#0}"; [ -z "$h" ] && h=0
  [ "$h" -ge 23 ] || [ "$h" -lt 7 ]
}
# ---- 人格判定：显式 --persona 优先；钱相关→账房，告警以上→黑武士，其余→安娜 ----
pick_persona() { # level component title
  case "$1 $2 $3" in
    *cost*|*token-cap*|*cloud*|*budget*|*spend*|*费用*|*花费*|*预算*|*云端*|*¥*) echo finance ;;
    alert|critical*) echo kagemusha ;;
    *) echo anna ;;
  esac
}
# 系统横幅：优先由本 App 发（点击开详情），App 缺失或失败则回落 osascript
banner() { # level persona title msg hash
  gui_ok || return 1
  if [ -x "$NOTIFY_APP_BIN" ]; then
    "$NOTIFY_APP_BIN" post --level "$1" --persona "$2" --title "$3" --body "$4" --hash "$5" >/dev/null 2>&1 && return 0
  fi
  /usr/bin/osascript -e 'on run {m,t,s}
display notification m with title t subtitle s
end run' "$4" "$3" "$2" >/dev/null 2>&1
}
# 阻塞弹窗（critical）：同样由本 App 出窗，可一键看详情
alert_box() { # level persona title msg hash timeout advice
  gui_ok || return 1
  if [ -x "$NOTIFY_APP_BIN" ]; then
    "$NOTIFY_APP_BIN" alert --level "$1" --persona "$2" --title "$3" --body "$4" \
      --hash "$5" --timeout "$6" --advice "${7:-}" >/dev/null 2>&1 && return 0
  fi
  /usr/bin/osascript -e 'on run {m,t,d}
display dialog m with title t buttons {"稍后","确认"} default button "确认" with icon caution giving up after (d as integer)
end run' "$4" "$3" "$6" >/dev/null 2>&1
}
log_event() { # level component persona title msg hash delivered deduped muted points cause advice detail
  printf '{"ts":"%s","level":"%s","component":"%s","persona":"%s","title":"%s","message":"%s","hash":"%s","delivered":%s,"deduped":%s,"muted":%s,"points":"%s","cause":"%s","advice":"%s","detail":"%s","pid":%s,"host":"%s"}\n' \
    "$(date +%Y-%m-%dT%H:%M:%S%z)" "$1" "$2" "$3" "$(_jesc "$4")" "$(_jesc "$5")" "$6" "$7" "$8" "$9" \
    "$(_jesc "${10}")" "$(_jesc "${11}")" "$(_jesc "${12}")" "$(_jesc "${13}")" "$$" "$(hostname -s 2>/dev/null)" >>"$NOTIFY_EVENTS"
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
EMO = {"anna": "👩", "kagemusha": "🥷", "finance": "💰"}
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
        emo = EMO.get(d.get("persona") or "", "")
        print(f'{mark} {d.get("ts","")[5:16]} {emo}{(d.get("level") or ""):8s} {(d.get("component") or "?"):14s} {d.get("title","")} — {(d.get("message") or "")[:90]} {flags}')
elif mode == "pending":
    a = acked(); hit = 0
    for d in rows(ev):
        if d.get("level") in ("alert", "critical") and d.get("hash") not in a:
            hit += 1
            emo = EMO.get(d.get("persona") or "", "")
            print(f'! {d.get("ts","")} {emo}[{d.get("level")}] {d.get("title","")} — {(d.get("message") or "")[:110]}')
            if d.get("advice"): print(f'    建议：{d["advice"][:110]}')
            print(f'    hash={d.get("hash")}')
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
persona=""; points=""; cause=""; advice=""; detail=""
while [ $# -gt 0 ]; do case "$1" in
  --component) component="${2:-dsh}"; shift 2;;
  --persona)   persona="${2:-}"; shift 2;;
  --points)    points="${2:-}"; shift 2;;
  --cause)     cause="${2:-}"; shift 2;;
  --advice)    advice="${2:-}"; shift 2;;
  --detail)    detail="${2:-}"; shift 2;;
  --sticky)    sticky=1; shift;;
  --no-sound)  export NOTIFY_NO_SOUND=1; shift;;
  --timeout)   timeout="${2:-$DIALOG_SECS}"; shift 2;;
  *)           shift;;
esac; done
case "$level" in info|progress|warn|alert|critical) ;; *) level=info;; esac
case "$persona" in anna|kagemusha|finance) ;; *) persona="$(pick_persona "$level" "$component" "$title")";; esac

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
        banner "$level" "$persona" "$title" "$msg" "$h" && delivered=true
        if [ "${NOTIFY_NO_SOUND:-0}" != "1" ]; then
          if [ "$level" = "critical" ]; then /usr/bin/afplay "$SND_CRIT" >/dev/null 2>&1 & else /usr/bin/afplay "$SND_ALERT" >/dev/null 2>&1 & fi
        fi
      fi
      # critical 的阻塞弹窗放后台：先生必须点确认，但不拖住调用方作业
      [ "$level" = "critical" ] && alert_box "$level" "$persona" "$title" "$msg" "$h" "$timeout" "$advice" &
    fi
    ;;
esac
log_event "$level" "$component" "$persona" "$title" "$msg" "$h" "$delivered" "$deduped" "$muted" \
  "$points" "$cause" "$advice" "$detail"
exit 0
