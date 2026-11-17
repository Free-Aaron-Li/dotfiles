#!/bin/bash
# graphify-kb-refresh.sh — keep the Graphify knowledge library current.
#
# The Graphify panel reads `~/env/kb/corpus/graphify-out/knowledge.jsonl`. That
# file only exists after a build, and a build spends LLM tokens on every document
# graphify has not cached yet (per-file semantic results are cached, so a refresh
# after a few edited notes is cheap). Three steps, in order:
#
#   1. sync    hardlink the source trees into the corpus (no copies, no drift)
#   2. build   graphify over the corpus, then cluster (names the domains)
#   3. labels  give every new domain a Chinese name (member labels only, never text)
#   4. index   flatten graph.json into the JSONL the page reads
#
# The corpus spans technical docs, skills and ops scripts AND 先生's personal
# notes (docs/life, docs/personal, ~/doc/obsidian) — 2026-11-17 先生 approved
# sending those notes to the DeepSeek backend for semantic extraction.
#
# Usage:
#   graphify-kb-refresh.sh                sync + build + index (the usual run)
#   graphify-kb-refresh.sh --sync-only    refresh the hardlinks only
#   graphify-kb-refresh.sh --index-only   rebuild knowledge.jsonl from graph.json
#   graphify-kb-refresh.sh --build-only   build without re-syncing the corpus
#   graphify-kb-refresh.sh --label-only   re-derive Chinese domain names only
#   graphify-kb-refresh.sh --check        report staleness, change nothing
#   graphify-kb-refresh.sh --quiet        no notifications on success
#
# A build needs DEEPSEEK_API_KEY. It is read from the login keychain (service
# `keys/dsh/dsh-credentials.yaml#DEEPSEEK_API_KEY`); the value is only ever put
# in the child environment and is never echoed.
set -uo pipefail

readonly CORPUS="${HOME}/env/kb/corpus"
readonly GRAPH_DIR="${CORPUS}/graphify-out"
readonly INDEX_FILE="${GRAPH_DIR}/knowledge.jsonl"
readonly LOG="${HOME}/.dsh/logs/graphify-kb.log"
readonly LOCK_DIR="${HOME}/.dsh/storages/graphify/.kb-lock"
readonly PLUGIN_DIR="${HOME}/env/harness/plugins/dsh-graphify"
readonly NOTIFY="${HOME}/.files/dsh/bin/lib/notify.sh"
readonly GRAPHIFY="${HOME}/.local/bin/graphify"
readonly KEYCHAIN_SERVICE="keys/dsh/dsh-credentials.yaml#DEEPSEEK_API_KEY"

MODE="all"
QUIET=0
for arg in "$@"; do
  case "${arg}" in
    --sync-only) MODE="sync" ;;
    --build-only) MODE="build" ;;
    --label-only) MODE="label" ;;
    --index-only) MODE="index" ;;
    --check) MODE="check" ;;
    --quiet) QUIET=1 ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    *) echo "unknown argument: ${arg}" >&2; exit 2 ;;
  esac
done

mkdir -p "$(dirname "${LOG}")" 2>/dev/null || true

log() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"${LOG}"
  if [ "${QUIET}" -eq 0 ]; then printf '%s\n' "$*"; fi
}

notify() {
  local level="$1" title="$2" message="$3"
  [ -x "${NOTIFY}" ] || return 0
  "${NOTIFY}" "${level}" "${title}" "${message}" --component graphify-kb --persona anna >>"${LOG}" 2>&1 || true
}

fail() {
  log "ERROR: $*"
  notify alert "Graphify 知识库刷新失败" "$*"
  exit 1
}

# launchd starts with a minimal PATH, so `node` is not on it even though every
# interactive shell finds it. Resolve once, with the Homebrew locations as
# fallbacks, and export a PATH that covers the tools graphify shells out to.
export PATH="${HOME}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
NODE_BIN="$(command -v node || true)"
if [ -z "${NODE_BIN}" ]; then
  for candidate in /opt/homebrew/bin/node /usr/local/bin/node "${HOME}/.local/bin/node"; do
    if [ -x "${candidate}" ]; then NODE_BIN="${candidate}"; break; fi
  done
