#!/bin/bash
# dsh-web-preflight.sh —— 启动前「dsh 二进制可用性」自检与自愈（2026-11-03 先生令补缺陷）
#
# 事故（2026-11-02）：com.user.dsh-web 的包装脚本在 auto_upgrade 里跑
#   `npm install -g @deepseek-ai/dsh@0.2.1-rc.5`，npm 被 SIGTERM 打断（15:21 起、15:26 的 dp-stop），
#   半装态把 /opt/homebrew/bin/dsh 软链摘掉了。之后三次 launchd 拉起
#   （15:26:09 / 15:34:37 / 15:35:37）全部死在
#   `line 93: /opt/homebrew/bin/dsh: No such file or directory`：
#   既不写失败标记、也不发告警 ⇒ `dp-start` 表现为「点了没反应」，先生只能手工 `dsh web`。
#
# 语义（退出码）：
#   0  = dsh 可用（本来就好，或已自愈成功）
#   78 = 不可用（EX_CONFIG；调用方必须放弃启动并以非 0 退出，让 launchd 记失败 + 播报）
#
# 自愈顺序：
#   ① 包内入口 lib/bin.js 在  ⇒ 重建 bin 软链（最快，正是 npm 半装的破坏面，不联网）
#   ② 入口在但不可执行        ⇒ 补 755
#   ③ 包体残缺 / 软链重建失败 ⇒ 按 package.json 的版本重装（版本未知才用 latest）
#   ④ 全不成                  ⇒ 78
#
# 环境变量（供离线自测注入，生产不需要设）：
#   DSH_WEB_BIN        缺省 /opt/homebrew/bin/dsh
#   DSH_WEB_PKG_ROOT   缺省 /opt/homebrew/lib/node_modules/@deepseek-ai/dsh
#   DSH_WEB_NPM        缺省 /opt/homebrew/bin/npm
#   DSH_WEB_NPM_CACHE  缺省 $HOME/.npm-upgrade-cache
set -uo pipefail

BIN="${DSH_WEB_BIN:-/opt/homebrew/bin/dsh}"
PKG="${DSH_WEB_PKG_ROOT:-/opt/homebrew/lib/node_modules/@deepseek-ai/dsh}"
NPM="${DSH_WEB_NPM:-/opt/homebrew/bin/npm}"
CACHE="${DSH_WEB_NPM_CACHE:-$HOME/.npm-upgrade-cache}"
TARGET="$PKG/lib/bin.js"

say() { echo "[preflight] $*"; }

# 判定「可执行」的严格口径：$BIN 存在、可执行，且解引用后确实是个文件（排除断链）
strict_ok() { [ -x "$BIN" ] || return 1; local real; real=$(readlink -f "$BIN" 2>/dev/null || echo "$BIN"); [ -f "$real" ] && [ -s "$real" ]; }

if strict_ok; then say "OK dsh 可执行：$BIN → $(readlink -f "$BIN" 2>/dev/null)"; exit 0; fi

say "WARN $BIN 缺失、断链或不可执行（典型原因：npm 全局升级被中断，bin 软链被摘掉）→ 开始自愈"

# ① 包内入口还在：直接重建软链（不联网、不动包体）
if [ -f "$TARGET" ]; then
    [ -x "$TARGET" ] || { chmod 755 "$TARGET" 2>/dev/null && say "HEAL 补上入口执行位：$TARGET"; }
    mkdir -p "$(dirname "$BIN")" 2>/dev/null
    ln -sfn "$TARGET" "$BIN" 2>/dev/null
    if strict_ok; then say "HEAL 已按包内入口重建软链：$BIN → $TARGET"; exit 0; fi
    say "WARN 重建软链后仍不可用（${BIN}）"
else
    say "WARN 包内入口不存在：${TARGET}（包体残缺）"
fi

# ③ 用 npm 按已登记版本重装（不猜版本：优先 package.json 里的 version）
VER=""
if [ -r "$PKG/package.json" ]; then
    VER=$(python3 -c 'import json,sys;print((json.load(open(sys.argv[1])) or {}).get("version","") or "")' "$PKG/package.json" 2>/dev/null)
fi
if [ -x "$NPM" ]; then
    mkdir -p "$CACHE" 2>/dev/null
    say "尝试重装：npm install -g @deepseek-ai/dsh@${VER:-latest}"
    if "$NPM" install -g "@deepseek-ai/dsh@${VER:-latest}" --cache "$CACHE"; then
        if strict_ok; then say "HEAL 重装成功（${VER:-latest}）：$BIN"; exit 0; fi
        say "WARN 重装返回 0，但 $BIN 仍不可用（软链没接回来）"
    else
        say "WARN npm 重装失败"
    fi
else
    say "WARN 找不到 npm：$NPM"
fi

say "FATAL dsh 二进制不可用，且自愈失败 ⇒ 调用方应放弃本次启动并以非 0 退出"
exit 78
