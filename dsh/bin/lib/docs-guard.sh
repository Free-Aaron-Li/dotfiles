#!/bin/bash
# =============================================================================
# ~/.files/dsh/bin/lib/docs-guard.sh — 文档越界守卫
# 先生 2026-11-09 令：全机文档统一到唯一规范位置 ~/env/docs/；禁止在仓库/工作区/
# 家目录新建 docs 目录，或把 .md 散落在代码目录当文档产物。
#
# 职责边界：只「检测 + 报警」，**不删除、不移动、不修复**任何文件。
# 调用方：launchd 作业 com.user.docs-guard、daily-routine-check.sh。
#
# 用法：
#   docs-guard.sh [--json] [--quiet] [--notify] [--root DIR]...
#     无参数    人读报告（逐条 V1/V2 + 末行 SUMMARY）
#     --json    {"v1":[...],"v2":[...],"summary":{"v1":N,"v2":N,"roots":[...]}}
#     --quiet   只输出 SUMMARY 行
#     --notify  有违例时调 notify.sh warn（persona anna / component docs-guard），
#               并写 ~/.dsh/logs/docs-guard.log（一行时间戳 + 统计）
#     --root    覆盖默认扫描根，可重复；给定后完全替代默认五根
#     退出码：0 干净 / 1 有违例 / 2 用法或环境错误
#     输出：每行 "V1<TAB>路径" 或 "V2<TAB>路径"，
#           末行 "SUMMARY<TAB>v1=N v2=N roots=R1,R2"
#
# 规则（详见 ~/env/docs/README.md §1/§4 与 ~/.dsh/AGENTS.md §7）：
#   V1 游离 docs 目录：目录名 docs|Docs|documentation|documents；真目录（-L 为假）；
#      且不在 ~/env/docs/ 下。
#   V2 游离 .md 文件：名字以 .md 结尾；不在 ~/env/docs/ 下；文件名不在白名单
#      README/AGENTS/CLAUDE/LICENSE/CHANGELOG/CONTRIBUTING/SKILL/PROJECT/USER/MEMORY。
#   排除段（V1/V2 共用；结构目录）：node_modules .venv venv build build-*
#      cmake-build-* .git third_party vendor .pylibs __pycache__。
#   跳过段（V1/V2 共用；工具/归档/备份/生成型目录，Lead 2026-11-09 收紧）：
#      .memsearch  .archive*（前缀）  .junie  .obsidian*  .dsh-ops  .github
#      .vscode  .cursor  .claude  .codex  .cache  site-packages
#      另：libs 段**只**在 ~/env/cppdepend 下跳过（JRE 的 legal/*.md）。
#   跳过根（V1/V2 共用；整个前缀不纳管）：
#      ~/env/qt（Qt 官方文档与 Examples）
#      ~/source/class/Tutorial_AwesomeQt  ~/source/doc/Tutorial_AwesomeModernCPP
#      ~/source/cpp/awesome-cpp（第三方教程/仓库）
#      ~/doc（个人 Obsidian/学校资料库，本轮不纳管）
#      ~/env/life/finance  ~/env/learning/vocab（生成型数据，写入路径固定）
#      ~/env/learning/cpp/tools/catch2  ~/env/learning/cpp/tools/trompeloeil（vendored）
#   豁免根（V1/V2 共用；「V1 排除段」按整段口径理解）：
#      ~/Documents  ~/source/doc/Tutorial_AwesomeModernCPP
#      ~/.agents  ~/.dsh  ~/.hindsight  ~/Library
#      V2 另放行：~/.claude  ~/.codex  ~/Downloads  ~/Desktop  ~/env/docs
#   软链口径（与 ~/env/docs/README.md「旧路径是软链」一致）：
#      · 名为 docs 的**软链**不算 V1；其下 .md 若在库外，按软链路径算 V2
#        （用 "<dir>/" 作 find 起点让它进入，深度上限 8；目标落在库内/跳过根则跳过）。
#      · 指向库内实体的 .md **软链**不报（旧路径留链是规范做法，实体已在库里）。
#   性能：~/env/qt 整棵不纳管（Qt SDK 38.8 万文件，单棵 find 5–6s，会吃满 5s 预算），
#      在 find 层直接剪；--root 深入其内部时不剪。整轮实测约 0.9s。
#
# 注意：set -uo pipefail 但**不**用 set -e —— find 遇权限告警会非零退出，不能误杀。
# =============================================================================
set -uo pipefail

VERSION="2026-11-09"
TAG="docs-guard"

