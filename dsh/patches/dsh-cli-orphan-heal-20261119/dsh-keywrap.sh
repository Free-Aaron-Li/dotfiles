#!/bin/bash
# dsh 启动包装器（2026-10-23）
#
# 为什么存在：headless profile 里 llm-deepseek 拿不到凭据存储中的值
# （`ctx.get("credentials")` 那条路径在 headless 组合下解不出 DEEPSEEK_API_KEY，
# 证据：`dsh --profile headless 'Reply ...'` → MISSING_CREDENTIAL: llm-deepseek:
# no API key for provider route "deepseek-official"；手动 export 同名环境变量后同一
# 命令立刻返回 OK）。而 memsearch 的逐轮记忆摘要就是用 `dsh --profile headless`
# 子进程跑的（@zilliz/memsearch-dsh/index.js:summarizeHeadless，env 继承自宿主），
# 所以 10-21/10-22 的记忆摘要整批失败。
#
# 做法：从 DSH 凭据库 ~/.dsh/.credentials.yaml（600，§5 允许的存放处，且 Web 的
# Models 页写的就是它）读取当前值，注入环境变量后 exec 真正的 dsh。
# 值只经过环境变量：不打印、不进 argv（ps 不可见）、不落盘、不写日志。
# 已存在 DEEPSEEK_API_KEY 时一律尊重原值。轮换密钥后无需改本脚本。
#
# 2026-11-19 追加「命令行入口自愈」：/opt/homebrew/bin/dsh 丢失时本脚本就是 PATH 上的兜底
#   （homebrew 那个不在，shell 才落到 ~/.local/bin/dsh）。11-02 / 11-19 两次事故里，npm 全局
#   升级被 dp-stop 的 SIGTERM 打断，只完成「摘掉 bin 软链」这一步（npm reify binLinks），
#   先生敲 dsh 只看到裸 `No such file or directory`，误以为必须重装。这里做零成本自愈：
#   包内入口还在就重建软链；真没了就打印准确的修复路径。绝不在此跑 npm 重装（会卡几分钟）。
set -u

REAL_DSH="${DSH_REAL_BIN:-/opt/homebrew/bin/dsh}"
PKG_ROOT="${DSH_PKG_ROOT:-/opt/homebrew/lib/node_modules/@deepseek-ai/dsh}"

if [ ! -x "$REAL_DSH" ] && [ -f "$PKG_ROOT/lib/bin.js" ]; then
  [ -x "$PKG_ROOT/lib/bin.js" ] || chmod 755 "$PKG_ROOT/lib/bin.js" 2>/dev/null
  mkdir -p "$(dirname "$REAL_DSH")" 2>/dev/null
  ln -sfn "$PKG_ROOT/lib/bin.js" "$REAL_DSH" 2>/dev/null
fi

if [ ! -x "$REAL_DSH" ]; then
  cat >&2 <<'MSG'
dsh: 命令行未就绪（/opt/homebrew/bin/dsh 缺失或不可执行）

  常见原因：npm 全局升级被中断（例如升级途中执行 dp-stop），npm 摘掉 bin 软链后没接回。
  修复（任选其一，约 3 到 5 分钟）：
    npm install -g @deepseek-ai/dsh
    dp-start        # launchd 启动前的 preflight 会先自检、自愈、按版本重装
  说明：brew 的 deepseek-harness 只是桌面 App，不含 dsh 命令，
        brew reinstall deepseek-harness 修不了这个。
MSG
  exit 78
fi

if [ -z "${DEEPSEEK_API_KEY:-}" ] && [ -r "$HOME/.dsh/.credentials.yaml" ]; then
  _key="$(python3 - <<'PY'
import os, re, sys
path = os.path.expanduser('~/.dsh/.credentials.yaml')
try:
    text = open(path, encoding='utf-8').read()
except OSError:
    sys.exit(0)
m = re.search(r'^\s*DEEPSEEK_API_KEY:\s*(\S+)\s*$', text, re.M)
if m:
    sys.stdout.write(m.group(1))
PY
)"
  if [ -n "${_key:-}" ]; then
    export DEEPSEEK_API_KEY="$_key"
  fi
  unset _key
fi

exec "$REAL_DSH" "$@"