fi

if [ "${MODE}" = "check" ]; then
  if [ -f "${GRAPH_DIR}/graph.json" ]; then
    age_days=$(( ( $(date +%s) - $(stat -f %m "${GRAPH_DIR}/graph.json") ) / 86400 ))
    echo "graph.json: ${age_days} 天前"
  else
    echo "graph.json: 不存在"
  fi
  if [ -f "${INDEX_FILE}" ]; then
    echo "knowledge.jsonl: $(wc -c <"${INDEX_FILE}" | tr -d ' ') 字节"
  else
    echo "knowledge.jsonl: 不存在"
  fi
  exit 0
fi

[ -x "${GRAPHIFY}" ] || fail "graphify 不在 ${GRAPHIFY}（先 uv tool install graphifyy）"
[ -n "${NODE_BIN}" ] || fail "找不到 node"

if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
  holder_age=$(( $(date +%s) - $(stat -f %m "${LOCK_DIR}" 2>/dev/null || echo 0) ))
  if [ "${holder_age}" -gt 7200 ]; then
    log "回收过期锁（${holder_age}s）"
    rm -rf "${LOCK_DIR}"
    mkdir "${LOCK_DIR}" 2>/dev/null || fail "拿不到锁"
  else
    log "另一轮刷新正在进行（${holder_age}s），本次跳过"
    exit 0
  fi
fi
trap 'rm -rf "${LOCK_DIR}"' EXIT

# ---- 1. sync --------------------------------------------------------------
# Hardlinks, not copies: a document edited in place keeps one inode, the corpus
# stays current without a copy step, and nothing is duplicated on disk. Symlinks
# are deliberately not followed — graphify's detector ignores them anyway.
sync_corpus() {
  python3 - "${CORPUS}" <<'PY'
import os, pathlib, shutil, sys

corpus = pathlib.Path(sys.argv[1])
home = pathlib.Path.home()

TREES = [
    ('env/docs/dsh', 'docs/dsh', {'.md'}),
    ('env/docs/harness', 'docs/harness', {'.md'}),
    ('env/docs/general', 'docs/general', {'.md'}),
    ('env/docs/learning', 'docs/learning', {'.md'}),
    ('env/docs/life', 'life', {'.md'}),
    ('env/docs/personal', 'personal', {'.md'}),
    ('doc/obsidian', 'obsidian', {'.md'}),
    ('.agents/skills', 'skills', {'.md'}),
    ('.files/dsh/bin', 'ops', {'.sh', '.py'}),
    ('.dsh/profiles/web', 'dsh-config', {'.yml', '.yaml'}),
]
FILES = [('.dsh/AGENTS.md', 'agents/AGENTS.md')]

total = 0
for source, target, exts in TREES:
    root = home / source
    if not root.exists():
        continue
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d not in ('.git', 'node_modules', '__pycache__', '.uvcache', '.attic')]
        for name in filenames:
            path = pathlib.Path(dirpath) / name
            if exts and path.suffix.lower() not in exts:
                continue
            destination = corpus / target / path.relative_to(root)
            destination.parent.mkdir(parents=True, exist_ok=True)
            if destination.exists():
                destination.unlink()
            try:
                os.link(path, destination)
            except OSError:
                shutil.copy2(path, destination)
            total += 1

for source, target in FILES:
    path = home / source
    if not path.exists():
        continue
    destination = corpus / target
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists():
        destination.unlink()
    try:
        os.link(path, destination)
    except OSError:
        shutil.copy2(path, destination)
    total += 1

print(f'synced {total} file(s) into {corpus}')
PY
}

