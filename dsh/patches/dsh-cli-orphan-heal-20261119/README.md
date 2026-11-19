# dsh-cli-orphan-heal-20261119

> 2026-11-19 事故（11-02 同型复发）· 先生报障后修
> 状态：已装回 `~/.files` 并通过离线回归。

## 一、先生看到的症状

```
❯ dsh web
/Users/lijc/.local/bin/dsh: line 39: /opt/homebrew/bin/dsh: No such file or directory
/Users/lijc/.local/bin/dsh: line 39: exec: /opt/homebrew/bin/dsh: cannot execute: No such file or directory
```

随后 `brew reinstall deepseek-harness` 无效（只重装 `/Applications/DeepSeek Harness.app`），
最后靠 `npm install -g @deepseek-ai/dsh` 才恢复。

## 二、根因（有日志实证）

npm 全局安装的顺序是**先摘 bin 软链 → 解包 → 最后接回**。升级途中若被 SIGTERM 杀掉，
包体可能完好，但 `/opt/homebrew/bin/dsh` 已经不存在了 —— 半装态。

时间线（CST）：

| 时间 | 事件 | 证据 |
|---|---|---|
| 18:42:57 | launchd 拉起 `com.user.dsh-web` → `~/.files/dsh/bin/dsh-web.sh` → `auto_upgrade()` 发现新版 | `/tmp/dsh-web.log` |
| 18:43:06 | `npm install -g @deepseek-ai/dsh@0.2.2-rc.5 --cache ~/.npm-upgrade-cache`（cwd=`/`） | `~/.npm-upgrade-cache/_logs/2026-11-19T10_43_06_354Z-debug-0.log:6` |
| 升级中 | npm `reify binLinks` 摘掉 `/opt/homebrew/bin/dsh` | 同日志 `3551–3552`：`silly reify '/opt/homebrew/bin/dsh' … '/opt/homebrew/bin/.dsh-xEY0H5dB'` |
| 18:43:30 | 先生执行 `dp-stop`（`launchctl bootout`）→ 作业收 SIGTERM → bash 与 npm 一起死 | 同日志 `6670 verbose stack Error: process terminated` / `6672 error signal SIGTERM` / `6679 verbose exit 1` |
| 之后 | `dsh-web.sh` 第 118–119 行「升级后再验一次」`ensure_dsh_bin` 与被杀进程同命，永远跑不到 | 脚本行号（补丁前） |

后果链：`~/.local/bin/dsh` → `lib/dsh-keywrap.sh` → `REAL_DSH=/opt/homebrew/bin/dsh` 直接 exec
→ 裸 `No such file or directory`（shell 自己报的，不是 dsh 报的，因此看不出是「软链没了」）。

`brew reinstall deepseek-harness` 无效的原因：该 cask 只装 App
（INSTALL_RECEIPT 的 artifacts 只有 `app` + `zap`，无 binary stanza；App 内 CLI 在
`Contents/Resources/app.asar.unpacked/dsh/node_modules`，不上 PATH）。

11-03 的 `dsh-web-preflight.sh` 只解决了「**下一次** launchd 启动前自检自愈」，
没解决 ① 被杀进程内的收尾 ② **手工命令行入口**。

## 三、改了什么（两个脚本，一处新增测试）

### 1. `~/.files/dsh/bin/lib/dsh-keywrap.sh` —— 命令行入口自愈

- `REAL_DSH` 改为可由 env 覆盖：`REAL_DSH="${DSH_REAL_BIN:-/opt/homebrew/bin/dsh}"`；新增 `PKG_ROOT="${DSH_PKG_ROOT:-/opt/homebrew/lib/node_modules/@deepseek-ai/dsh}"`。
- 若 `[ ! -x "$REAL_DSH" ] && [ -f "$PKG_ROOT/lib/bin.js" ]` ⇒ 补 755 + `ln -sfn` 重建软链（**零成本，毫秒级**）。
- 仍不可用 ⇒ 打印三段准确指导（`npm install -g @deepseek-ai/dsh`、`dp-start`、点明 cask 不含 CLI）并 `exit 78`。
- 明确**不在**交互命令里跑 `npm` 重装（会卡 3–5 分钟，且破坏「命令立刻返回」的预期）。

