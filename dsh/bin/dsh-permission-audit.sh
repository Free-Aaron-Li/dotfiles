#!/bin/bash
# dsh-permission-audit.sh —— DSH 权限治理：采集 / 审计 / 面板
#
# ══════════════════════════════════════════════════════════════════════════
# 权限处置规程（先生 2026-10-19 令，铁律）
#   1. 官方形式优先：任何权限需求先走 macOS 官方途径 ——
#      用标准 API 触发系统授权弹窗（TCC prompt）/ 用系统设置面板授权 /
#      让请求方具备稳定的 .app 身份（bundle id），而不是让 Homebrew 版本化
#      路径反复注册成新条目。
#   2. 官方无能力时才用自定义面板：本脚本的 --panel 就是那个面板，
#      只做「呈现状态 + 打开官方授权入口」，绝不伪造授权。
#   3. 明令禁止：提权直改 TCC.db（macOS 26/27 上 root 也读不到，已实证）、
#      伪造 csreq、把凭据/值写进 argv。
#   4. 留痕：任何权限状态变化都落 ~/.dsh/logs/permissions-audit.jsonl，
#      并写入安全审计哈希链（~/env/dsh/logs/security-audit/）。
# ══════════════════════════════════════════════════════════════════════════
#
# 用法：
#   dsh-permission-audit.sh              采集快照；与上次不同则落账 + 播报
#   dsh-permission-audit.sh --init       只建基线，不播报
#   dsh-permission-audit.sh --table      直接打印表格（不落账）
#   dsh-permission-audit.sh --json       单行 JSON（不落账）
#   dsh-permission-audit.sh --panel      面板：状态表 + 官方授权入口
#   dsh-permission-audit.sh --open <key> 打开某权限对应的系统设置面板
#   dsh-permission-audit.sh --history [N] 审计历史（默认 10 条）
#   dsh-permission-audit.sh --explain    规程与判定口径
set -uo pipefail

# 责任进程上下文：TCC 按「责任进程」判定授权，DSH 内跑与 launchd 跑的归因不同
# （实测 09:55 DSH 上下文 photos=denied，09:57 launchd 上下文 photos=notDetermined）。
# 基线必须按上下文分别保存，否则每小时审计会在两种归因间反复抖动、误报「权限变化」。
# 只有 launchd 上下文（唯一的连续审计）才播报；手动/DSH 运行仅打印。
CTX="manual"
_prev=""
for _a in "$@"; do
  [ "$_prev" = "--context" ] && CTX="$_a"
  _prev="$_a"
done
case "$CTX" in
  launchd|manual|dsh) ;;
  *) echo "未知上下文：${CTX}（可选 launchd|manual|dsh）" >&2; exit 2 ;;
esac

BIN="${DSH_PERM_BIN:-$HOME/.files/dsh/bin/lib/dsh-permission-audit}"
STATE_DIR="$HOME/.dsh/permissions"
JSONL="$HOME/.dsh/logs/permissions-audit.jsonl"
STATE_JSON="$STATE_DIR/state.$CTX.json"
LATEST_JSON="$STATE_DIR/latest.$CTX.json"
NOTIFY="$HOME/.files/dsh/bin/lib/notify.sh"
AUDIT_APPEND="$HOME/env/harness/audit_append.py"

mkdir -p "$STATE_DIR" "$HOME/.dsh/logs" 2>/dev/null

[ -x "$BIN" ] || { echo "找不到权限采集器：$BIN" >&2; exit 1; }

pane_url() {
  case "$1" in
    screen_recording)  echo "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture" ;;
    accessibility)     echo "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" ;;
    full_disk_access)  echo "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles" ;;
    photos)            echo "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos" ;;
    camera)            echo "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera" ;;
    microphone)        echo "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone" ;;
    contacts)          echo "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts" ;;
    calendars)         echo "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars" ;;
    reminders)         echo "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders" ;;
    speech_recognition) echo "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition" ;;
    bluetooth)         echo "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth" ;;
    *)                 echo "x-apple.systempreferences:com.apple.preference.security" ;;
  esac
}

pane_name() {
  case "$1" in
    screen_recording) echo "屏幕录制" ;; accessibility) echo "辅助功能" ;;
    full_disk_access) echo "完全磁盘访问" ;; photos) echo "照片" ;;
    camera) echo "相机" ;; microphone) echo "麦克风" ;;
    contacts) echo "通讯录" ;; calendars) echo "日历" ;;
    reminders) echo "提醒事项" ;; speech_recognition) echo "语音识别" ;;
    bluetooth) echo "蓝牙" ;; *) echo "$1" ;;
  esac
}

