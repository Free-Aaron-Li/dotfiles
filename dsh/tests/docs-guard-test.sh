#!/bin/bash
# =============================================================================
# ~/.files/dsh/tests/docs-guard-test.sh — docs-guard.sh 离线回归
#
# 纯离线：全部证据来自 mktemp -d 造出来的假树（两棵：干净的 / 脏的），
# 通过 --root 指向它们；每次调用都把 HOME 改指假 HOME（这样规范库
# $HOME/env/docs 也在临时目录里，可以在不触碰真实家目录的前提下验证豁免）。
# 不发通知、不联网、不写真实日志。
#
# 覆盖（对应任务书 1–6 条）：
#   1 规范库内 docs/ 下的 .md → 不报；
#   2 真目录 repo/docs/x.md → V1 + V2 双命中；
#   3 repo/docs 是软链 → 不算 V1，但其内 .md 在允许根外时按软链路径算 V2；
#   4 根级白名单 README.md / AGENTS.md 等 → 不报；
#   5 node_modules / .venv / build / build-* / cmake-build-* 内 → 不报；
#   6 退出码 0/1/2、--json 可被 python3 -m json.tool 解析、--quiet 只一行。
#   另加（Lead 2026-11-09 收紧后）：.memsearch / .archive* / .dsh-ops / .obsidian
#   等跳过段不报、~/doc 前缀整体不纳管；
#   以及 --notify 的 notify.sh 参数与日志、重复 --root、--root 直接指规范库。
#
# 末行打印 "PASS n / FAIL m"；FAIL≠0 时退出码 1。
# =============================================================================
set -uo pipefail

TEST_DIR=$(cd -- "$(dirname -- "$0")" && pwd) || exit 1
GUARD="$TEST_DIR/../bin/lib/docs-guard.sh"
if [ ! -f "$GUARD" ]; then
  printf 'docs-guard-test: 找不到被测脚本 %s\n' "$GUARD" >&2
  exit 1
fi

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$1"
  if [ -n "${2:-}" ]; then printf '      %s\n' "$2"; fi
}
TAB=$(printf '\t')

# ---- 临时假树 + 假 HOME ------------------------------------------------------
TMP=$(mktemp -d "${TMPDIR:-/tmp}/docs-guard-test.XXXXXX") || {
  printf 'docs-guard-test: mktemp 失败\n' >&2
  exit 1
}
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

# macOS 的 TMPDIR 在 /var/folders/...（/var -> /private/var），先物理化，
# 让 $FAKE_HOME/env/docs 与脚本内部 pwd -P 出来的路径逐字一致。
TMP=$(cd -- "$TMP" && pwd -P) || exit 1
FAKE_HOME="$TMP/home"
CLEAN_ROOT="$FAKE_HOME/env"
TREE="$TMP/tree"
LT="$TMP/linktarget"          # 软链 docs 的落点（假树之外）
RC=0
OUT=""

# ---- 造树 1：干净（规范库 + 白名单 + 排除段 + 指向库内的软链） ---------------
mkdir -p "$CLEAN_ROOT/docs/learning" \
         "$CLEAN_ROOT/proj/src" \
         "$CLEAN_ROOT/proj/node_modules/pkg/docs" \
         "$CLEAN_ROOT/proj/.venv/lib/docs" \
         "$CLEAN_ROOT/proj/build/gen" \
         "$CLEAN_ROOT/proj/third_party/vendor/docs" || exit 1
