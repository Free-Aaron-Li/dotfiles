#!/bin/bash
# ~/.files/dsh/bin/lib/notify.sh — Kagemusha 统一通知库（2026-09-26 先生亲定 / 同日升级：人格化 + 可点详情；2026-09-27 先生令：人格一律用英文名）
#
# 分级（先生裁定）：
#   info / progress / warn → 只入事件流（不横幅、不出声）
#   alert                  → 横幅 + 告警音
#   critical               → 横幅 + 告警音 + 阻塞弹窗（须点「知道了」或「查看详情」）
# 人格（先生 2026-09-26 令，按等级/主题择人回答，措辞与 emoji 随之变化）：
#   anna       日常/进度/健康类（温柔 · 👩）
#   kagemusha  安全/越界/失败类（冷酷 · 🥷）
#   finance    花费/预算/云端账目类（Scrooge · 守财账房 · 💰）
# 点击横幅 → 详情窗口（具体信息 / 补充说明 / 关键点 / 错误原因 / 解决方案 / 工作流）：
#   ⚠️ 必须用 LaunchServices（open -a）启动 App 才能拿到通知权限并把横幅归属到本 App；
#   直接 exec 二进制会被判未授权 ⇒ 回落 osascript ⇒ 横幅归「脚本编辑器」、点了跳 Script Editor。
#   横幅正文只放 150 字短摘要（侧边栏会截断多行），完整内容由 App 从事件流读取展示；
#   权限不可用时改为**直接打开详情窗口**（先生 2026-09-27：「最好是直接打开一个界面」）。
# 纪律：
#   同 (级别,标题,正文) 300s 内只投递一次（仍入事件流并标 deduped=true）
#   夜间 23:00–07:00 只留 critical（其余入流并标 muted=true）
# 用法：
#   notify <level> <title> <message> [--component NAME] [--persona anna|kagemusha|finance]
#          [--points "点1；点2"] [--cause "原因"] [--advice "建议"] [--detail "说明"]
#          [--steps "步骤1；步骤2"] [--sticky] [--no-sound] [--timeout SECS]
#   子命令：notify events [N] / notify pending / notify ack <HASH|all>
#           notify auth [--open]（申请通知授权，被拒时打开系统设置）/ notify status（只读授权状态）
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
NOTIFY_APP="${NOTIFY_APP:-$HOME/Applications/Kagemusha Notify.app}"
NOTIFY_APP_BIN="${NOTIFY_APP_BIN:-$NOTIFY_APP/Contents/MacOS/KagemushaNotify}"
NOTIFY_APP_WAIT="${NOTIFY_APP_WAIT:-40}"   # 0.2s × N 等 App 回执（post 约 1–2s，auth 需更久）
mkdir -p "$NOTIFY_LOGDIR" 2>/dev/null

