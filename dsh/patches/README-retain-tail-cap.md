# 插件补丁：Hindsight 会话 retain 载荷上限（2026-10-11）

## 症状
Hindsight 的 `batch_retain` 对**单个超大会话文档**反复重投：本机实测
`conversation:session-2439a382-c1cf-4864-b270-214e925aa365`（＝34MB 会话）在 daemon 日志里
出现 `Large batch detected (335,952 tokens from 1 items)`，同一行在 10-10 17:55、18:02、
10-11 01:24、02:49、03:05、13:53 反复出现；该文档在最近 100 条 op 中占 53 条（**47 failed**）。
游戏本 GPU 被钉在 98–99% / 47W，`llama-server` 累计 CPU 每分钟涨 ~4s，做的是**重复的无用功**。

## 根因
插件 `@x1a0f3n9/hindsight-coding-agents` 的 `dist/dsh.js` → `writeSession()`：
- `planRetain()` 在 `cursor.dirty` 为真时返回 `mode:"replace"`，replace **一次提交整篇会话**；
- 提交前先写 `cursor{dirty:true}`，只有提交成功才写回干净 cursor；
- 于是：**提交失败 ⇒ cursor 永远 dirty ⇒ 每轮再次整篇 replace，载荷随会话增长只增不减** ⇒ 自我强化死循环。
（`PENDING_MAX_BYTES = 256*1024` 只约束 append 重放，不约束 replace。）

## 补丁
`patch_v4_plugin_sources.py` 新增 3 个 Site（profile `all`，随插件升级自动重打）：
1. 新增 `RETAIN_MAX_SUBMIT_CHARS`（默认 `120000` 字符，env `HINDSIGHT_RETAIN_MAX_CHARS` 可覆盖）
   + `tailTurnsWithin(turns, maxChars)`：从**尾部**取能装进上限的整轮窗口（至少 1 轮，不会切碎 JSON 行）。
2. replace 分支：只提交尾部窗口，丢掉更早的轮次并 `console.warn` 记录 `dropped=`。
3. append 分支：同样只提交尾部窗口（积压过大时不再一次性追加）。

语义取舍：超大会话**只保留尾部窗口**进记忆（丢早期轮次），换来「单次提交有界、必定能推进」。
完整会话仍在 `~/.dsh/sessions/` 落盘，未丢失。

## 生效与验证
- 补丁写盘后需**重启 `com.user.dsh-web`**（插件在宿主进程内运行）才生效；
- 验证点：`~/.dsh/logs/dsh-web.log` 出现 `[hindsight] retain payload capped: … dropped=N cap=120000`；
  daemon 日志 `Large batch detected (… tokens from 1 items)` 的 token 数应降到 ~3 万级。
- 单元测试：对 `tailTurnsWithin` 抽函数跑 6 例（空数组、全装下、只留尾部两轮、至少留最后一轮、
  单轮超限、120k 上限下窗口不超限）→ 6/0 通过。

## 回滚
`cp <plugin>/dist/dsh.js.bak-20261011-retaincap <plugin>/dist/dsh.js` 后重启 dsh-web；
或把 `HINDSIGHT_RETAIN_MAX_CHARS` 设成很大（不推荐）。

## 第二批（2026-10-11 14:30，先生批准「开启动手」）
1. **90% 预算**：新增 `RETAIN_SUBMIT_BUDGET = Math.floor(RETAIN_MAX_SUBMIT_CHARS * 0.9)`
   （默认 108,000 字符）。原因：`renderSessionJsonl` 每行还会加 `refId` 前缀与 JSONL 换行开销，
   按 12 万字符选窗口后实际载荷会小幅超出上限；留 10% 余量后真实载荷严格落在上限内。
   replace / append 两个分支都改用该预算，告警行同时打印 `cap=` 与 `budget=`。
2. **诊断文件迁出 /tmp**：`diagFilePath()` 默认值 `/tmp/hindsight-plugin.log` →
   `$HOME/.dsh/logs/hindsight-plugin.log`（§4「不写 /tmp」）。`HINDSIGHT_DIAG_FILE` 仍优先。
   注意 `dist/dsh.js` 另一处 `diagnostics_file:` 字段（提交给 daemon 的元数据，不写本地文件）未动。
3. web + web-staging 两个 profile 均从各自原始备份回滚后重打，`node --check` 通过、失败 0 处。
