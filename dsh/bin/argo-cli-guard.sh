#!/bin/bash
# argo-cli-guard.sh — 守护 argo-dsh 工作台依赖的 argo CLI（2026-11-19 立）
#
# 背景：@taxueseek/argo-dsh 2.16.0 的 dsh/workbench.js:20 用
#   join(HERE,'..','..','..','bin','argo')
# 定位 CLI，在 npm/pnpm 安装形态下解析成 <profile>/node_modules/bin/argo
# （该目录不存在）⇒ 工作台搜索页报「检索出错：spawn … ENOENT」。
# 先生 2026-11-19 裁定方案 A：CLI 实体放 ~/.local/lib/argo-cli，
# 在 ~/.local/bin/argo 与 <profile>/node_modules/bin/argo 各建一个符号链接。
# 插件升级可能抹掉后者，故用本脚本巡查 + 重建。
#
# 用法：
#   argo-cli-guard.sh            # 同 --check
#   argo-cli-guard.sh --check    # 只报告；异常 exit 1
#   argo-cli-guard.sh --repair   # 重建缺失/错误的链接（不下载、不升级）
#   argo-cli-guard.sh --repair --quiet

set -uo pipefail

CLI_DIR="${ARGO_CLI_DIR:-$HOME/.local/lib/argo-cli}"
CLI_BIN="$CLI_DIR/bin/argo"
LINK_LOCAL="$HOME/.local/bin/argo"
PROFILE="${ARGO_GUARD_PROFILE:-web}"
NMBIN="$HOME/.dsh/profiles/$PROFILE/node_modules/bin"
LINK_NM="$NMBIN/argo"
PLUGIN_PKG="$HOME/.dsh/profiles/$PROFILE/node_modules/@taxueseek/argo-dsh/package.json"
NOTIFY="$HOME/.files/dsh/bin/lib/notify.sh"

mode=check
quiet=0
for a in "$@"; do
    case "$a" in
        --check) mode=check ;;
        --repair) mode=repair ;;
        --quiet) quiet=1 ;;
        -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
        *) echo "未知参数：$a" >&2; exit 64 ;;
    esac
done

_notify() {
    # 统一出口：ARGO_GUARD_NO_NOTIFY=1 时静默（回归测试用）
    [ "${ARGO_GUARD_NO_NOTIFY:-0}" = 1 ] && return 0
    [ -x "$NOTIFY" ] || return 0
    bash "$NOTIFY" "$@" >/dev/null 2>&1 || true
}

problems=()
fixed=()

link_ok() {
    # $1 = 链接路径；真实解析到 CLI 且不是坏链
    [ -L "$1" ] || return 1
    [ "$(readlink "$1")" = "$CLI_BIN" ] || return 1
    [ -x "$1" ] || return 1
    return 0
}

# 1) CLI 实体
if [ ! -x "$CLI_BIN" ]; then
    echo "FATAL 实体缺失：${CLI_BIN}（需重装：见 ${CLI_DIR}/INSTALLED-FROM.txt）" >&2
    _notify alert "Argo CLI 实体丢失" "工作台搜索页会报 spawn ENOENT" --component argo-cli --persona anna --cause "$CLI_DIR/bin/argo 不可执行" --advice "按 $CLI_DIR/INSTALLED-FROM.txt 重新落地 CLI 副本" >/dev/null 2>&1
    exit 2
fi

# 2) 两处链接
for pair in "local:$LINK_LOCAL" "node_modules:$LINK_NM"; do
    label=${pair%%:*}
    path=${pair#*:}
    if link_ok "$path"; then
        continue
    fi
    if [ "$mode" = repair ]; then
        mkdir -p "$(dirname "$path")"
        ln -sfn "$CLI_BIN" "$path" && fixed+=("$label")
    else
        problems+=("$label")
    fi
done

# 3) 实跑一次 --version（链接对了但解释器坏了也能查出来）
version=""
if [ -x "$CLI_BIN" ]; then
    version=$("$CLI_BIN" --version 2>/dev/null | head -1 | awk '{print $2}')
fi
[ -z "$version" ] && problems+=("run")

# 4) 与插件版本对照（CLI 与插件同属一个 release，不一致就提示）
plugin_version=""
if [ -f "$PLUGIN_PKG" ] && command -v node >/dev/null 2>&1; then
    plugin_version=$(node -p "require('$PLUGIN_PKG').version" 2>/dev/null)
fi

if [ ${#fixed[@]} -gt 0 ]; then
    [ "$quiet" -eq 0 ] && echo "REPAIRED ${fixed[*]}"
    _notify warn "Argo CLI 链接已重建（${fixed[*]}）" "argo-dsh 工作台依赖的 argo 链接曾被抹掉，现已恢复" --component argo-cli --persona anna --cause "插件升级/清理删掉了 node_modules/bin/argo 或 ~/.local/bin/argo" --advice "无需处理；若反复出现请查插件安装是否走 npm 包形态" >/dev/null 2>&1
fi

if [ ${#problems[@]} -gt 0 ]; then
    echo "BROKEN ${problems[*]} (cli=$CLI_BIN)"
    exit 1
fi

msg="ok version=${version:-?} profile=$PROFILE"
if [ -n "$plugin_version" ] && [ -n "$version" ] && [ "$plugin_version" != "$version" ]; then
    msg="$msg WARN 插件版本 ${plugin_version} ≠ CLI 版本 ${version}（建议按插件版本重装 CLI 副本）"
fi
[ "$quiet" -eq 0 ] && echo "$msg"
exit 0
