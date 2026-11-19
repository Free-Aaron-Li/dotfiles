#!/bin/bash
# install.sh —— 把本目录的修复装回 ~/.files（可重复执行，可先跑 --dry-run）
# 用法：/bin/bash install.sh [--dry-run]
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
FILES="$HOME/.files"
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

install_one() { # src dst mode
    local src="$1" dst="$2" mode="$3"
    echo "→ $dst"
    if [ "$DRY" = 1 ]; then
        echo "   (dry-run) 将写入 $(wc -c < "$src") 字节，chmod $mode"
        return 0
    fi
    mkdir -p "$(dirname "$dst")"
    cp "$src" "$dst"
    chmod "$mode" "$dst"
    /bin/bash -n "$dst"
    echo "   ✓ $(wc -c < "$dst") 字节，语法 OK"
}

install_one "$HERE/dsh-keywrap.sh"        "$FILES/dsh/bin/lib/dsh-keywrap.sh"  700
install_one "$HERE/dsh-web.sh"            "$FILES/dsh/bin/dsh-web.sh"          755
install_one "$HERE/dsh-cli-heal-test.sh"  "$FILES/dsh/tests/dsh-cli-heal-test.sh" 700
echo "完成。回滚见 ROLLBACK.txt。"
