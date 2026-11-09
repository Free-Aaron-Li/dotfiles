# 补丁：dsh-im iMessage「自聊」修复（2026-10-16）

## 问题
`@xmanrui/dsh-im` 4.38.0 的 iMessage 通道只读 `message.is_from_me = 0`（别人发来的行），
源码注释假设「自聊会被 Apple 以入站副本回投」。在先生的设备组合下该假设不成立：
自聊（341 ↔ 341）发出的行始终是 `is_from_me = 1`（`destination_caller_id` = 发出那张卡），
Mac 的 `chat.db` 里没有任何入站副本 ⇒ 机器人永远收不到消息（文本、图片同理）。

实测（2026-10-16）：`rowid=48/49/50` 全部 `is_from_me=1`，`cursor=47` 不动，`🤖 DSH` 回复 0 条。

## 补丁内容（三个文件，语义一致）
1. `lib/index.js`（宿主实际加载的产物，package.json main）
   - `listMessages()` 增加 `selfChats` 白名单参数：`WHERE m.ROWID > ? AND (m.is_from_me = 0 OR (m.is_from_me = 1 AND m.text NOT LIKE '🤖%' AND (c.guid IN (...) OR h.id IN (...))))`
   - `normalizeIMessage()` 增加 `selfChats`：仅当 `chatGuid` 在白名单内且文本不以 `🤖` 开头时，放行 `isFromMe=1` 的行
   - 轮询处读取白名单并传入（`require("node:fs")` 读配置，缺省失败即空列表）
2. `src/channels/imessage/imessage-api.mjs`、`src/channels/imessage/runtime.mjs`：同一语义的可读实现（便于审计与将来重建 lib）

## 配置（唯一开关，fail-closed）
`~/.dsh/integrations/dsh-imessage/self-chat.json`（600）
```json
{ "chats": ["any;-;+8619982340341"] }
```
文件不存在或非法 ⇒ 行为与原生完全一致。**只影响白名单会话**，你与其他人的对话不受影响；
机器人自己发出的回复（以 `🤖 DSH` 开头）在 SQL 与 JS 两层都被排除，不会自激循环。

## 生效 / 回滚
- 生效：重启 DSH 宿主（`launchctl kickstart -k "gui/$(id -u)/com.user.dsh-web"`，由先生执行）。
- 回滚：`bash revert.sh`（还原三份最新 `.bak-*` + 停用配置）后重启宿主。

## 插件升级后
`npm`/插件更新会覆盖 `lib/index.js` 与 `src/`。升级后 `python3 apply.py --check` 若显示未打补丁，
重跑 `python3 apply.py`（幂等，自动备份 + `node --check` 语法校验）。

## 验收方法
`python3 /tmp/dshapi/im_trigger_check.py`：应看到 `cursor` 前进、`stats.messagesReceived/Replied` 增长、
`lastMessageError=None`，且 `chat.db` 出现以 `🤖 DSH` 开头的回复行。