# 沙箱自检：在 ~/.dsh 写探针。DSH 的 workspace-write 沙箱下会失败，
# 此时 full_disk_access 那一行不可信（EPERM 可能来自 seatbelt 而非 TCC）。
sandbox_suspected() {
  local probe="$STATE_DIR/.write-probe.$$"
  if ( : > "$probe" ) 2>/dev/null; then rm -f "$probe"; return 1; else return 0; fi
}

granted() {  # 判定：哪些状态算"已授权"
  case "$1" in
    granted|authorized|limited|fullAccess|allowedAlways|writeOnly) return 0 ;;
    *) return 1 ;;
  esac
}

# ── 无参 / --init：采集并比对 ─────────────────────────────────────────────
snapshot() {
  local init="${1:-}"
  local keys now_ts
  keys="$("$BIN" --keys)" || { echo "采集失败" >&2; exit 1; }
  now_ts="$(date +%Y-%m-%dT%H:%M:%S%z)"

  local old=""
  [ -f "$STATE_JSON" ] && old="$(cat "$STATE_JSON")"

  if [ "$old" = "$keys" ]; then
    if [ "$init" != "--quiet" ]; then echo "权限无变化（$(echo "$keys" | wc -l | tr -d ' ') 项）"; fi
    return 0
  fi

  local changes=""
  if [ -z "$old" ]; then
    changes="基线建立"
  else
    while IFS= read -r line; do
      local k v prev_line prev_v
      k="${line%%=*}"; v="${line#*=}"
      prev_line="$(printf '%s\n' "$old" | grep -E "^${k}=" | head -1)"
      prev_v="${prev_line#*=}"
      [ "$prev_v" != "$v" ] && changes+="${k}:${prev_v}→${v} "
    done <<< "$keys"
    changes="$(echo "$changes" | sed 's/ *$//')"
  fi

  printf '%s\n' "$keys" > "$STATE_JSON"
  "$BIN" > "$LATEST_JSON" 2>/dev/null

  local risk_flag=0 esc="" deesc=""
  if [ -n "$changes" ] && [ "$changes" != "基线建立" ]; then
    for pair in $changes; do
      local k="${pair%%:*}" rest="${pair#*:}" nv="${rest#*→}"
      if granted "$nv"; then esc+="${k} "; risk_flag=1; else deesc+="${k} "; fi
    done
    printf '{"ts":"%s","event":"permission-change","changes":"%s","trigger":"dsh-permission-audit","context":"%s"}\n' \
      "$now_ts" "$changes" "$CTX" >> "$JSONL"
    if [ "$CTX" = "launchd" ]; then
      if [ -n "$esc" ]; then
        "$NOTIFY" warn "权限变化（授予）" "新增授权：$esc" \
          --component permission-audit --persona kagemusha \
          --cause "系统权限状态发生变化" --advice "确认是否符合预期；不需要时在对应面板撤销" >/dev/null 2>&1 || true
      elif [ -n "$deesc" ]; then
        "$NOTIFY" info "权限变化（回收）" "授权已回收：$deesc" \
          --component permission-audit --persona anna >/dev/null 2>&1 || true
      fi
    fi
  else
    printf '{"ts":"%s","event":"permission-baseline","changes":"基线建立","context":"%s"}\n' "$now_ts" "$CTX" >> "$JSONL"
  fi

  # 安全审计哈希链
  if [ -x "$(command -v python3)" ] && [ -f "$AUDIT_APPEND" ]; then
    python3 "$AUDIT_APPEND" "{\"op\":\"permission-audit\",\"target\":\"tcc-preflight\",\"cmd\":\"dsh-permission-audit\",\"result\":\"${changes:-基线建立}\",\"verify\":\"preflight-api\"}" >/dev/null 2>&1 || true
  fi

  [ "$init" = "--quiet" ] && return 0
  if [ -z "$changes" ] || [ "$changes" = "基线建立" ]; then
    echo "已建立基线（$(echo "$keys" | wc -l | tr -d ' ') 项）"
  else
    echo "权限变化：$changes"
  fi
}

