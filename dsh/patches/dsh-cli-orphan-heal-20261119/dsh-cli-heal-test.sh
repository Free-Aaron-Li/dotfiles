#!/usr/bin/env bash
# dsh-cli-heal-test.sh —— lib/dsh-keywrap.sh 的「命令行入口自愈」离线回归（2026-11-19）
#
# 背景：npm 全局升级被 dp-stop 的 SIGTERM 打断后，只摘掉了 /opt/homebrew/bin/dsh 软链
# （npm reify binLinks 阶段），先生敲 dsh 只看到裸 ENOENT。包装器是当时的 PATH 兜底，
# 必须能零成本自愈或给出准确修复路径，且绝不在此跑 npm 重装。
#
# 全部在 mktemp 目录里跑，绝不碰真实 /opt/homebrew。
set -uo pipefail

WRAP="${1:-$HOME/.files/dsh/bin/lib/dsh-keywrap.sh}"
TMP=$(mktemp -d /tmp/dsh-cli-heal.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { echo "  ✅ $1"; PASS=$((PASS+1)); }
bad() { echo "  ❌ $1"; FAIL=$((FAIL+1)); }
chk() { if [[ "$3" == *"$2"* ]]; then ok "$1"; else bad "$1（期望含：$2）"; echo "  实际：$3"; fi; }

stub_target() { # stub_target <path> <tag>
    mkdir -p "$(dirname "$1")"
    printf '#!/bin/sh\necho "%s:$*"\n' "$2" > "$1"
    chmod 755 "$1"
}

echo "== A 二进制本来就好 ⇒ 直接 exec，不碰包目录 =="
R="$TMP/a"; stub_target "$R/bin/dsh" "STUB-OK"
out=$(DEEPSEEK_API_KEY=x DSH_REAL_BIN="$R/bin/dsh" DSH_PKG_ROOT="$R/pkg" \
      /bin/bash "$WRAP" web 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "退出码 0" || bad "退出码 $rc"
chk "exec 到真实入口并透传参数" "STUB-OK:web" "$out"

echo "== B 半装态（软链被摘、包内入口完好）⇒ 重建软链后 exec =="
R="$TMP/b"; stub_target "$R/pkg/lib/bin.js" "STUB-HEALED"
out=$(DEEPSEEK_API_KEY=x DSH_REAL_BIN="$R/bin/dsh" DSH_PKG_ROOT="$R/pkg" \
      /bin/bash "$WRAP" --version 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "退出码 0" || bad "退出码 $rc"
chk "自愈后正常执行" "STUB-HEALED:--version" "$out"
[[ -x "$R/bin/dsh" ]] && ok "软链已重建且可执行" || bad "软链未重建"
[[ "$(readlink "$R/bin/dsh")" == "$R/pkg/lib/bin.js" ]] && ok "软链指向包内入口" || bad "软链指向不对"

echo "== C 入口丢了执行位 ⇒ 补 755 并自愈 =="
R="$TMP/c"; stub_target "$R/pkg/lib/bin.js" "STUB-755"; chmod 644 "$R/pkg/lib/bin.js"
out=$(DEEPSEEK_API_KEY=x DSH_REAL_BIN="$R/bin/dsh" DSH_PKG_ROOT="$R/pkg" \
      /bin/bash "$WRAP" web 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "退出码 0" || bad "退出码 $rc"
chk "补上执行位后正常" "STUB-755:web" "$out"
[[ -x "$R/pkg/lib/bin.js" ]] && ok "入口已补 755" || bad "入口仍不可执行"

echo "== D 包体残缺 ⇒ exit 78 + 准确的修复指导（不许裸 ENOENT、不许静默装包） =="
R="$TMP/d"; mkdir -p "$R"
out=$(DEEPSEEK_API_KEY=x DSH_REAL_BIN="$R/bin/dsh" DSH_PKG_ROOT="$R/nope" \
      /bin/bash "$WRAP" web 2>&1); rc=$?
[[ $rc -eq 78 ]] && ok "退出码 78" || bad "退出码 ${rc}（应为 78）"
chk "给出 npm 修复命令" "npm install -g @deepseek-ai/dsh" "$out"
chk "给出 dp-start 兜底" "dp-start" "$out"
chk "点明 cask 不含 CLI" "brew reinstall deepseek-harness 修不了" "$out"
[[ "$out" != *"No such file or directory"* ]] && ok "不再出现裸 ENOENT" || bad "仍有裸 ENOENT"
[[ -e "$R/bin/dsh" ]] && bad "残缺包却建了软链" || ok "未在残缺包上建软链"
[[ -d "$R/nope" ]] && bad "擅自创建了包目录" || ok "未改动包目录"

echo
echo "结果：$PASS 通过 / $FAIL 失败"
[[ $FAIL -eq 0 ]] || exit 1
echo "✅ keywrap 自愈行为符合设计：能零成本自愈就自愈，修不了就给出准确路径（78）"