# ---- 环境 -------------------------------------------------------------------
HOME_DIR="${HOME:-}"
if [ -z "$HOME_DIR" ]; then
  printf 'docs-guard: HOME 未设置（环境错误）\n' >&2
  exit 2
fi
HOME_DIR="${HOME_DIR%/}"

CANON_DIR="$HOME_DIR/env/docs"                                  # 唯一规范库
LOG_DIR="${DSH_LOG_DIR:-$HOME_DIR/.dsh/logs}"
LOG_FILE="$LOG_DIR/$TAG.log"
NOTIFY_BIN="$HOME_DIR/.files/dsh/bin/lib/notify.sh"

# ---- 默认扫描根（存在才扫） --------------------------------------------------
DEFAULT_ROOTS=(
  "$HOME_DIR/env"
  "$HOME_DIR/source"
  "$HOME_DIR/.files"
  "$HOME_DIR/Documents"
  "$HOME_DIR/doc"
)

# ---- 豁免根 ------------------------------------------------------------------
V1_EXEMPT=(
  "$HOME_DIR/env/qt/Docs"
  "$HOME_DIR/Documents"
  "$HOME_DIR/source/doc/Tutorial_AwesomeModernCPP"
  "$HOME_DIR/.agents"
  "$HOME_DIR/.dsh"
  "$HOME_DIR/.hindsight"
  "$HOME_DIR/Library"
)
V2_EXEMPT=(
  "${V1_EXEMPT[@]}"
  "$HOME_DIR/.claude"
  "$HOME_DIR/.codex"
  "$HOME_DIR/Downloads"
  "$HOME_DIR/Desktop"
  "$CANON_DIR"
)

# ---- 路径段排除（find 剪枝 + 过滤双保险） ------------------------------------
SEG_RE='(^|/)(node_modules|\.venv|venv|build|build-[^/]*|cmake-build-[^/]*|\.git|third_party|vendor|\.pylibs|__pycache__)(/|$)'

# ---- 跳过段 / 跳过根（Lead 2026-11-09 收紧；V1/V2 共用） ---------------------
SKIP_SEG_RE='(^|/)(\.memsearch|\.archive[^/]*|\.junie|\.obsidian[^/]*|\.dsh-ops|\.github|\.vscode|\.cursor|\.claude|\.codex|\.cache|site-packages|\.tmp[^/]*|\.tmpchg|\.work)(/|$)'
LIBS_RE='(^|/)libs(/|$)'
CPPDEPEND_DIR="$HOME_DIR/env/cppdepend"      # libs 段只在这个树下跳过

SKIP_ROOTS=(
  "$HOME_DIR/env/qt"
  "$HOME_DIR/source/class/Tutorial_AwesomeQt"
  "$HOME_DIR/source/doc/Tutorial_AwesomeModernCPP"
  "$HOME_DIR/source/cpp/awesome-cpp"
  "$HOME_DIR/doc"
  "$HOME_DIR/env/life/finance"
  "$HOME_DIR/env/learning/vocab"
  "$HOME_DIR/env/learning/cpp/tools/catch2"
  "$HOME_DIR/env/learning/cpp/tools/trompeloeil"
  "$HOME_DIR/env/learning/cpp/tools"              # 工具链索引 PRIMER + vendored 库文档，随代码保留
  "$HOME_DIR/env/learning/cpp/projects/concentration-meter/docs"   # 代码深度相对链接，按例外保留原位
  "$HOME_DIR/env/harness/fan-policy"                                # C# 项目目录 + 同目录 PROVENANCE
  "$HOME_DIR/env/harness/hindsight-page-cap"                         # 生成型产物 out/evidence
  "$HOME_DIR/env/harness/evidence"
  "$HOME_DIR/env/life/tmp"                                          # 临时工作区
  "$HOME_DIR/env/dsh/logs"                                          # 运行态日志与审计锚点
  "$HOME_DIR/env/dsh/links"                                         # 指向 ~/.dsh 的入口软链
  "$HOME_DIR/env/dsh/backups"                                       # 备份副本（含 README 快照）
  "$HOME_DIR/source/class"                                          # 第三方/课程代码仓
  "$HOME_DIR/.files/dsh/patches"                                    # AGENTS §4 要求 README/ROLLBACK 留在此处
  "$HOME_DIR/env/kb/corpus"                                         # 知识库语料镜像（graphify 生成，实体在 ~/env/docs）
  "$HOME_DIR/env/harness/tmp"                                       # 测试/探测临时工作区
  "$HOME_DIR/env/harness/graphify-out"                              # graphify 生成产物（本仓 .gitignore）
  "$HOME_DIR/env/harness/net-diag"                                  # 网络诊断原始记录（生成型证据）
  "$HOME_DIR/.files/patches"                                        # 旧版补丁留档根（与 dsh/patches 同性质）
)

