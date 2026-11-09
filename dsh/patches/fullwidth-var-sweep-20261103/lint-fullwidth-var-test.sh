#!/bin/bash
# lint-fullwidth-var 回归（2026-11-03）：①活动脚本 0 命中 ②能检出 ③能修复 ④干净文件放过
set -uo pipefail
LINT="${LINT:-$HOME/.files/dsh/bin/lib/lint-fullwidth-var.py}"
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  ✅ $*"; }
no() { FAIL=$((FAIL+1)); echo "  ❌ $*"; }
chk() { if [ "$1" = "$2" ]; then ok "$3（=$2）"; else no "$3（期望 $2，实得 $1）"; fi; }

T=$(mktemp -d /tmp/lint-fw.XXXXXX)
trap 'rm -rf "$T"' EXIT

echo "== T1 真实活动脚本集 0 命中 =="
out=$(python3 "$LINT" 2>&1); rc=$?
chk "$rc" 0 "扫描退出码"
printf '%s\n' "$out" | grep -q "0 处" && ok "口径显示 0 处" || no "口径未显示 0 处：$(printf '%s' "$out" | tail -1)"

echo "== T2 能检出（含 set -u 崩行形态）=="
mkdir -p "$T/fix"
# 夹具用 %s 拼出 `$`，避免本测试文件自己成为 lint 命中
printf '#!/bin/bash\nset -u\nCODE=200\nlog() { echo "$*"; }\nlog "✅ 健康（HTTP %sCODE，无标记）"\n' '$' > "$T/fix/bad.sh"
out=$(python3 "$LINT" "$T/fix" 2>&1); rc=$?
chk "$rc" 1 "检出退出码"
printf '%s\n' "$out" | grep -q "bad.sh" && ok "输出点名坏文件" || no "输出未点名"
printf '%s\n' "$out" | grep -q "L5:\$CODE" && ok "报出行号与变量名" || no "行号/变量名缺失"

echo "== T3 能修复且修复后干净 =="
python3 "$LINT" --fix "$T/fix" >/dev/null 2>&1
grep -q 'HTTP ${CODE}，' "$T/fix/bad.sh" && ok "已改成 \${CODE}" || no "未改成 \${CODE}"
python3 "$LINT" "$T/fix" >/dev/null 2>&1; chk "$?" 0 "修复后复扫"
# 修复后必须仍可执行并通过 set -u
LANG=en_US.UTF-8 /bin/bash "$T/fix/bad.sh" >/dev/null 2>&1; chk "$?" 0 "修复后实际跑通（UTF-8 + set -u）"

echo "== T4 干净文件放过 =="
mkdir -p "$T/clean"
printf '#!/bin/bash\necho "普通：${CODE}"\necho "ASCII $CODE 也行"\n' > "$T/clean/good.sh"
python3 "$LINT" "$T/clean" >/dev/null 2>&1; chk "$?" 0 "干净目录"

echo "结果：通过 $PASS / 失败 $FAIL"
[ "$FAIL" -eq 0 ] && { echo "✅ 全角邻近变量 lint 可用且当前全库干净"; exit 0; }
exit 1