printf '# 规范库里的学习文档\n'    > "$CLEAN_ROOT/docs/learning/guide.md"
printf '# 规范库门面\n'            > "$CLEAN_ROOT/docs/README.md"
printf '# 仓库门面\n'              > "$CLEAN_ROOT/proj/README.md"
printf '# 仓库规程\n'              > "$CLEAN_ROOT/proj/AGENTS.md"
printf '# 贡献指南\n'              > "$CLEAN_ROOT/proj/CONTRIBUTING.md"
printf 'int main(void) { return 0; }\n' > "$CLEAN_ROOT/proj/src/main.c"
printf '# 依赖包里的文档\n'        > "$CLEAN_ROOT/proj/node_modules/pkg/docs/dep.md"
printf '# 虚拟环境里的文档\n'      > "$CLEAN_ROOT/proj/.venv/lib/docs/v.md"
printf '# 构建目录里的文档\n'      > "$CLEAN_ROOT/proj/build/gen/out.md"
printf '# 第三方源码里的文档\n'    > "$CLEAN_ROOT/proj/third_party/vendor/docs/t.md"
ln -s "$CLEAN_ROOT/docs"                              "$CLEAN_ROOT/proj/docs"    # 规范做法：软链回库
ln -s "$CLEAN_ROOT/docs/learning/guide.md"            "$CLEAN_ROOT/proj/NOTES.md" # 旧路径留链

# ---- 造树 2：脏（各种越界形态） ---------------------------------------------
mkdir -p "$TREE/repo/docs" \
         "$TREE/repo/documentation" \
         "$TREE/repo/pkg/Docs" \
         "$TREE/repo/node_modules/pkg/docs" \
         "$TREE/repo/.venv/lib/docs" \
         "$TREE/repo/build/docs" \
         "$TREE/repo/build-abc/docs" \
         "$TREE/repo/cmake-build-debug/docs" \
         "$TREE/linked" \
         "$LT/sub" || exit 1
printf '# 越界 docs 笔记\n'        > "$TREE/repo/docs/notes.md"
printf '# 越界 docs 门面\n'        > "$TREE/repo/docs/README.md"
printf '# 越界 documentation\n'    > "$TREE/repo/documentation/intro.md"
printf '# 越界 Docs（大写）\n'     > "$TREE/repo/pkg/Docs/lore.md"
printf '# 散落笔记\n'              > "$TREE/repo/loose-notes.md"
printf '# 仓库门面\n'              > "$TREE/repo/README.md"
printf '# 仓库规程\n'              > "$TREE/repo/AGENTS.md"
printf '# 依赖里的文档\n'          > "$TREE/repo/node_modules/pkg/docs/dep.md"
printf '# 虚拟环境里的文档\n'      > "$TREE/repo/.venv/lib/docs/v.md"
printf '# build 里的文档\n'        > "$TREE/repo/build/docs/b.md"
printf '# build-abc 里的文档\n'    > "$TREE/repo/build-abc/docs/c.md"
printf '# cmake-build 里的文档\n'  > "$TREE/repo/cmake-build-debug/docs/d.md"
printf '# 软链目标里的笔记\n'      > "$LT/sub/hidden.md"
printf '# 软链目标里的门面\n'      > "$LT/README.md"
ln -s "$LT" "$TREE/linked/docs"    # repo/docs 是软链：不算 V1，其内 .md 算 V2

# 跳过段样本（.memsearch / .dsh-ops / .archive* / .obsidian），都不该报
mkdir -p "$TREE/repo/.memsearch/memory" \
         "$TREE/repo/.dsh-ops/vault/backup" \
         "$TREE/repo/.archive-v0.1/10-Learning" \
         "$TREE/repo/.obsidian" || exit 1
printf '# 记忆库快照\n'   > "$TREE/repo/.memsearch/memory/2026-09-01.md"
printf '# 备份快照\n'     > "$TREE/repo/.dsh-ops/vault/backup/b.md"
printf '# 归档快照\n'     > "$TREE/repo/.archive-v0.1/10-Learning/old.md"
printf '# 编辑器配置\n'   > "$TREE/repo/.obsidian/config.md"

# ~/doc（个人 Obsidian/学校资料库）整段不纳管：整棵跳过，连 docs 目录也不算 V1
mkdir -p "$FAKE_HOME/doc/obsidian/notes" "$FAKE_HOME/doc/school/docs" || exit 1
printf '# 个人笔记\n'     > "$FAKE_HOME/doc/obsidian/notes/note.md"
printf '# 课业资料\n'     > "$FAKE_HOME/doc/school/docs/school.md"

