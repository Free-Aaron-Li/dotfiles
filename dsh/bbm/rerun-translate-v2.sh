#!/bin/bash
# 双语翻译 v2（先生 2026-10-12 m01092：按建议形式 · 不扰原文结构 · 短行汇总再译）
# 相对 v1 的三处改动：
#   1) --exclude-translate-tags "code,pre,sup"  ⇒ 代码块不再被译、不再被复制
#   2) --translation_style 'color:#6e6e6e; font-style: italic;' ⇒ 译文带样式属性（灰色斜体，同时充当后处理标记）
#   3) --prompt 用 v2 提示词（写死「注释/代码一律不译」「行数结构严格对齐」）
# 凭据只经 CRED_VALUE 进入子进程；跑完立刻落一份带时间戳备份。
# 用法：rerun-translate-v2.sh [full|test]
set -uo pipefail
MODE="${1:-full}"
export SRC="${SRC:-$HOME/Downloads/C++ Core Guidelines.epub}"
export PROMPT="${PROMPT:-$HOME/.files/dsh/bbm/cpp-guidelines-prompt-v2.txt}"
LOG="${LOG:-$HOME/.dsh/logs/bbm-cpp-guidelines-v2.log}"
OUT="${SRC%.epub}_bilingual.epub"
MODE_FLAGS=""
[ "$MODE" = "test" ] && MODE_FLAGS="--test --test_num 12"

: >"$LOG"
{
  echo "[$(date '+%F %T')] mode=$MODE src=$SRC size=$(stat -f%z "$SRC") sha=$(shasum -a 256 "$SRC" | cut -c1-16)"
  echo "[$(date '+%F %T')] prompt=$PROMPT"
} >>"$LOG"

INNER='export BBM_API_KEY="$CRED_VALUE"; exec "$HOME/.local/bin/bbook_maker" \
  --book_name "$SRC" --api_base https://api.deepseek.com/v1 --model deepseek-chat \
  --language "Simplified Chinese" --prompt "$PROMPT" --use_context \
  --exclude-translate-tags "code,pre,sup" \
  --translation_style "color: #6e6e6e; font-style: italic;" '"$MODE_FLAGS"

bash "$HOME/.files/dsh/bin/cred-keychain.sh" run 'keys/dsh/dsh-credentials.yaml#DEEPSEEK_API_KEY' -- \
  /bin/bash -c "$INNER" >>"$LOG" 2>&1
rc=$?
echo "[$(date '+%F %T')] bbm rc=$rc" >>"$LOG"
if [ -f "$OUT" ]; then
  echo "[$(date '+%F %T')] OK out=$OUT size=$(stat -f%z "$OUT") sha=$(shasum -a 256 "$OUT" | cut -c1-16)" >>"$LOG"
  if [ "$MODE" = "full" ]; then
    STAMP=$(date +%Y%m%d-%H%M); BAK="${SRC%.epub}_bilingual.$STAMP.epub"
    cp -p "$OUT" "$BAK"; echo "[$(date '+%F %T')] backup=$(basename "$BAK")" >>"$LOG"
  fi
else
  echo "[$(date '+%F %T')] MISSING output" >>"$LOG"
fi
tail -6 "$LOG"