_jesc() { "$NOTIFY_PY" -c 'import json,sys;print(json.dumps(sys.argv[1])[1:-1],end="")' "$1" 2>/dev/null; }
# Windows 侧 ssh 输出是 CRLF：CR 留在文本里会被 Cocoa 当成换行（曾把「SM 2595MHz」拆成两行）
_cr() { printf '%s' "$1" | tr -d '\r'; }
gui_ok() { [ "${NOTIFY_DRY:-0}" = "1" ] && return 1; [ "$(/bin/launchctl managername 2>/dev/null)" = "Aqua" ]; }
is_night() {
  [ "${NOTIFY_FORCE_MUTE:-0}" = "1" ] && return 0
  local h; h=$(date +%H); h="${h#0}"; [ -z "$h" ] && h=0
  [ "$h" -ge 23 ] || [ "$h" -lt 7 ]
}
# ---- 人格判定：显式 --persona 优先；钱相关→Scrooge，告警以上→Darth Vader，其余→Anna ----
pick_persona() { # level component title
  case "$1 $2 $3" in
    *cost*|*token-cap*|*cloud*|*budget*|*spend*|*费用*|*花费*|*预算*|*云端*|*¥*) echo finance ;;
    alert|critical*) echo kagemusha ;;
    *) echo anna ;;
  esac
}
# 以 LaunchServices 启动本 App 并等它的 --out 回执；成功＝拿到授权状态
app_run() { # <mode> <out文件> <args...>
  local mode="$1" out="$2"; shift 2
  rm -f "$out" 2>/dev/null
  /usr/bin/open -n -a "$NOTIFY_APP" --args "$mode" "$@" --out "$out" >/dev/null 2>&1 || return 1
  local i=0
  while [ "$i" -lt "$NOTIFY_APP_WAIT" ]; do
    [ -s "$out" ] && return 0
    /bin/sleep 0.2; i=$((i + 1))
  done
  return 1
}
# 系统横幅：本 App 发（点击开详情）；权限不可用 ⇒ 直接开完整详情窗口；App 缺失 ⇒ 回落 osascript
banner() { # level persona title msg hash
  gui_ok || return 1
  local out="$NOTIFY_LOGDIR/.notify-app-out.$$"
  if [ -x "$NOTIFY_APP_BIN" ]; then
    if app_run post "$out" --level "$1" --persona "$2" --title "$3" --body "$4" --hash "$5"; then
      if grep -q '"granted"[[:space:]]*:[[:space:]]*true' "$out" 2>/dev/null; then rm -f "$out"; return 0; fi
    fi
    rm -f "$out" 2>/dev/null
    # 通知权限被拒/未授权：横幅根本发不出来 ⇒ 直接开我们自己的完整详情窗口（alert 专属；
    # critical 另有阻塞弹窗，避免同时弹两个窗）
    # 权限被拒 ⇒ 由调用方在 log_event 写盘之后再开详情窗（否则事件流里还没有这条 ⇒ 窗口报“找不到”）
    [ "$1" = "alert" ] && return 2
  fi
  /usr/bin/osascript -e 'on run {m,t,s}
display notification m with title t subtitle s
end run' "$4" "$3" "$2" >/dev/null 2>&1
}
# 阻塞弹窗（critical）：同样由本 App 出窗，可一键看详情
alert_box() { # level persona title msg hash timeout advice
  gui_ok || return 1
  if [ -x "$NOTIFY_APP_BIN" ]; then
    /usr/bin/open -n -a "$NOTIFY_APP" --args alert --level "$1" --persona "$2" --title "$3" --body "$4" \
      --hash "$5" --timeout "$6" --advice "${7:-}" >/dev/null 2>&1 && return 0
  fi
  /usr/bin/osascript -e 'on run {m,t,d}
display dialog m with title t buttons {"稍后","确认"} default button "确认" with icon caution giving up after (d as integer)
end run' "$4" "$3" "$6" >/dev/null 2>&1
}
log_event() { # level component persona title msg hash delivered deduped muted points cause advice detail steps
  printf '{"ts":"%s","level":"%s","component":"%s","persona":"%s","title":"%s","message":"%s","hash":"%s","delivered":%s,"deduped":%s,"muted":%s,"points":"%s","cause":"%s","advice":"%s","detail":"%s","steps":"%s","pid":%s,"host":"%s"}\n' \
    "$(date +%Y-%m-%dT%H:%M:%S%z)" "$1" "$2" "$3" "$(_jesc "$4")" "$(_jesc "$5")" "$6" "$7" "$8" "$9" \
    "$(_jesc "${10}")" "$(_jesc "${11}")" "$(_jesc "${12}")" "$(_jesc "${13}")" "$(_jesc "${14}")" "$$" "$(hostname -s 2>/dev/null)" >>"$NOTIFY_EVENTS"
}

# ---- 供 source 方调用：notify() 以子进程复用本脚本 CLI，行为与命令行完全一致 ----
NOTIFY_SELF="${BASH_SOURCE[0]}"
notify() { "$NOTIFY_SELF" "$@"; }

# ---- 被 source 时只提供函数与变量，不执行主流程（否则会吞掉调用方参数并 exit）----
if [ "${BASH_SOURCE[0]}" != "$0" ]; then return 0; fi

cmd="${1:-}"
case "$cmd" in
  auth|status)
    mode="$1"
    out="$NOTIFY_LOGDIR/.notify-app-out.$$"
    [ "$mode" = "auth" ] && NOTIFY_APP_WAIT=200
    if app_run "$mode" "$out"; then cat "$out"; rm -f "$out"; else
      echo "App 未回执（$mode）；可手动：open -n -a \"$NOTIFY_APP\" --args $mode"; rm -f "$out"
    fi
    exit 0
    ;;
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