# find 层整棵剪掉的根（大且不纳管）；--root 深入其内部时不剪
FIND_PRUNE_PATHS=(
  "$HOME_DIR/env/qt"
)

usage() {
  cat <<'EOF'
用法：docs-guard.sh [--json] [--quiet] [--notify] [--root DIR]...

  （无参数）   人读报告：逐条 V1/V2 + 末行 SUMMARY
  --json      输出 {"v1":[...],"v2":[...],"summary":{"v1":N,"v2":N,"roots":[...]}}
  --quiet     只输出 SUMMARY 行
  --notify    有违例时调 notify.sh warn（Anna / docs-guard），并写 docs-guard.log
  --root DIR  覆盖默认扫描根，可重复（给定即完全替代默认五根）
  --help      本帮助

退出码：0 干净 / 1 有违例 / 2 用法或环境错误
EOF
}

# ---- 参数解析 ----------------------------------------------------------------
JSON=0
QUIET=0
NOTIFY=0
ROOTS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --json)   JSON=1 ;;
    --quiet)  QUIET=1 ;;
    --notify) NOTIFY=1 ;;
    --root)
      if [ "$#" -lt 2 ]; then
        printf 'docs-guard: --root 缺少参数\n' >&2
        exit 2
      fi
      ROOTS+=("$2")
      shift
      ;;
    --root=*) ROOTS+=("${1#--root=}") ;;
    -h|--help) usage; exit 0 ;;
    *)
      printf 'docs-guard: 未知参数 %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

if [ "$JSON" -eq 1 ] && ! command -v python3 >/dev/null 2>&1; then
  printf 'docs-guard: --json 需要 python3（环境错误）\n' >&2
  exit 2
fi

# ---- 小工具 ------------------------------------------------------------------
# 绝对化 + 校验目录（失败返回 1）
resolve_dir() {
  local p
  p=$(CDPATH= cd -- "$1" 2>/dev/null && pwd -P) || return 1
  [ -n "$p" ] || return 1
  [ -d "$p" ] || return 1
  printf '%s\n' "$p"
}

