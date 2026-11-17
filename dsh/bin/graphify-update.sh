#!/bin/bash
# graphify-update.sh — keep the Graphify CLI (PyPI `graphifyy`) current.
#
# Why a separate updater: graphify is a Python CLI installed by `uv tool install
# graphifyy`, so it upgrades on a different cadence from the DSH plugin bundles
# that `com.user.dsh-plugin-updater` covers. The plugin itself (dsh-graphify)
# only reads the report this script writes — it never upgrades anything from a
# model turn.
#
# Modes
#   --check           (default) ask PyPI for the newest release, write the
#                     report the plugin's status tool reads, and notify only
#                     when the answer changed.
#   --upgrade         check, then `uv tool upgrade graphifyy` when newer.
#   --force-upgrade   upgrade even when the versions already match.
#   --json            print the report as JSON (implies --quiet).
#
# Safety
#   - Never upgrades while a graphify build is running (`pgrep -f` on the shim).
#   - Verifies `graphify --version` and `graphify --help` after an upgrade and
#     alerts instead of leaving a half-broken install in place.
#   - Serialized by a directory lock, so a manual run and the launchd job cannot
#     interleave.
#
# Exit: 0 success, 1 failure, 3 skipped (busy), 4 unknown version.
set -u

COMPONENT="graphify-update"
STATE_DIR="${HOME:?}/.dsh/storages/graphify"
REPORT="${STATE_DIR}/version.json"
LOCK_DIR="${STATE_DIR}/.lock"
NOTIFY="${HOME:?}/.files/dsh/bin/lib/notify.sh"
CURL=/usr/bin/curl
# uv lives in ~/.local/bin on this Mac (it is NOT a Homebrew formula here — a
# hardcoded /opt/homebrew/bin/uv made --upgrade a no-op that failed silently
# into the "升级失败" alert). Resolve it, then fall back to the usual spots.
UV="$(command -v uv || true)"
[ -n "$UV" ] || UV="${HOME}/.local/bin/uv"
[ -x "$UV" ] || UV=/opt/homebrew/bin/uv
PY=/usr/bin/python3
SHIM="${HOME:?}/.local/bin/graphify"
PACKAGE="graphifyy"
PYPI="https://pypi.org/pypi/${PACKAGE}/json"

MODE="check"
QUIET=0
JSON=0

usage() {
  sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
}

for arg in "$@"; do
  case "${arg}" in
    --check) MODE="check" ;;
    --upgrade) MODE="upgrade" ;;
    --force-upgrade) MODE="force-upgrade" ;;
    --json) JSON=1; QUIET=1 ;;
    --quiet) QUIET=1 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'graphify-update: unknown argument %s\n' "${arg}" >&2; usage >&2; exit 1 ;;
  esac
done

log() {
  if [ "${QUIET}" -eq 0 ]; then
    printf '%s\n' "$*"
  fi
}

notify() {
  local level="$1" title="$2" message="$3"
  shift 3
  if [ -x "${NOTIFY}" ]; then
    "${NOTIFY}" "${level}" "${title}" "${message}" --component "${COMPONENT}" "$@" >/dev/null 2>&1 || true
  fi
}

mkdir -p "${STATE_DIR}" || exit 1

# One run at a time; a stale lock (older than two hours) is reclaimed so a
# killed run cannot wedge the job forever.
if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
  lock_age=0
  if [ -d "${LOCK_DIR}" ]; then
    lock_age=$(( $(date +%s) - $(stat -f %m "${LOCK_DIR}" 2>/dev/null || echo 0) ))
  fi
  if [ "${lock_age}" -gt 7200 ]; then
    rm -rf "${LOCK_DIR}"
    mkdir "${LOCK_DIR}" 2>/dev/null || exit 1
  else
    log "another graphify-update run holds the lock; skipping"
    exit 3
  fi
fi
trap 'rm -rf "${LOCK_DIR}"' EXIT INT TERM

installed=""
if [ -x "${SHIM}" ]; then
  installed="$("${SHIM}" --version 2>/dev/null | head -1 | awk '{print $2}')"
fi

latest="$("${CURL}" -fsS --max-time 20 "${PYPI}" 2>/dev/null \
  | "${PY}" -c 'import json,sys;print(json.load(sys.stdin)["info"]["version"])' 2>/dev/null)"

if [ -z "${latest}" ]; then
  log "could not read the newest graphifyy release from PyPI"
  notify warn "Graphify 更新检查失败" "无法读取 PyPI 上 ${PACKAGE} 的最新版本（网络或 PyPI 故障），已保留现有 ${installed:-未知} 版本"
  exit 1
fi

# Semantic comparison; a plain string compare would call 0.9.9 newer than 0.9.10.
verdict="$("${PY}" - "${installed:-0.0.0}" "${latest}" <<'PY'
import sys
def parse(v):
    parts = v.split(".")
    nums = []
    for p in parts[:3]:
        digits = "".join(ch for ch in p if ch.isdigit())
        nums.append(int(digits) if digits else 0)
    while len(nums) < 3:
        nums.append(0)
    return tuple(nums)
