#!/bin/bash
# 重跑《C++ Core Guidelines》双语翻译（来源：先生放回的源 epub）
# 凭据只经 CRED_VALUE 环境变量进入子进程；输出完成后立即落一份带时间戳的备份副本
set -uo pipefail
SRC="$HOME/Downloads/C++ Core Guidelines.epub"
OUT="$HOME/Downloads/C++ Core Guidelines_bilingual.epub"
LOG="$HOME/.dsh/logs/bbm-cpp-guidelines-rerun.log"
cd "$HOME/Downloads" || exit 1
: >"$LOG"
echo "[$(date '+%F %T')] start  src=$(stat -f%z "$SRC") bytes  sha=$(shasum -a 256 "$SRC" | cut -c1-16)" >>"$LOG"
bash "$HOME/.files/dsh/bin/cred-keychain.sh" run 'keys/dsh/dsh-credentials.yaml#DEEPSEEK_API_KEY' -- \
  /bin/bash -c 'export BBM_API_KEY="$CRED_VALUE"; exec "$HOME/.local/bin/bbook_maker" \
    --book_name "$HOME/Downloads/C++ Core Guidelines.epub" \
    --api_base https://api.deepseek.com/v1 --model deepseek-chat \
    --language "Simplified Chinese" \
    --prompt "$HOME/.files/dsh/bbm/cpp-guidelines-prompt.txt" \
    --use_context' >>"$LOG" 2>&1
rc=$?
echo "[$(date '+%F %T')] bbm rc=$rc" >>"$LOG"
if [ -f "$OUT" ]; then
  STAMP=$(date +%Y%m%d-%H%M)
  BAK="$HOME/Downloads/C++ Core Guidelines_bilingual.$STAMP.epub"
  cp -p "$OUT" "$BAK"
  echo "[$(date '+%F %T')] OK size=$(stat -f%z "$OUT") sha=$(shasum -a 256 "$OUT" | cut -c1-16) backup=$(basename "$BAK")" >>"$LOG"
else
  echo "[$(date '+%F %T')] MISSING output" >>"$LOG"
fi
tail -4 "$LOG"
