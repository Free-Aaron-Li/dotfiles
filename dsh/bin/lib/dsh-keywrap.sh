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
set -u

REAL_DSH=/opt/homebrew/bin/dsh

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