# 路径是否等于/位于某个前缀之下
under() {
  local p="$1" pre="$2"
  [ "$p" = "$pre" ] && return 0
  case "$p" in
    "$pre"/*) return 0 ;;
  esac
  return 1
}

under_any() {
  local p="$1"
  shift
  local pre
  for pre in "$@"; do
    under "$p" "$pre" && return 0
  done
  return 1
}

is_whitelisted() {
  case "$1" in
    README.md|AGENTS.md|CLAUDE.md|LICENSE.md|CHANGELOG.md|CONTRIBUTING.md|SKILL.md|PROJECT.md|USER.md|MEMORY.md) return 0 ;;
  esac
  return 1
}

# 整路径跳过（V1/V2 共用）：跳过根 + 跳过段 + cppdepend 的 libs 段
skip_path() {
  local p="$1"
  under_any "$p" "${SKIP_ROOTS[@]}" && return 0
  if [[ "$p" =~ $SKIP_SEG_RE ]]; then return 0; fi
  case "$p" in
    "$CPPDEPEND_DIR"/*)
      if [[ "$p" =~ $LIBS_RE ]]; then return 0; fi
      ;;
  esac
  return 1
}

# 软链的最终落点（拿不到就返回空）
resolve_link_target() {
  local p="$1"
  local t
  if command -v realpath >/dev/null 2>&1; then
    t=$(realpath -- "$p" 2>/dev/null) || t=""
  else
    t=$(CDPATH= cd -- "$(dirname -- "$p")" 2>/dev/null && pwd -P) || t=""
    [ -n "$t" ] && t="$t/$(readlink -- "$p" 2>/dev/null)"
  fi
  printf '%s\n' "$t"
}

# ---- 生效扫描根 --------------------------------------------------------------
ACTIVE_ROOTS=()
if [ "${#ROOTS[@]}" -gt 0 ]; then
  for r in ${ROOTS[@]+"${ROOTS[@]}"}; do
    rp=$(resolve_dir "$r") || {
      printf 'docs-guard: 扫描根不存在或不可进入：%s\n' "$r" >&2
      exit 2
    }
    ACTIVE_ROOTS+=("$rp")
  done
else
  for r in ${DEFAULT_ROOTS[@]+"${DEFAULT_ROOTS[@]}"}; do
    [ -d "$r" ] || continue
    rp=$(resolve_dir "$r") || continue
    ACTIVE_ROOTS+=("$rp")
  done
  if [ "${#ACTIVE_ROOTS[@]}" -eq 0 ]; then
    printf 'docs-guard: 默认扫描根全不存在（环境错误）\n' >&2
    exit 2
  fi
fi

# ---- 临时文件 ----------------------------------------------------------------
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/docs-guard.XXXXXX") || {
  printf 'docs-guard: mktemp 失败（环境错误）\n' >&2
  exit 2
}
trap 'rm -rf "$TMPD"' EXIT HUP INT TERM

CAND="$TMPD/cand"
CAND2="$TMPD/cand2"
SYMF="$TMPD/sym"
V1F="$TMPD/v1"
V2F="$TMPD/v2"
FERR="$TMPD/find.err"
PTS="$TMPD/points"
: > "$CAND"; : > "$CAND2"; : > "$SYMF"; : > "$V1F"; : > "$V2F"; : > "$FERR"

# ---- 扫描：单遍 find（每根一次），只吐候选条目 --------------------------------
# 候选 = 名字匹配 docs 系列（含软链）的条目 + 所有 *.md 条目；类型在 bash 里判。
PRUNE=(
  -name node_modules -o -name .venv -o -name venv -o -name build
  -o -name 'build-*' -o -name 'cmake-build-*'
  -o -name .git -o -name third_party -o -name vendor
  -o -name .pylibs -o -name __pycache__
  -o -name .memsearch -o -name '.archive*' -o -name .junie
  -o -name '.obsidian*' -o -name .dsh-ops -o -name .github
  -o -name .vscode -o -name .cursor -o -name .claude -o -name .codex
  -o -name .cache -o -name site-packages
)
CANDS=(
  -name docs -o -name Docs -o -name documentation -o -name documents
  -o -name '*.md'
)

for root in ${ACTIVE_ROOTS[@]+"${ACTIVE_ROOTS[@]}"}; do
  expr=("${PRUNE[@]}")
  for pp in ${FIND_PRUNE_PATHS[@]+"${FIND_PRUNE_PATHS[@]}"}; do
    case "$root" in
      "$pp"|"$pp"/*) : ;;                 # 扫描根本身就在里面：不剪
      *) expr+=(-o -path "$pp") ;;        # 否则整棵剪掉（Qt SDK 等大而无关的树）
    esac
  done
  find "$root" \( "${expr[@]}" \) -prune -o \( "${CANDS[@]}" \) -print \
    >> "$CAND" 2>> "$FERR"
done

# ---- 分类 --------------------------------------------------------------------
# V2 单条判定（主扫描与软链内扫描共用）
classify_md() {
  local p="$1"
  local base="${p##*/}"
  local tgt
  [ -n "$base" ] || return 0
  [ -f "$p" ] || return 0
  under_any "$p" "${V2_EXEMPT[@]}" && return 0
  if [[ "$p" =~ $SEG_RE ]]; then return 0; fi
  skip_path "$p" && return 0
  is_whitelisted "$base" && return 0
  # 指向规范库的 .md 软链：旧路径留链是规范做法，不算「越界生成」
  if [ -L "$p" ]; then
    tgt=$(resolve_link_target "$p")
    [ -n "$tgt" ] && under "$tgt" "$CANON_DIR" && return 0
  fi
  printf '%s\n' "$p" >> "$V2F"
}

# 主扫描分类
while IFS= read -r p; do
  [ -n "$p" ] || continue
  base="${p##*/}"
  case "$base" in
    docs|Docs|documentation|documents)
      if [ -L "$p" ]; then
        # 软链 docs：不算 V1，其内 .md 稍后按软链路径单独扫
        printf '%s\n' "$p" >> "$SYMF"
        continue
      fi
      [ -d "$p" ] || continue
      under "$p" "$CANON_DIR" && continue
      under_any "$p" "${V1_EXEMPT[@]}" && continue
      if [[ "$p" =~ $SEG_RE ]]; then continue; fi
      skip_path "$p" && continue
      printf '%s\n' "$p" >> "$V1F"
      continue
      ;;
  esac
  case "$base" in
    *.md) classify_md "$p" ;;
  esac