# ---- 2. build -------------------------------------------------------------
build_graph() {
  local key
  key="$(security find-generic-password -s "${KEYCHAIN_SERVICE}" -w 2>/dev/null)"
  if [ -z "${key}" ]; then
    fail "取不到 DEEPSEEK_API_KEY（钥匙串条目 ${KEYCHAIN_SERVICE}）"
  fi
  log "build: graphify over ${CORPUS}（thinking 关闭，6 并发）"
  if ! ( cd "${CORPUS}" && DEEPSEEK_API_KEY="${key}" GRAPHIFY_DISABLE_THINKING=1 GRAPHIFY_MAX_WORKERS=6 "${GRAPHIFY}" . ) >>"${LOG}" 2>&1; then
    fail "graphify 建图失败，详见 ${LOG}"
  fi
  log "build: cluster-only（给知识域起名）"
  if ! ( cd "${CORPUS}" && DEEPSEEK_API_KEY="${key}" GRAPHIFY_DISABLE_THINKING=1 "${GRAPHIFY}" cluster-only . ) >>"${LOG}" 2>&1; then
    log "WARN: cluster-only 失败，保留未命名的知识域"
  fi
}

# ---- 3. labels ------------------------------------------------------------
# graphify names communities in English; the panel is read in Chinese, so the
# names are re-derived from member labels (never document text) and cached in
# graphify-out/knowledge-labels-zh.json. Only domains without a name are sent.
label_domains() {
  local key out status
  key="$(security find-generic-password -s "${KEYCHAIN_SERVICE}" -w 2>/dev/null)"
  if [ -z "${key}" ]; then
    log "WARN: 取不到 DEEPSEEK_API_KEY，跳过中文域名"
    return 0
  fi
  # --min-size 1: even a one-node domain shows up in the 知识域 table, so it gets
  # a Chinese name too rather than falling back to graphify's English label.
  out="$(DEEPSEEK_API_KEY="${key}" "${NODE_BIN}" "${PLUGIN_DIR}/scripts/label-knowledge-zh.mjs" "${GRAPH_DIR}" --min-size 1 2>&1)"
  status=$?
  printf '%s\n' "${out}" >>"${LOG}"
  if [ "${status}" -ne 0 ]; then
    log "WARN: 中文域名生成失败（保留 graphify 的英文名）"
    return 0
  fi
  log "labels: $(printf '%s' "${out}" | grep -E 'zh labels:' | tail -1)"
}

# ---- 4. index -------------------------------------------------------------
build_index() {
  [ -x "${NODE_BIN}" ] || fail "找不到 node"
  local out
  out="$("${NODE_BIN}" "${PLUGIN_DIR}/scripts/build-knowledge-index.mjs" "${GRAPH_DIR}" 2>&1)"
  local status=$?
  printf '%s\n' "${out}" >>"${LOG}"
  if [ "${status}" -ne 0 ]; then
    fail "knowledge.jsonl 生成失败：${out}"
  fi
  log "index: ${out}"

  # The graph page draws precomputed coordinates: 7,278 points of an in-browser
  # force simulation would stall the UI, so the layout runs here once per build.
  out="$("${NODE_BIN}" "${PLUGIN_DIR}/scripts/build-knowledge-layout.mjs" "${GRAPH_DIR}" 2>&1)"
  status=$?
  printf '%s\n' "${out}" >>"${LOG}"
  if [ "${status}" -ne 0 ]; then
    log "WARN: 布局坐标生成失败（图谱页会退回无坐标视图）：${out}"
    return 0
  fi
  log "layout: ${out}"
}

case "${MODE}" in
  sync) sync_corpus ;;
  build) build_graph ;;
  label) label_domains ;;
  index) build_index ;;
  all) sync_corpus; build_graph; label_domains; build_index ;;
esac

summary="$("${NODE_BIN}" -e '
const fs = require("fs");
try {
  const lines = fs.readFileSync(process.argv[1], "utf8").split("\n");
  const meta = JSON.parse(lines[0]);
  console.log(`${meta.indexed} 个知识点 · ${meta.communities} 个知识域 · ${meta.docs} 篇文档`);
} catch (cause) { console.log("索引不可读"); }
' "${INDEX_FILE}" 2>/dev/null)"
log "done: ${summary}"
if [ "${MODE}" = "all" ] || [ "${MODE}" = "build" ] || [ "${MODE}" = "label" ]; then
  notify info "Graphify 知识库已更新" "${summary}"
fi
