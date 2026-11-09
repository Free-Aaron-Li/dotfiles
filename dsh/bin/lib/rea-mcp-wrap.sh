#!/bin/bash
# REA MCP 启动器（stdio）—— 供 DSH 的 @deepseek-ai/dsh-mcp-client 调用。
# 版本钉住，避免宿主启动时解析到未预期的新版本。
set -uo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
NODE_BIN=/opt/homebrew/bin/node
NPX_BIN=/opt/homebrew/bin/npx
VER="${REA_VERSION:-6.5.0}"
# --- 原生分析引擎环境（REA 只认环境变量，不跑 `rea setup`）---
# JDK 21：Homebrew keg-only 公式，不经 /Library/Java 注册（系统级 java_home 仍不认，但 Ghidra 只读 JAVA_HOME）。
export JAVA_HOME="${REA_JAVA_HOME:-/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home}"
# Ghidra：REA 通过 $GHIDRA_INSTALL_DIR/support/analyzeHeadless 调用；目录缺失时不导出，避免误导探测。
GHIDRA_DIR="${REA_GHIDRA_DIR:-/Applications/ghidra_12.1.4_PUBLIC}"
[ -x "$GHIDRA_DIR/support/analyzeHeadless" ] && export GHIDRA_INSTALL_DIR="$GHIDRA_DIR"
# 优先使用 npx 缓存里已安装的同版本（离线可用）；版本不符或缺失再回落到 npx 拉取。
CACHED=$(for d in "$HOME"/.npm/_npx/*/node_modules/rea-agents; do
  [ -f "$d/scripts/rea.mjs" ] || continue
  v=$("$NODE_BIN" -p "require('$d/package.json').version" 2>/dev/null)
  if [ "$v" = "$VER" ]; then echo "$d/scripts/rea.mjs"; break; fi
done)
if [ -n "${CACHED:-}" ] && [ -f "$CACHED" ]; then exec "$NODE_BIN" "$CACHED" mcp; fi
exec "$NPX_BIN" -y "rea-agents@$VER" mcp
