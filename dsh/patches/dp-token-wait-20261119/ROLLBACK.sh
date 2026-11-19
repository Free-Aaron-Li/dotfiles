#!/bin/bash
# ROLLBACK.sh — 回滚 dp-token 竞态修复（2026-11-19）
# 把 login-url / dp-open / .zshrc 还原到改动前快照，并删除本次新增的回归测试。
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd -P)"
B="$HERE/before"

restore() { # restore <snap> <target>
    if [ -f "$1" ]; then
        cp -p "$1" "$2" && echo "↩️  还原 $2"
    else
        echo "⚠️  缺少快照 $1 —— 跳过 $2" >&2
    fi
}

[ -d "$B" ] || { echo "❌ 找不到快照目录 $B" >&2; exit 1; }

restore "$B/dsh-web-login-url.sh" "$HOME/.files/dsh/bin/dsh-web-login-url.sh"
restore "$B/dp-open.sh"           "$HOME/.files/dsh/bin/dp-open.sh"
restore "$B/zshrc"                "$HOME/.zshrc"

if [ -f "$HOME/.files/dsh/tests/dp-token-wait-test.sh" ]; then
    rm -f "$HOME/.files/dsh/tests/dp-token-wait-test.sh" && echo "🗑️  删除回归测试 dp-token-wait-test.sh"
fi

/bin/bash -n "$HOME/.files/dsh/bin/dsh-web-login-url.sh" && echo "✅ login-url 语法正常"
/bin/bash -n "$HOME/.files/dsh/bin/dp-open.sh"           && echo "✅ dp-open 语法正常"
zsh -n "$HOME/.zshrc"                                    && echo "✅ .zshrc 语法正常"
echo ""
echo "回滚完成。opened shell 里的旧函数仍驻留 ⇒ 重新开一个终端或执行 source ~/.zshrc 才生效。"