V1_A="$TREE/repo/docs"
V1_B="$TREE/repo/documentation"
V1_C="$TREE/repo/pkg/Docs"
V2_A="$TREE/repo/docs/notes.md"
V2_B="$TREE/repo/documentation/intro.md"
V2_C="$TREE/repo/pkg/Docs/lore.md"
V2_D="$TREE/repo/loose-notes.md"
V2_E="$TREE/linked/docs/sub/hidden.md"
LOG_FILE="$FAKE_HOME/.dsh/logs/docs-guard.log"
NOTIFY_STUB="$FAKE_HOME/.files/dsh/bin/lib/notify.sh"
NOTIFY_ARGV="$TMP/notify.argv"

# ---- 断言工具 ----------------------------------------------------------------
run() { # run [args...] → $OUT 收 stdout，$RC 收退出码；HOME 指假 HOME
  OUT=$(HOME="$FAKE_HOME" /bin/bash "$GUARD" "$@" 2>/dev/null)
  RC=$?
}
check_rc() { # <描述> <期望码>
  if [ "$RC" -eq "$2" ]; then
    pass "$1"
  else
    fail "$1" "退出码 $RC ≠ 期望 $2"
  fi
}
check_out_eq() { # <描述> <期望整段输出>
  if [ "$OUT" = "$2" ]; then
    pass "$1"
  else
    fail "$1" "输出不符：[$OUT]"
  fi
}
check_has_line() { # <描述> <期望整行>
  if printf '%s\n' "$OUT" | grep -Fxq -- "$2"; then
    pass "$1"
  else
    fail "$1" "缺行：[$2]"
  fi
}
check_no_line() { # <描述> <不应出现的整行>
  if printf '%s\n' "$OUT" | grep -Fxq -- "$2"; then
    fail "$1" "不该出现：[$2]"
  else
    pass "$1"
  fi
}
check_contains() { # <描述> <子串>（在 $OUT 里）
  case "$OUT" in
    *"$2"*) pass "$1" ;;
    *) fail "$1" "输出里没有：[$2]" ;;
  esac
}
check_file_line() { # <描述> <文件> <期望整行>
  if [ -f "$2" ] && grep -Fxq -- "$3" "$2"; then
    pass "$1"
  else
    fail "$1" "文件里没有 [$3]：$2"
  fi
}

# JSON 解析：把 v1/v2 数组落盘，打印 "v1 v2 roots数"
json_parse() { # <json 文件>
  python3 - "$1" "$TMP/json.v1" "$TMP/json.v2" <<'PY'
import json
import sys

with open(sys.argv[1], 'rb') as fh:
    doc = json.loads(fh.read().decode('utf-8'))
for path, rows in ((sys.argv[2], doc["v1"]), (sys.argv[3], doc["v2"])):
    with open(path, 'w', encoding='utf-8') as out:
        for row in rows:
            out.write(row + "\n")
summary = doc["summary"]
print(summary["v1"], summary["v2"], len(summary["roots"]))
PY
}

# =============================================================================
# 用例 1：干净树（规范库 / 白名单 / 排除段 / 指向库内的软链）→ 0 违规 rc 0
# =============================================================================
run --root "$CLEAN_ROOT"
check_rc 'C1 干净树退出码 0' 0
check_out_eq "C1 干净树只出新 SUMMARY 一行" "SUMMARY${TAB}v1=0 v2=0 roots=$CLEAN_ROOT"
check_no_line 'C1 规范库内 .md 不报' "V2${TAB}$CLEAN_ROOT/docs/learning/guide.md"
check_no_line 'C1 指向库内的 docs 软链不算 V1' "V1${TAB}$CLEAN_ROOT/proj/docs"
check_no_line 'C1 指向库内的 .md 软链不报' "V2${TAB}$CLEAN_ROOT/proj/NOTES.md"
check_no_line 'C1 根级 README.md 不报' "V2${TAB}$CLEAN_ROOT/proj/README.md"
check_no_line 'C1 根级 AGENTS.md 不报' "V2${TAB}$CLEAN_ROOT/proj/AGENTS.md"
check_no_line 'C1 node_modules 内不报' "V2${TAB}$CLEAN_ROOT/proj/node_modules/pkg/docs/dep.md"
check_no_line 'C1 .venv 内不报' "V2${TAB}$CLEAN_ROOT/proj/.venv/lib/docs/v.md"
check_no_line 'C1 build 内不报' "V2${TAB}$CLEAN_ROOT/proj/build/gen/out.md"
check_no_line 'C1 third_party 内不报' "V2${TAB}$CLEAN_ROOT/proj/third_party/vendor/docs/t.md"