### 2. `~/.files/dsh/bin/dsh-web.sh` —— 升级段信号兜底

`auto_upgrade()` 的 UP 分支（补丁前 65–78 行）原先是一行 `if npm install …; then`。
现在：

```bash
_upgrade_interrupted() {
    log "WARN 升级被中断（收到 TERM/INT），先自愈 dsh 二进制再退出"
    [ -x "$PREFLIGHT" ] && /bin/bash "$PREFLIGHT" >> "$LOG" 2>&1
    exit 75
}
trap '_upgrade_interrupted' INT TERM
npm install -g "@deepseek-ai/dsh@$REMOTE" --cache "$HOME/.npm-upgrade-cache" >> "$LOG" 2>&1
NPM_RC=$?
trap - INT TERM
if [ "$NPM_RC" -eq 0 ]; then
```

- 失败分支日志补 `rc=${NPM_RC}`，便于下次一眼看出是「被杀」还是「网络失败」。
- **`exit 75` 是有意为之**：已被 bootout 的脚本若继续往下走到第 120 行的
  `exec /opt/homebrew/bin/dsh web --no-open`，会拉起一个不受 launchd 监管的孤儿宿主去抢 3080
  —— 正是 10-16 那 632 次 `EADDRINUSE` 的来源。宁可不启动。

### 3. 新增 `~/.files/dsh/tests/dsh-cli-heal-test.sh` —— 16 条断言

| 段 | 场景 | 验证点 |
|---|---|---|
| A | 二进制本来就好 | 直接 exec、透传参数、不碰包目录 |
| B | 软链被摘、包内入口完好 | 零成本重建软链后正常执行 |
| C | 入口丢了执行位 | 补 755 后自愈 |
| D | 包体残缺 | exit 78 + 准确指导 + 不建假软链 + **无裸 ENOENT** |

结果：**16 通过 / 0 失败**。

## 四、验收

```bash
bash ~/.files/dsh/tests/dsh-cli-heal-test.sh                    # 16/0
bash ~/.files/dsh/tests/dsh-web-preflight-test.sh ~/.files/dsh/bin/lib/dsh-web-preflight.sh
bash ~/.files/dsh/tests/dp-offline-test.sh                      # 25/0，含 C9 dp-status 说真话
python3 ~/.files/dsh/bin/lib/lint-fullwidth-var.py             # 全角邻变量 0 命中
bash -n ~/.files/dsh/bin/dsh-web.sh && bash -n ~/.files/dsh/bin/lib/dsh-keywrap.sh
```

## 五、真实故障演练（可选，非破坏性）

```bash
# 模拟半装态：临时摘掉软链（包体不动），敲 dsh 应立即自愈而不是报 ENOENT
mv /opt/homebrew/bin/dsh /tmp/dsh.bak && dsh --version ; cat /tmp/dsh.bak >/dev/null && \
  ln -sfn ../lib/node_modules/@deepseek-ai/dsh/lib/bin.js /opt/homebrew/bin/dsh
```

## 六、留档四前提（AGENTS.md §4）

1. ✅ 留档：本目录（README + ROLLBACK + install.sh + `*.orig` 原始文件）。
2. ✅ 回归全绿且新增断言：`dsh-cli-heal-test.sh` 16 条为新断言，另跑 preflight/dp-offline/lint。
3. ✅ 安全审计留痕 + `notify.sh` 播报：见审计日志与事件流。
4. ✅ 起停语义未动：`kickstart`/`bootout`、plist `RunAtLoad`/`KeepAlive`、日志路径一律未改。

## 七、已知边界

- 本补丁**不防**「升级途中被杀」本身，只保证被杀之后 ① launchd 侧自愈 ② 命令行侧自愈/给指导。
  真要根治得让 `auto_upgrade` 与宿主生命周期解耦（独立 launchd 作业 + 完装后原子切换），
  属架构级改动，需先生另批。
- `experimental-inspector` 插件报 `globalThis.fetch is an accessor and cannot be observed safely`
  （1 entry did not activate）与本事故**无关**，是 Node 26 fetch 判定问题，另案。
