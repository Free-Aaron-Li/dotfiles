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

## 第三批（2026-10-11 14:42–14:46）
1. **诊断落点全包替换**：`"/tmp/hindsight-plugin.log"` 出现在该包 **43 个 `dist/*.js`**（`deepen.js`、
   `kilo.js`、各 hook 等各自带一份默认值），只补 `dsh.js` 不够 —— 实测 `deepen` 子进程仍写 /tmp。
   现改由补丁脚本按目录扫描替换（`SWEEP_DIRS`），逐文件 `node --check`、失败即回滚。
2. **补丁脚本幂等化**：Site 若「在锚点行之前插入」（如 retain 上限的辅助函数），补丁后锚点行仍在
   ⇒ 再跑会重复插入。现在 `hits>0 且 site.new 已在文中` 时直接跳过。
3. **守卫扩展**：`dsh-v4-source-guard.sh` 新增 1c 段，扫描 `dist/*.js` 是否仍有 `/tmp` 默认值，
   与 retain 上限缺失合并为一条 `WARN`（exit 0），并 `notify.sh alert`。

## 毒单（卡在 processing 的 op）手工拔除步骤（2026-10-11 实战）
daemon 无控制面可取消在途 op：`DELETE /operations/{id}` 对 processing 返回 409，`/delete` 要求终态。
根治手段是直接改库（Hindsight 用 pg0 嵌入式 Postgres，库在 `~/.pg0/instances/hindsight/`）：
```bash
U=$(id -u); L=gui/$U/com.user.hindsight.daemon
PSQL=/opt/homebrew/opt/postgresql@18/bin/psql
export PGPASSWORD=$(python3 -c "import json,os;print(json.load(open(os.path.expanduser('~/.pg0/instances/hindsight/instance.json')))['password'])")
launchctl bootout "$L"; pkill -f hindsight-api; sleep 3      # 先停，避免 worker 回写
"$PSQL" -h 127.0.0.1 -p 5432 -U hindsight -d hindsight \
  -c "delete from async_operations where operation_id='<op-uuid>'"
launchctl bootstrap gui/$U ~/Library/LaunchAgents/com.user.hindsight.daemon.plist
```
- 表：`public.async_operations`（列 `operation_id / status / operation_type / task_payload / serialization_key / retry_count / claimed_at`）；
  载荷大小 = `length(task_payload::text)`；`serialization_key` 决定同文档串行。
- 停 daemon 时 `launchctl bootout` 后**残留 python 进程要 pkill**，否则 `bootstrap` 报 `5: Input/output error`。
- 队列里 `operation_type='batch_retain'` 且 `task_payload` 为 null 的行是**永久不可认领**（poller 记 `payload_null`），但不阻塞其他 op。
