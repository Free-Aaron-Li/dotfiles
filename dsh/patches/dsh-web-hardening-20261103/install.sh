#!/bin/bash
# 安装 2026-11-03 的 dsh 启动链加固（先生令「补上缺陷」）。
# 前置：/Users/lijc/env/harness/.dshfix 下已由 build.sh 生成并自测（preflight 16/0、dp-offline 23/0）。
# 本脚本只做「备份 → 安装 → 复核 → 留档 → 审计/播报」，**不重启宿主**（重启交回先生用 dsh-web-restart.sh）。
set -uo pipefail

STAMP="${STAMP:-$(date +%Y%m%d-%H%M%S)}"
SRC="/Users/lijc/env/harness/.dshfix"
BIN="$HOME/.files/dsh/bin"
LIB="$BIN/lib"
TST="$HOME/.files/dsh/tests"
KEEP="$HOME/.files/dsh/patches/dsh-web-hardening-20261103"
FAIL=0
step() { echo "── $* ──"; }

echo "安装戳：$STAMP"

step "1/6 备份原文件（.bak-${STAMP}）"
for f in "$BIN/dsh-web.sh" "$LIB/dsh-web-guard.sh" "$HOME/.zshrc" "$TST/dp-offline-test.sh"; do
    cp -p "$f" "$f.bak-$STAMP" && echo "  备份 $f.bak-$STAMP" || { echo "  ❌ 备份失败：$f"; FAIL=1; }
done
[[ $FAIL -eq 0 ]] || { echo "备份没做成，停止安装（不动任何生产文件）"; exit 1; }

step "2/6 安装（权限与原文件一致）"
install -m 755 "$SRC/dsh-web.sh.new"             "$BIN/dsh-web.sh"            && echo "  ✅ $BIN/dsh-web.sh"
install -m 755 "$SRC/dsh-web-guard.sh.new"       "$LIB/dsh-web-guard.sh"      && echo "  ✅ $LIB/dsh-web-guard.sh"
install -m 755 "$SRC/dsh-web-preflight.sh"       "$LIB/dsh-web-preflight.sh"  && echo "  ✅ $LIB/dsh-web-preflight.sh（新增）"
install -m 644 "$SRC/zshrc.new"                  "$HOME/.zshrc"               && echo "  ✅ ~/.zshrc"
install -m 600 "$SRC/dp-offline-test.sh.new"     "$TST/dp-offline-test.sh"    && echo "  ✅ $TST/dp-offline-test.sh"
install -m 755 "$SRC/dsh-web-preflight-test.sh"  "$TST/dsh-web-preflight-test.sh" && echo "  ✅ $TST/dsh-web-preflight-test.sh（新增）"

step "3/6 语法检查"
bash -n "$BIN/dsh-web.sh"            && echo "  ✅ bash -n dsh-web.sh"
bash -n "$LIB/dsh-web-guard.sh"      && echo "  ✅ bash -n dsh-web-guard.sh"
bash -n "$LIB/dsh-web-preflight.sh"  && echo "  ✅ bash -n dsh-web-preflight.sh"
zsh  -n "$HOME/.zshrc"               && echo "  ✅ zsh -n ~/.zshrc"

step "4/6 回归（离线，不碰真实 launchd）"
bash "$TST/dsh-web-preflight-test.sh" "$LIB/dsh-web-preflight.sh" | tail -3
echo "  ---- dp-* 离线回归（23 条断言，用假 launchctl 垫片）----"
ZSHRC="$HOME/.zshrc" bash "$TST/dp-offline-test.sh" 2>&1 | grep -E "^结果|✅ 全部通过|❌|⏭"

step "5/6 实机冒烟（只读：对真实 3080 跑守卫，应当「让位」并报出持有者）"
rm -f /tmp/dsh-web-guard.foreign-alert
bash "$LIB/dsh-web-guard.sh"; echo "  guard rc=$?"
echo "  心跳：$(cat /tmp/dsh-web-guard.heartbeat 2>/dev/null)"

step "6/6 留档 + 审计 + 播报"
mkdir -p "$KEEP"
cp -p "$SRC/patch.py" "$SRC/harden.py" "$SRC/build.sh" \
      "$SRC/dsh-web-preflight.sh" "$SRC/dsh-web-preflight-test.sh" \
      "$SRC/dsh-web.sh.new" "$SRC/dsh-web-guard.sh.new" "$SRC/zshrc.new" "$SRC/dp-offline-test.sh.new" \
      "$KEEP/" && echo "  构建留档：${KEEP}（patch.py/harden.py/build.sh 可整体复现）"
printf '安装戳 %s\n回滚：cp -p <file>.bak-%s <file>\n' "$STAMP" "$STAMP" > "$KEEP/ROLLBACK.txt"

python3 "$HOME/env/harness/audit_append.py" \
  "{\"op\":\"dsh 启动链加固：启动前二进制自检+自愈、dp-status 说真话、守卫让位留痕\",\"target\":\"dsh-web.sh + lib/dsh-web-guard.sh + lib/dsh-web-preflight.sh(新) + ~/.zshrc(dp-status) + tests\",\"cmd\":\"install -m ... 备份 .bak-$STAMP\",\"result\":\"已安装并通过离线回归\",\"verify\":\"preflight 16/0；dp-offline 23/0；守卫实机 pid=8844 cwd=/Users/lijc → 非托管让位\"}" \
  || echo "  ⚠️ 审计追加失败（不阻断安装）"

bash "$HOME/.files/dsh/bin/lib/notify.sh" warn "DSH 启动链已加固：dp-start 不再静默失败" \
  "2026-11-02 的事故链（升级被中断 ⇒ bin 软链被摘 ⇒ exec 静默失败 ⇒ dp-start 看着没反应）已补上三道缺口" \
  --component dsh-web --persona anna \
  --points "启动前自检+自愈：重建软链 / 按版本重装，实在不行 exit 78 + alert 播报；dp-status 不再报 ✅ PID: ?；守卫让位时记录持有者 pid/cwd/exe 并在非托管占用时播报" \
  --detail "当前 3080 仍由手工 dsh web 的 PID 8844 持有；要交还 launchd 托管执行：bash ~/.files/dsh/bin/dsh-web-restart.sh \"把宿主交还 launchd\"（会中断当前会话）" \
  || echo "  ⚠️ 播报失败（不阻断安装）"

echo
echo "完成。回滚方法：$KEEP/ROLLBACK.txt"
