#!/bin/bash
# =============================================================================
# ~/.files/dsh/tests/cred-keys-sync-python-pin-test.sh — 解释器固定回归（离线）
#
# 背景（2026-11-22）：launchd 作业 PATH 只有 /usr/bin:/bin:/usr/sbin:/sbin，
# python3 落到 /usr/bin/python3(3.9)：无 tomllib ⇒ keys-volume-fields.py 的退化
# TOML 解析把嵌套键输出成点号名（network_identity.network_secret），与钥匙串里的
# 扁平字段（network_secret）错位，每日巡检误报「5 项不一致」。
# 修法：cred-keys-volume-sync.sh 固定带 tomllib 的解释器（CRED_VOL_PYTHON 可覆盖），
# 所有 python3 调用与字段解析器都经该解释器。
#
# 断言（纯静态 + bash -n，不碰钥匙串、不联网）：
#   1 存在解释器挑选块（import tomllib）
#   2 不再有裸 `python3 - "$MANIFEST"` 调用
#   3 字段解析器不再被直接执行（必须 `"$PY" "$FIELDS_PY"`）
#   4 脚本语法通过 bash -n
# =============================================================================
set -uo pipefail
TEST_DIR=$(cd -- "$(dirname -- "$0")" && pwd) || exit 1
S="$TEST_DIR/../bin/cred-keys-volume-sync.sh"
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; }

[ -f "$S" ] || { printf 'FAIL  找不到被测脚本 %s\n' "$S"; exit 1; }

grep -q 'CRED_VOL_PYTHON' "$S" && grep -q "import tomllib" "$S" \
  && pass "解释器挑选块存在（tomllib）" || fail "缺少带 tomllib 的解释器挑选块"

if grep -nE '^[[:space:]]*python3 - "\$MANIFEST"' "$S" >/dev/null; then
  fail "仍有裸 python3 - \"\$MANIFEST\" 调用"
else
  pass "无裸 python3 调用（全部经 \"\$PY\"）"
fi

if grep -nE '^[[:space:]]*"\$FIELDS_PY" "\$' "$S" >/dev/null; then
  fail "字段解析器仍被直接执行（未固定解释器）"
else
  pass "字段解析器经固定解释器执行"
fi

bash -n "$S" 2>/dev/null && pass "bash -n 语法通过" || fail "bash -n 语法失败"

printf '结果：通过 %d / 失败 %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