# 默认不写日志（只有 --notify 才写）
if [ -e "$LOG_FILE" ]; then
  fail 'C1 不带 --notify 时不写日志' "日志被创建了：$LOG_FILE"
else
  pass 'C1 不带 --notify 时不写日志'
fi

# =============================================================================
# 用例 2：脏树（文本报告）→ V1=3 V2=5 rc 1
# =============================================================================
run --root "$TREE"
check_rc 'C2 脏树退出码 1' 1
check_has_line 'C2 SUMMARY 计数正确' "SUMMARY${TAB}v1=3 v2=5 roots=$TREE"
check_has_line 'C2 真目录 repo/docs 命中 V1' "V1${TAB}$V1_A"
check_has_line 'C2 documentation 目录命中 V1' "V1${TAB}$V1_B"
check_has_line 'C2 大写 Docs 目录命中 V1' "V1${TAB}$V1_C"
check_has_line 'C2 repo/docs 内 .md 命中 V2' "V2${TAB}$V2_A"
check_has_line 'C2 documentation 内 .md 命中 V2' "V2${TAB}$V2_B"
check_has_line 'C2 大写 Docs 内 .md 命中 V2' "V2${TAB}$V2_C"
check_has_line 'C2 散落 .md 命中 V2' "V2${TAB}$V2_D"
check_no_line 'C2 docs 软链不算 V1' "V1${TAB}$TREE/linked/docs"
check_has_line 'C2 软链 docs 内 .md 按软链路径命中 V2' "V2${TAB}$V2_E"
check_no_line 'C2 白名单 README.md 不报' "V2${TAB}$TREE/repo/docs/README.md"
check_no_line 'C2 白名单 AGENTS.md 不报' "V2${TAB}$TREE/repo/AGENTS.md"
check_no_line 'C2 node_modules 内 docs 不报' "V1${TAB}$TREE/repo/node_modules/pkg/docs"
check_no_line 'C2 node_modules 内 .md 不报' "V2${TAB}$TREE/repo/node_modules/pkg/docs/dep.md"
check_no_line 'C2 .venv 内 docs 不报' "V1${TAB}$TREE/repo/.venv/lib/docs"
check_no_line 'C2 build 内 docs 不报' "V1${TAB}$TREE/repo/build/docs"
check_no_line 'C2 build-* 内 docs 不报' "V1${TAB}$TREE/repo/build-abc/docs"
check_no_line 'C2 cmake-build-* 内 docs 不报' "V1${TAB}$TREE/repo/cmake-build-debug/docs"
check_no_line 'C2 .memsearch 内 .md 不报' "V2${TAB}$TREE/repo/.memsearch/memory/2026-09-01.md"
check_no_line 'C2 .dsh-ops 内 .md 不报' "V2${TAB}$TREE/repo/.dsh-ops/vault/backup/b.md"
check_no_line 'C2 .archive* 内 .md 不报' "V2${TAB}$TREE/repo/.archive-v0.1/10-Learning/old.md"
check_no_line 'C2 .obsidian 内 .md 不报' "V2${TAB}$TREE/repo/.obsidian/config.md"

# =============================================================================
# 用例 3：--quiet 只输出 SUMMARY 一行
# =============================================================================
run --quiet --root "$TREE"
check_rc 'C3 --quiet 退出码仍为 1' 1
check_out_eq 'C3 --quiet 只有 SUMMARY 一行' "SUMMARY${TAB}v1=3 v2=5 roots=$TREE"