# ── --panel ───────────────────────────────────────────────────────────────
panel() {
  local sbx=0
  sandbox_suspected && sbx=1
  "$BIN" | DSH_SBX="$sbx" python3 -c '
import json, sys, unicodedata
def w(s): return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in s)
def pad(s, n): return s + " " * max(0, n - w(s))
cn = {"screen_recording":"屏幕录制","accessibility":"辅助功能","full_disk_access":"完全磁盘访问",
      "photos":"照片","camera":"相机","microphone":"麦克风","contacts":"通讯录",
      "calendars":"日历","reminders":"提醒事项","speech_recognition":"语音识别","bluetooth":"蓝牙"}
pane = {"screen_recording":"Privacy_ScreenCapture","accessibility":"Privacy_Accessibility",
        "full_disk_access":"Privacy_AllFiles","photos":"Privacy_Photos","camera":"Privacy_Camera",
        "microphone":"Privacy_Microphone","contacts":"Privacy_Contacts","calendars":"Privacy_Calendars",
        "reminders":"Privacy_Reminders","speech_recognition":"Privacy_SpeechRecognition","bluetooth":"Privacy_Bluetooth"}
order = {"critical":0,"high":1,"medium":2,"low":3}
d = json.load(sys.stdin)["permissions"]
rows = sorted(d.items(), key=lambda kv: (order.get(kv[1]["risk"],9), kv[0]))
hdr = ("权限","状态","风险","官方面板")
widths = [max([w(hdr[0])] + [w(cn.get(k,k)) for k,_ in rows]),
          max([w(hdr[1])] + [w(v["status"]) for _,v in rows]),
          6,
          max([w(hdr[3])] + [w(pane.get(k,k)) for k,_ in rows])]
inner = sum(widths) + 3*(len(widths)-1)
print("DSH 权限治理面板 —— %d 项" % len(rows))
print()
print(" ".join(pad(x,wd) for x,wd in zip(hdr,widths)))
print("-" * inner)
for k,v in rows:
    cells = [cn.get(k,k), v["status"], v["risk"], pane.get(k,k)]
    print(" ".join(pad(x,wd) for x,wd in zip(cells,widths)))
'
  if [ "$sbx" = 1 ]; then
    echo "⚠️  沙箱内运行：full_disk_access 行不可信（EPERM 可能来自沙箱而非 TCC）。"
    echo "    以 launchd / 终端原生方式运行本脚本可得真值。"
  fi
  echo
  echo "官方入口：dsh-permission-audit.sh --open <key>"
  echo "规程说明：dsh-permission-audit.sh --explain"
}

explain() {
  cat <<'EOF'
权限处置规程（先生 2026-10-19 令）
────────────────────────────────────────────────────────
1. 官方形式优先
   能让系统官方渠道完成的，一律走官方：
   · 由标准 API 触发 TCC 弹窗（CGRequestScreenCaptureAccess / AVCaptureDevice.requestAccess …）
   · 由系统设置面板授予（本脚本 --open 直达）
   · 请求方应有稳定的 .app 身份（bundle id），避免 Homebrew 版本化路径
     每升级一次就注册成"新程序"、条目无限繁殖
2. 官方无能力 → 自定义面板
   本面板只呈现状态 + 打开官方入口，绝不伪造授权、绝不改 TCC.db
3. 禁止项（均已实证不可行或违规）
   · 提权直改 TCC.db：macOS 26/27 上连 root 都是 authorization denied
   · tccutil 对路径型条目（node/python）：-10814 No such bundle identifier
   · tccutil reset SystemPolicyAllFiles：整表清空，会误伤在用授权
4. 留痕
   · 事件流：~/.dsh/logs/permissions-audit.jsonl
   · 安全审计链：~/env/dsh/logs/security-audit/YYYY-MM.log
   · 快照：~/.dsh/permissions/latest.json + state.json
EOF
}

case "${1:---snapshot}" in
  --snapshot) snapshot ;;
  --init)     snapshot --quiet ;;
  --table)    "$BIN" --table ;;
  --json)     "$BIN" ;;
  --keys)     "$BIN" --keys ;;
  --panel)    panel ;;
  --explain)  explain ;;
  --open)     [ -n "${2:-}" ] && open "$(pane_url "$2")" || echo "用法：--open <key>" ;;
  --history)  tail -n "${2:-10}" "$JSONL" 2>/dev/null || echo "暂无记录" ;;
  -h|--help)  sed -n '2,30p' "$0" ;;
  *)          echo "未知参数：$1（--help 查看用法）" >&2; exit 2 ;;
esac