done < "$CAND"

# 软链 docs 内部：只按软链路径找 .md（不跟随其它软链，深度上限 8 防跑飞）
while IFS= read -r d; do
  [ -n "$d" ] || continue
  tgt=$(resolve_link_target "$d")
  if [ -n "$tgt" ]; then
    under "$tgt" "$CANON_DIR" && continue
    under_any "$tgt" "${V1_EXEMPT[@]}" && continue
    skip_path "$tgt" && continue
  fi
  find "$d"/ -maxdepth 8 \( "${PRUNE[@]}" \) -prune -o -name '*.md' -print \
    >> "$CAND2" 2>> "$FERR"
done < "$SYMF"

while IFS= read -r p; do
  [ -n "$p" ] || continue
  classify_md "$p"
done < "$CAND2"

# 稳定输出（去重 + 排序）
LC_ALL=C sort -u -o "$V1F" "$V1F"
LC_ALL=C sort -u -o "$V2F" "$V2F"

n1=$(wc -l < "$V1F" | tr -d ' ')
n2=$(wc -l < "$V2F" | tr -d ' ')
total=$((n1 + n2))

ROOTS_STR=""
sep=""
for r in ${ACTIVE_ROOTS[@]+"${ACTIVE_ROOTS[@]}"}; do
  ROOTS_STR="$ROOTS_STR$sep$r"
  sep=","
done

# ---- 输出 --------------------------------------------------------------------
emit_json() {
  python3 - "$V1F" "$V2F" ${ACTIVE_ROOTS[@]+"${ACTIVE_ROOTS[@]}"} <<'PY'
import json
import sys

v1_path, v2_path = sys.argv[1], sys.argv[2]
roots = sys.argv[3:]


def load(path):
    with open(path, 'rb') as fh:
        return [ln.decode('utf-8', 'surrogateescape')
                for ln in fh.read().split(b'\n') if ln]


v1 = load(v1_path)
v2 = load(v2_path)
doc = {
    "v1": v1,
    "v2": v2,
    "summary": {"v1": len(v1), "v2": len(v2), "roots": roots},
}
json.dump(doc, sys.stdout, ensure_ascii=True)
sys.stdout.write("\n")
PY
}

if [ "$JSON" -eq 1 ]; then
  emit_json
else
  if [ "$QUIET" -eq 0 ]; then
    while IFS= read -r p; do
      printf 'V1\t%s\n' "$p"
    done < "$V1F"
    while IFS= read -r p; do
      printf 'V2\t%s\n' "$p"
    done < "$V2F"
  fi
  printf 'SUMMARY\tv1=%s v2=%s roots=%s\n' "$n1" "$n2" "$ROOTS_STR"
fi

# find 报错不改变结论，但要让人看见（--quiet/--json 时保持机器可读）
if [ -s "$FERR" ] && [ "$QUIET" -eq 0 ] && [ "$JSON" -eq 0 ]; then
  errn=$(wc -l < "$FERR" | tr -d ' ')
  printf 'docs-guard: find 报错 %s 行（权限等原因，未计入结果）：%s\n' \
    "$errn" "$(head -n 1 "$FERR")" >&2
fi

# ---- 报警 + 日志（仅 --notify） ----------------------------------------------
if [ "$NOTIFY" -eq 1 ]; then
  mkdir -p "$LOG_DIR" 2>/dev/null || true
  printf '%s\t%s\tv1=%s v2=%s roots=%s\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "$TAG" "$n1" "$n2" "$ROOTS_STR" >> "$LOG_FILE" 2>/dev/null || true
  if [ "$total" -gt 0 ]; then
    { cat "$V1F"; cat "$V2F"; } | head -n 3 > "$PTS"
    points=""
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      points="${points}${p}；"
    done < "$PTS"
    points="${points%；}"                     # 去掉末尾全角分号
    if [ -x "$NOTIFY_BIN" ]; then
      "$NOTIFY_BIN" warn "文档越界守卫" \
        "发现 ${total} 处文档生成在规范位置之外" \
        --component "$TAG" --persona anna --points "$points" \
        >/dev/null 2>&1 || printf 'docs-guard: notify.sh 调用失败（不影响退出码）\n' >&2
    else
      printf 'docs-guard: 通知库缺失，跳过播报：%s\n' "$NOTIFY_BIN" >&2
    fi
  fi
fi

# ---- 退出码 ------------------------------------------------------------------
if [ "$total" -gt 0 ]; then
  exit 1
fi
exit 0