cur, new = parse(sys.argv[1]), parse(sys.argv[2])
print("newer" if new > cur else ("same" if new == cur else "ahead"))
PY
)"

previous_latest=""
if [ -f "${REPORT}" ]; then
  previous_latest="$("${PY}" -c 'import json,sys
try:
    print(json.load(open(sys.argv[1])).get("latest",""))
except Exception:
    print("")' "${REPORT}" 2>/dev/null)"
fi

log "installed ${installed:-unknown} · newest ${latest} on PyPI (${verdict})"

upgraded_from=""
upgraded_to=""
status_line="checked"
exit_code=0

busy="$(pgrep -f "${SHIM}" 2>/dev/null || true)"
if [ "${MODE}" != "check" ] && [ -n "${busy}" ]; then
  log "a graphify process is running (pid ${busy}); deferring the upgrade"
  notify info "Graphify 更新已推迟" "有 graphify 进程在跑（pid ${busy}），本次不升级，等下一轮"
  exit 3
fi

if { [ "${verdict}" = "newer" ] && [ "${MODE}" != "check" ]; } || [ "${MODE}" = "force-upgrade" ]; then
  log "upgrading ${installed:-unknown} → ${latest}"
  if "${UV}" tool upgrade "${PACKAGE}" >/dev/null 2>&1; then
    new_version="$("${SHIM}" --version 2>/dev/null | head -1 | awk '{print $2}')"
    if [ -z "${new_version}" ]; then
      log "upgrade finished but 'graphify --version' printed nothing"
      notify alert "Graphify 升级后不可用" "uv tool upgrade ${PACKAGE} 完成，但 graphify --version 无输出；插件会报缺少可执行文件" --persona kagemusha
      exit_code=1
    elif ! "${SHIM}" --help >/dev/null 2>&1; then
      log "upgrade finished but 'graphify --help' failed"
      notify alert "Graphify 升级后 CLI 异常" "已升到 ${new_version}，但 graphify --help 失败；请检查上游是否改了 CLI，必要时回退" --persona kagemusha
      exit_code=1
    else
      upgraded_from="${installed:-unknown}"
      upgraded_to="${new_version}"
      installed="${new_version}"
      status_line="upgraded"
      log "upgraded to ${new_version}"
    fi
  else
    log "uv tool upgrade ${PACKAGE} failed"
    notify alert "Graphify 升级失败" "uv tool upgrade ${PACKAGE} 失败；仍是 ${installed:-未知} 版本，插件可继续工作" --persona kagemusha
    exit_code=1
  fi
elif [ "${verdict}" = "newer" ]; then
  status_line="available"
  log "update available: ${latest} (run with --upgrade)"
fi

payload_json="$("${PY}" - "${REPORT}" "${STATE_DIR}" "${latest}" "${installed:-}" "${verdict}" \
  "${upgraded_from}" "${upgraded_to}" "${status_line}" "${PACKAGE}" <<'PY'
import json, os, sys, tempfile, datetime
report, state_dir, latest, installed, verdict, up_from, up_to, status_line, package = sys.argv[1:10]
path = report
previous = {}
if os.path.exists(path):
    try:
        previous = json.load(open(path))
    except Exception:
        previous = {}
now = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
payload = {
    "package": package,
    "latest": latest,
    "installed": installed or previous.get("installed", ""),
    "verdict": verdict,
    "status": status_line,
    "checkedAt": now,
    "source": "pypi",
    "lastUpgradeAt": previous.get("lastUpgradeAt", ""),
    "lastUpgradeFrom": previous.get("lastUpgradeFrom", ""),
    "lastUpgradeTo": previous.get("lastUpgradeTo", ""),
}
if up_to:
    payload["lastUpgradeAt"] = now
    payload["lastUpgradeFrom"] = up_from
    payload["lastUpgradeTo"] = up_to
fd, tmp = tempfile.mkstemp(dir=state_dir, prefix="version.", suffix=".json")
with os.fdopen(fd, "w") as handle:
    json.dump(payload, handle, ensure_ascii=False, indent=2)
    handle.write("\n")
os.replace(tmp, path)
print(json.dumps(payload, ensure_ascii=False, indent=2))
PY
)"

if [ "${JSON}" -eq 1 ]; then
  printf '%s\n' "${payload_json}"
fi

# Notify on change only: a daily "still current" banner is noise.
if [ -n "${upgraded_to}" ]; then
  notify info "Graphify 已升级" "graphifyy ${upgraded_from} → ${upgraded_to}；插件下次调用即生效，图谱可跑 /graphify build update 重建"
elif [ "${status_line}" = "available" ] && [ "${previous_latest}" != "${latest}" ]; then
  notify info "Graphify 有新版本" "PyPI 上 ${latest} 已发布（本机 ${installed:-未知}）；运行 graphify-update.sh --upgrade，或等每日作业自动升级"
fi

exit "${exit_code}"