# =============================================================================
# 用例 4：--json 结构与可解析性
# =============================================================================
run --json --root "$TREE"
check_rc 'C4 --json 退出码 1' 1
printf '%s\n' "$OUT" > "$TMP/out.json"
if python3 -m json.tool "$TMP/out.json" > /dev/null 2>&1; then
  pass 'C4 --json 可被 python3 -m json.tool 解析'
else
  fail 'C4 --json 可被 python3 -m json.tool 解析' "输出：$OUT"
fi
COUNTS=$(json_parse "$TMP/out.json")
if [ "$COUNTS" = "3 5 1" ]; then
  pass 'C4 --json 的 summary/数组一致（v1=3 v2=5 roots=1）'
else
  fail 'C4 --json 的 summary/数组一致' "得到：[$COUNTS]"
fi
check_file_line 'C4 --json v1 数组含 repo/docs' "$TMP/json.v1" "$V1_A"
check_file_line 'C4 --json v2 数组含散落笔记' "$TMP/json.v2" "$V2_D"
check_file_line 'C4 --json v2 数组含软链路径' "$TMP/json.v2" "$V2_E"
if grep -Fq "$TREE/linked/docs" "$TMP/json.v1"; then
  fail 'C4 --json v1 数组不含软链 docs' "命中 $TREE/linked/docs"
else
  pass 'C4 --json v1 数组不含软链 docs'
fi

# --json 与 --quiet 同时给：JSON 优先
run --json --quiet --root "$TREE"
case "$OUT" in
  \{*) pass 'C4 --json 优先于 --quiet' ;;
  *) fail 'C4 --json 优先于 --quiet' "输出：[$OUT]" ;;
esac

# =============================================================================
# 用例 5：--root 语义（覆盖默认根、可重复）
# =============================================================================
run --root "$CLEAN_ROOT" --root "$TREE"
check_rc 'C5 重复 --root 退出码 1' 1
check_has_line 'C5 重复 --root 时 roots 列出两个根' \
  "SUMMARY${TAB}v1=3 v2=5 roots=$CLEAN_ROOT,$TREE"
check_has_line 'C5 重复 --root 时脏根仍命中' "V1${TAB}$V1_A"

run --root "$CLEAN_ROOT/docs"
check_rc 'C5 --root 直指规范库时退出码 0' 0
check_out_eq 'C5 --root 直指规范库时 0 违规' \
  "SUMMARY${TAB}v1=0 v2=0 roots=$CLEAN_ROOT/docs"

# =============================================================================
# 用例 6：用法 / 环境错误 → rc 2
# =============================================================================
run --bogus
check_rc 'C6 未知参数退出码 2' 2
run --root "$TMP/does-not-exist"
check_rc 'C6 显式根不存在退出码 2' 2
run --root
check_rc 'C6 --root 缺参退出码 2' 2

# =============================================================================
# 用例 7：--notify 调 notify.sh + 写日志
# =============================================================================
mkdir -p "$(dirname -- "$NOTIFY_STUB")" "$(dirname -- "$LOG_FILE")" || exit 1
{
  printf '#!/bin/bash\n'
  printf 'printf "%%s\\n" "$*" >> %s\n' "\"$NOTIFY_ARGV\""
} > "$NOTIFY_STUB"
chmod 755 "$NOTIFY_STUB"

