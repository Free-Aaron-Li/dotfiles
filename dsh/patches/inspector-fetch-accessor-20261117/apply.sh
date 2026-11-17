#!/bin/bash
# 重施 / 回滚 inspector fetch accessor 补丁（见同目录 README.md）。
# 用法：apply.sh [--force] [--rollback]
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PKG_ROOT="/opt/homebrew/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai/dsh-experimental-inspector"
LIB="${PKG_ROOT}/lib/index.js"
EXPECT_VERSION="0.2.2-rc.1"
PATCHED="${HERE}/index.js.patched-${EXPECT_VERSION}"

die() { echo "✗ $*" >&2; exit 1; }

[ -f "${LIB}" ] || die "找不到 ${LIB}"
[ -f "${PATCHED}" ] || die "找不到补丁文件 ${PATCHED}"

MODE="apply"
FORCE=0
for arg in "$@"; do
  case "${arg}" in
    --rollback) MODE="rollback" ;;
    --force) FORCE=1 ;;
    *) die "未知参数 ${arg}" ;;
  esac
done

if [ "${MODE}" = "rollback" ]; then
  BAK="$(ls -1t "${PKG_ROOT}"/lib/index.js.bak-* 2>/dev/null | head -1 || true)"
  [ -n "${BAK}" ] || die "没有可用的备份（index.js.bak-*）；可用重装宿主包恢复上游"
  cp -p "${BAK}" "${LIB}"
  echo "✓ 已回滚：${BAK} → ${LIB}"
  echo "  重启宿主后生效：bash ~/.files/dsh/bin/dsh-web-restart.sh \"回滚 inspector fetch accessor 补丁\""
  exit 0
fi

CUR_VERSION="$(node -e "process.stdout.write(require('${PKG_ROOT}/package.json').version)")"
if [ "${CUR_VERSION}" != "${EXPECT_VERSION}" ]; then
  if [ "${FORCE}" != "1" ]; then
    die "版本不符（当前 ${CUR_VERSION}，补丁针对 ${EXPECT_VERSION}）。整文件复制只对同版本成立；确认要强行套用请加 --force"
  fi
  echo "⚠ 版本不符（当前 ${CUR_VERSION}），--force 强行套用"
fi

if grep -q "isAccessor" "${LIB}"; then
  echo "✓ 已是补丁版（含 isAccessor 分支），无需重施"
  exit 0
fi

STAMP="$(date +%Y%m%d-%H%M%S)"
cp -p "${LIB}" "${PKG_ROOT}/lib/index.js.bak-${STAMP}"
cp "${PATCHED}" "${LIB}"
echo "✓ 已重施补丁（原文件备份为 index.js.bak-${STAMP}）"
echo "  重启宿主后生效：bash ~/.files/dsh/bin/dsh-web-restart.sh \"重施 inspector fetch accessor 补丁\""
