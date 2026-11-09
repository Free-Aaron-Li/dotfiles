#!/usr/bin/env bash
# YouTrack issue watcher — 轮询关注的 issue，状态/评论/修复版本变化时经 notify.sh 播报
# 用法: youtrack-issue-watch.sh [issue-id ...]
# 环境: YT_WATCH_ISSUES（默认 AIR-7589）、YT_TOKEN_SERVICE（默认 youtrack-jetbrains）
# 状态: ~/.dsh/state/youtrack-watch.json
# 日志: 由 launchd 经 lib/job-run.sh 写 ~/.dsh/logs/youtrack-issue-watch.log
set -uo pipefail

TOKEN_SVC="${YT_TOKEN_SERVICE:-youtrack-jetbrains}"
STATE_DIR="$HOME/.dsh/state"
STATE_FILE="$STATE_DIR/youtrack-watch.json"
NOTIFY="$HOME/.files/dsh/bin/lib/notify.sh"
COMPONENT="youtrack-watch"
FIELDS='idReadable,summary,resolved,updated,commentsCount,assignee(login,fullName),customFields(name,value(name)),fixVersions(name)'

if [ "$#" -gt 0 ]; then
  ISSUES="$*"
else
  ISSUES="${YT_WATCH_ISSUES:-AIR-7589}"
fi

mkdir -p "$STATE_DIR"

token="$(security find-generic-password -s "$TOKEN_SVC" -w 2>/dev/null)"
if [ -z "$token" ]; then
  echo "[$(date '+%F %T')] ERROR: 钥匙串中找不到 ${TOKEN_SVC}" >&2
  exit 1
fi

cfg="$(mktemp "${TMPDIR:-/tmp}/ytwatch.XXXXXX")"
chmod 600 "$cfg"
printf 'header = "Authorization: Bearer %s"\nheader = "Accept: application/json"\n' "$token" > "$cfg"

PYTMP="$(mktemp "${TMPDIR:-/tmp}/ytwatch-py.XXXXXX")"
chmod 600 "$PYTMP"
trap 'rm -f "$cfg" "$PYTMP"' EXIT
cat > "$PYTMP" <<'PYEOF'
import json, sys

state_path, issue = sys.argv[1], sys.argv[2]
raw = sys.stdin.read()
try:
    cur = json.loads(raw)
except Exception as exc:
    print("ERR\t%s\t响应不是合法 JSON: %s" % (issue, exc))
    sys.exit(0)
if not isinstance(cur, dict) or not cur.get("idReadable"):
    print("ERR\t%s\tAPI 返回异常: %s" % (issue, str(cur)[:160]))
    sys.exit(0)

def field_map(d):
    out = {}
    for f in d.get("customFields") or []:
        v = f.get("value")
        if isinstance(v, dict):
            out[f["name"]] = v.get("name")
        elif isinstance(v, list):
            out[f["name"]] = [x.get("name") for x in v if isinstance(x, dict)]
        else:
            out[f["name"]] = v
    return out

fm = field_map(cur)
snap = {
    "summary": cur.get("summary"),
    "state": fm.get("State"),
    "resolved": cur.get("resolved"),
    "updated": cur.get("updated"),
    "comments": cur.get("commentsCount"),
    "fixVersions": [x.get("name") for x in (cur.get("fixVersions") or [])],
    "assignee": (cur.get("assignee") or {}).get("fullName"),
    "priority": fm.get("Priority"),
    "subsystem": fm.get("Subsystem"),
}

try:
    with open(state_path, encoding="utf-8") as fh:
        store = json.load(fh)
except Exception:
    store = {}
issues = store.get("issues") or {}
prev = issues.get(issue)

issues[issue] = snap
store["issues"] = issues
with open(state_path, "w", encoding="utf-8") as fh:
    json.dump(store, fh, ensure_ascii=False, indent=2)

if prev is None:
    print("BASELINE\t%s\t%s\t%s" % (issue, snap["state"], snap["summary"]))
    sys.exit(0)

diffs = []
pairs = [("state", "状态"), ("priority", "优先级"), ("assignee", "负责人"),
         ("fixVersions", "修复版本"), ("comments", "评论数"), ("resolved", "解决时间")]
for key, label in pairs:
    if prev.get(key) != snap.get(key):
        diffs.append("%s: %s → %s" % (label, prev.get(key), snap.get(key)))
if not diffs and prev.get("updated") != snap.get("updated"):
    diffs.append("有编辑（标题/描述/字段）更新，未见显式字段差异")

if diffs:
    print("CHANGE\t%s\t%s\t%s" % (issue, "；".join(diffs), snap["summary"]))
PYEOF

changed=0

for issue in $ISSUES; do
  resp="$(curl -sS -m 25 -K "$cfg" "https://youtrack.jetbrains.com/api/issues/${issue}?fields=${FIELDS}" 2>/dev/null)"
  if [ -z "$resp" ]; then
    echo "[$(date '+%F %T')] WARN: ${issue} 无响应（网络或 token 问题），本次跳过" >&2
    continue
  fi

  msg="$(printf '%s' "$resp" | python3 "$PYTMP" "$STATE_FILE" "$issue")"
  [ -n "$msg" ] || continue

  while IFS=$'\t' read -r kind id rest; do
    [ -n "${kind:-}" ] || continue
    case "$kind" in
      BASELINE)
        state_now="$(printf '%s' "$rest" | cut -f1)"
        summary="$(printf '%s' "$rest" | cut -f2-)"
        echo "[$(date '+%F %T')] baseline ${id}: ${state_now}"
        "$NOTIFY" info "开始监控 ${id}" "当前状态：${state_now}" \
          --component "$COMPONENT" --persona anna --detail "${summary}" --no-sound >/dev/null 2>&1 || true
        changed=1
        ;;
      CHANGE)
        detail="$(printf '%s' "$rest" | cut -f1)"
        summary="$(printf '%s' "$rest" | cut -f2-)"
        echo "[$(date '+%F %T')] change ${id}: ${detail}"
        "$NOTIFY" warn "${id} 有更新" "${detail}" \
          --component "$COMPONENT" --persona anna --detail "${summary}" >/dev/null 2>&1 || true
        changed=1
        ;;
      ERR)
        echo "[$(date '+%F %T')] error ${id}: ${rest}" >&2
        ;;
    esac
  done <<< "$msg"
done

if [ "$changed" -eq 0 ]; then
  echo "[$(date '+%F %T')] 无变化（已检查：${ISSUES}）"
fi
