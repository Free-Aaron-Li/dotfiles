#!/usr/bin/env bash
# dsh-web-preflight.sh 离线回归（2026-11-03）：全部在 mktemp 目录里跑，绝不碰真实 /opt/homebrew。
# 只验证「自检 / 自愈 / 明确失败」三种结局，不改任何系统文件。
set -uo pipefail

PREFLIGHT="${1:-/Users/lijc/env/harness/.dshfix/dsh-web-preflight.sh}"
TMP=$(mktemp -d /tmp/dsh-preflight.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { echo "  ✅ $1"; PASS=$((PASS+1)); }
bad() { echo "  ❌ $1"; FAIL=$((FAIL+1)); }
chk() { if [[ "$3" == *"$2"* ]]; then ok "$1"; else bad "$1（期望含：$2）"; echo "  实际：$3"; fi; }

mk_pkg() { # mk_pkg <pkgroot> <mode>
    mkdir -p "$1/lib"; printf '#!/usr/bin/env node\n' > "$1/lib/bin.js"
    chmod "$2" "$1/lib/bin.js"
    printf '{"name":"@deepseek-ai/dsh","version":"0.2.1-rc.5"}\n' > "$1/package.json"
}

echo "== A 真实环境：dsh 本来就好 ⇒ exit 0 且不改任何东西 =="
before=$(ls -l /opt/homebrew/bin/dsh 2>/dev/null)
out=$(/bin/bash "$PREFLIGHT" 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "退出码 0" || bad "退出码 $rc"
chk "报告 OK" "OK dsh 可执行" "$out"
[[ "$before" == "$(ls -l /opt/homebrew/bin/dsh 2>/dev/null)" ]] && ok "软链未被改动" || bad "软链被改动"

echo "== B 半装态①：bin 软链被摘掉、包内入口完好 ⇒ 重建软链（不联网） =="
R="$TMP/b"; mk_pkg "$R/pkg" 755
out=$(DSH_WEB_BIN="$R/bin/dsh" DSH_WEB_PKG_ROOT="$R/pkg" DSH_WEB_NPM=/nonexistent/npm /bin/bash "$PREFLIGHT" 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "退出码 0" || bad "退出码 $rc"
chk "报告 HEAL 重建软链" "HEAL 已按包内入口重建软链" "$out"
[[ -x "$R/bin/dsh" ]] && ok "软链可用" || bad "软链仍缺失"

echo "== C 半装态②：入口存在但丢了执行位 ⇒ 补 755 后建链 =="
R="$TMP/c"; mk_pkg "$R/pkg" 644
out=$(DSH_WEB_BIN="$R/bin/dsh" DSH_WEB_PKG_ROOT="$R/pkg" DSH_WEB_NPM=/nonexistent/npm /bin/bash "$PREFLIGHT" 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "退出码 0" || bad "退出码 $rc"
chk "报告补执行位" "HEAL 补上入口执行位" "$out"
[[ -x "$R/bin/dsh" ]] && ok "软链可用" || bad "软链仍缺失"

echo "== D 包体残缺 + npm 重装失败 ⇒ exit 78（明确失败，不许静默） =="
R="$TMP/d"; mkdir -p "$R"
printf '#!/bin/sh\necho "npm error signal SIGTERM" >&2\nexit 1\n' > "$R/npm-stub"; chmod +x "$R/npm-stub"
out=$(DSH_WEB_BIN="$R/bin/dsh" DSH_WEB_PKG_ROOT="$R/nope" DSH_WEB_NPM="$R/npm-stub" DSH_WEB_NPM_CACHE="$R/cache" /bin/bash "$PREFLIGHT" 2>&1); rc=$?
[[ $rc -eq 78 ]] && ok "退出码 78" || bad "退出码 ${rc}（应为 78）"
chk "报告 FATAL" "FATAL dsh 二进制不可用" "$out"
chk "记录了 npm 失败" "npm 重装失败" "$out"

echo "== E 包体残缺 + npm 重装成功 ⇒ exit 0 =="
R="$TMP/e"; mkdir -p "$R"
cat > "$R/npm-stub" <<'STUB'
#!/bin/sh
mkdir -p "$DSH_WEB_PKG_ROOT/lib"; printf '#!/usr/bin/env node\n' > "$DSH_WEB_PKG_ROOT/lib/bin.js"
chmod 755 "$DSH_WEB_PKG_ROOT/lib/bin.js"
mkdir -p "$(dirname "$DSH_WEB_BIN")"; ln -sfn "$DSH_WEB_PKG_ROOT/lib/bin.js" "$DSH_WEB_BIN"
exit 0
STUB
chmod +x "$R/npm-stub"
out=$(DSH_WEB_BIN="$R/bin/dsh" DSH_WEB_PKG_ROOT="$R/pkg" DSH_WEB_NPM="$R/npm-stub" DSH_WEB_NPM_CACHE="$R/cache" /bin/bash "$PREFLIGHT" 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "退出码 0" || bad "退出码 $rc"
chk "报告重装成功" "HEAL 重装成功" "$out"

echo "== F 既无入口也无 npm ⇒ exit 78 且提示找不到 npm =="
R="$TMP/f"; mkdir -p "$R"
out=$(DSH_WEB_BIN="$R/bin/dsh" DSH_WEB_PKG_ROOT="$R/nope" DSH_WEB_NPM="$R/no-such-npm" /bin/bash "$PREFLIGHT" 2>&1); rc=$?
[[ $rc -eq 78 ]] && ok "退出码 78" || bad "退出码 ${rc}（应为 78）"
chk "提示找不到 npm" "找不到 npm" "$out"

echo
echo "结果：$PASS 通过 / $FAIL 失败"
[[ $FAIL -eq 0 ]] || exit 1
echo "✅ preflight 行为符合设计：能自愈、不自愈就明确失败（78）"
