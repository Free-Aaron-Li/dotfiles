#!/bin/bash
# 重新生成全部 .new（patch.py 从 .orig 逐字锚点替换 → harden.py 全角加固，幂等）
set -euo pipefail
cd "$(dirname "$0")"
python3 patch.py
python3 harden.py
echo "--- 语法检查 ---"
bash -n dsh-web.sh.new && echo "dsh-web.sh OK"
bash -n dsh-web-guard.sh.new && echo "guard OK"
bash -n dsh-web-preflight.sh && echo "preflight OK"
bash -n dsh-web-preflight-test.sh && echo "preflight-test OK"
bash -n dp-offline-test.sh.new && echo "dp-offline-test OK"
zsh -n zshrc.new && echo "zshrc OK"
