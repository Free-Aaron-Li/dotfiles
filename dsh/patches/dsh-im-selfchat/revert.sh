#!/bin/bash
# 回滚 dsh-im iMessage 自聊补丁：把最新的 .bak-* 还原回三个被改文件，并停用自聊白名单。
set -e
P="$HOME/.dsh/profiles/web/node_modules/@xmanrui/dsh-im"
for f in "$P/lib/index.js" "$P/src/channels/imessage/imessage-api.mjs" "$P/src/channels/imessage/runtime.mjs"; do
  b=$(ls -1t "$f".bak-* 2>/dev/null | head -1)
  if [ -n "$b" ]; then cp -p "$b" "$f"; echo "已还原 $f  ←  $b"; else echo "没找到备份：$f （跳过）"; fi
done
mv -f "$HOME/.dsh/integrations/dsh-imessage/self-chat.json" "$HOME/.dsh/integrations/dsh-imessage/self-chat.json.disabled-$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true
echo "自聊白名单已停用（配置改名 .disabled-*）。重启 DSH 宿主后生效。"