# 两遍解析：先把选项对摘出来，剩下的位置参数依次是 level / title / msg。
# 理由（2026-09-27 踩坑）：只写 `notify.sh info "标题" --component X`（省略消息体）时，
# 旧的 `shift 3` 会把 `--component` 当作消息吞掉 ⇒ 所有选项静默失效（事件流 component 恒为 dsh、persona 也走默认）。
_np=(); _no=()
while [ $# -gt 0 ]; do case "$1" in
  --component|--persona|--points|--cause|--advice|--detail|--steps|--timeout)
               if [ $# -ge 2 ]; then _no+=("$1" "$2"); shift 2; else _no+=("$1" ""); shift; fi;;
  --sticky|--no-sound) _no+=("$1"); shift;;
  *)           _np+=("$1"); shift;;
esac; done
level="${_np[0]:-info}"; title="${_np[1]:-Darth Vader}"; msg="${_np[2]:-}"
component="dsh"; sticky=0; timeout="$DIALOG_SECS"
persona=""; points=""; cause=""; advice=""; detail=""; steps=""
_i=0; while [ "$_i" -lt "${#_no[@]}" ]; do case "${_no[$_i]}" in
  --component) component="${_no[$((_i+1))]:-dsh}"; _i=$((_i+2));;
  --persona)   persona="${_no[$((_i+1))]:-}";   _i=$((_i+2));;
  --points)    points="${_no[$((_i+1))]:-}";    _i=$((_i+2));;
  --cause)     cause="${_no[$((_i+1))]:-}";     _i=$((_i+2));;
  --advice)    advice="${_no[$((_i+1))]:-}";    _i=$((_i+2));;
  --detail)    detail="${_no[$((_i+1))]:-}";    _i=$((_i+2));;
  --steps)     steps="${_no[$((_i+1))]:-}";     _i=$((_i+2));;
  --sticky)    sticky=1; _i=$((_i+1));;
  --no-sound)  export NOTIFY_NO_SOUND=1; _i=$((_i+1));;
  --timeout)   timeout="${_no[$((_i+1))]:-$DIALOG_SECS}"; _i=$((_i+2));;
  *)           _i=$((_i+1));;
esac; done
unset _np _no _i
title=$(_cr "$title"); msg=$(_cr "$msg"); points=$(_cr "$points"); cause=$(_cr "$cause")
advice=$(_cr "$advice"); detail=$(_cr "$detail"); steps=$(_cr "$steps")
case "$level" in info|progress|warn|alert|critical) ;; *) level=info;; esac
case "$persona" in anna|kagemusha|finance) ;; *) persona="$(pick_persona "$level" "$component" "$title")";; esac

h="$(printf '%s|%s|%s' "$level" "$title" "$msg" | /usr/bin/shasum -a 256 | cut -c1-16)"
now=$(date +%s); deduped=false
if [ "${NOTIFY_NO_DEDUPE:-0}" != "1" ] && [ -f "$NOTIFY_STATE" ]; then
  prev=$(awk -v k="$h" '$1==k{print $2}' "$NOTIFY_STATE" 2>/dev/null | tail -1)
  [ -n "$prev" ] && [ $((now - prev)) -lt "$DEDUPE_SECS" ] && deduped=true
fi
{ awk -v k="$h" -v cut=$((now - DEDUPE_SECS * 4)) '$1!=k && $2>cut' "$NOTIFY_STATE" 2>/dev/null; echo "$h $now"; } >"$NOTIFY_STATE.tmp" 2>/dev/null && mv "$NOTIFY_STATE.tmp" "$NOTIFY_STATE" 2>/dev/null

delivered=false; muted=false; want_detail=false; brc=0
case "$level" in
  alert|critical)
    if [ "$level" = "alert" ] && is_night && [ "$sticky" = "0" ]; then muted=true
    elif [ "$deduped" = "true" ]; then :
    else
      if gui_ok; then
        banner "$level" "$persona" "$title" "$msg" "$h"; brc=$?
        [ "$brc" = 0 ] && delivered=true
        [ "$brc" = 2 ] && { delivered=true; want_detail=true; }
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
  "$points" "$cause" "$advice" "$detail" "$steps"
# 事件已落盘，此时开详情窗才能读到本条（权限被拒时的替代通道）
[ "$want_detail" = "true" ] && { pkill -f 'KagemushaNotify show' 2>/dev/null; /usr/bin/open -n -a "$NOTIFY_APP" --args show --hash "$h" >/dev/null 2>&1; }
exit 0