run --notify --root "$TREE"
check_rc 'C7 --notify 有违规时退出码 1' 1
if [ -f "$NOTIFY_ARGV" ]; then
  pass 'C7 --notify 调用了 notify.sh'
  ARGS=$(cat "$NOTIFY_ARGV")
  case "$ARGS" in
    'warn '*) pass 'C7 首参为 warn' ;;
    *) fail 'C7 首参为 warn' "参数：[$ARGS]" ;;
  esac
  case "$ARGS" in
    *文档越界守卫*) pass 'C7 标题为「文档越界守卫」' ;;
    *) fail 'C7 标题为「文档越界守卫」' "参数：[$ARGS]" ;;
  esac
  case "$ARGS" in
    *发现\ 8\ 处文档生成在规范位置之外*) pass 'C7 正文含违规总数 8' ;;
    *) fail 'C7 正文含违规总数 8' "参数：[$ARGS]" ;;
  esac
  case "$ARGS" in
    *--component\ docs-guard*) pass 'C7 --component docs-guard' ;;
    *) fail 'C7 --component docs-guard' "参数：[$ARGS]" ;;
  esac
  case "$ARGS" in
    *--persona\ anna*) pass 'C7 --persona anna' ;;
    *) fail 'C7 --persona anna' "参数：[$ARGS]" ;;
  esac
  case "$ARGS" in
    *--points*) pass 'C7 --points 存在' ;;
    *) fail 'C7 --points 存在' "参数：[$ARGS]" ;;
  esac
  PTS_N=$(printf '%s\n' "$ARGS" | grep -o -- "$TREE" | wc -l | tr -d ' ')
  if [ "$PTS_N" -ge 1 ] && [ "$PTS_N" -le 3 ]; then
    pass "C7 --points 最多列 3 条路径（实际 ${PTS_N}）"
  else
    fail 'C7 --points 最多列 3 条路径' "实际 $PTS_N 条：[$ARGS]"
  fi
  case "$ARGS" in
    *'；--'*) fail 'C7 points 末尾不留全角分号' "参数：[$ARGS]" ;;
    *) pass 'C7 points 末尾不留全角分号' ;;
  esac
else
  fail 'C7 --notify 调用了 notify.sh' "桩未被调用：$NOTIFY_ARGV"
fi
if [ -f "$LOG_FILE" ] && grep -Fq "v1=3 v2=5" "$LOG_FILE"; then
  pass 'C7 --notify 写了带统计的日志'
else
  fail 'C7 --notify 写了带统计的日志' "日志：$LOG_FILE"
fi

# 干净树 + --notify：不报警，但日志照写一行
rm -f "$NOTIFY_ARGV"
run --notify --root "$CLEAN_ROOT"
check_rc 'C7 干净树 --notify 退出码 0' 0
if [ -e "$NOTIFY_ARGV" ]; then
  fail 'C7 干净树不调 notify.sh' "桩被调用了：$(cat "$NOTIFY_ARGV")"
else
  pass 'C7 干净树不调 notify.sh'
fi
LOG_N=$(wc -l < "$LOG_FILE" | tr -d ' ')
if [ "$LOG_N" -eq 2 ] && grep -Fq "v1=0 v2=0" "$LOG_FILE"; then
  pass 'C7 每次 --notify 都留一行日志（含 0 违规）'
else
  fail 'C7 每次 --notify 都留一行日志（含 0 违规）' "行数 $LOG_N"
fi

# =============================================================================
# 用例 8：~/doc 前缀整段不纳管（个人 Obsidian / 学校资料库）
# =============================================================================
run --root "$FAKE_HOME/doc"
check_rc 'C8 ~/doc 前缀整体跳过（退出码 0）' 0
check_out_eq 'C8 ~/doc 前缀整体跳过（0 违规）' \
  "SUMMARY${TAB}v1=0 v2=0 roots=$FAKE_HOME/doc"
check_no_line 'C8 ~/doc 下 .md 不报' "V2${TAB}$FAKE_HOME/doc/obsidian/notes/note.md"
check_no_line 'C8 ~/doc/school/docs 不算 V1' "V1${TAB}$FAKE_HOME/doc/school/docs"

run --root "$FAKE_HOME/doc" --root "$TREE"
check_rc 'C8 ~/doc 与脏树同扫时退出码仍为 1' 1
check_has_line 'C8 ~/doc 不贡献违规（计数仍 3/5）' \
  "SUMMARY${TAB}v1=3 v2=5 roots=$FAKE_HOME/doc,$TREE"

# =============================================================================
# 汇总
# =============================================================================
printf '\nPASS %d / FAIL %d\n' "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
exit 0
