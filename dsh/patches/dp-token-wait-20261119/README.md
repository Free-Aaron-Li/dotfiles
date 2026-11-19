# dp-token / dp-open 取不到登录 URL 的竞态修复（2026-11-19）

## 现场（先生报：`dp-restart && dp-open` 之后）

```
🚀 launchd 加载并启动 dsh web...
✅ 宿主已就绪（HTTP 401，等了约 12s）
⚠️  没能实测出可用 URL（最后一条返回 HTTP 401）
⚠️  拒绝自动打开未验证的 URL
❌ 没有可用的登录 URL —— 未验证的 URL 一律不打开
    这是 launchd 托管实例，但日志里没有它的 token ⇒ dp-restart 重启一次即可（宿主内会中断本会话）
```

实测（本机，2026-11-19 20:17–20:19）：

| 事实 | 数据 |
|---|---|
| `/tmp/dsh-web.log` 里 token URL 条数 | 9 条（L14…L124 实测 **401**，均已死进程） |
| 20:17:43 那次启动的 token（L140） | 实测 **303 + Set-Cookie**，**有效** |
| 裸地址 `http://127.0.0.1:3080/` | 401（正常，未带 cookie） |
| 当时 3080 持有者 | pid 40593，launchd `com.user.dsh-web`，cwd=`/` |

## 根因

**不是"日志里没有 token"，是时序竞态。**

- `dp-start` 的判定是「端口一有 HTTP 应答就返回」；
- 而 `dsh web: http://…?token=…` 那行是监听成功**之后**才写进 `/tmp/dsh-web.log` 的；
- `dp-open` → `dp-token` → `dsh-web-login-url.sh` 紧接着读日志，此刻最新候选仍是上一个（已死）进程的
  token ⇒ 逐个探活全部 401 ⇒ 判「没有可用 URL」。

于是出现了**错误的建议**：「dp-restart 重启一次」——重启只换 token，还会打断正在跑的会话，
而日志里那条本来就有、本来就能用。

## 改动

| 文件 | 改动 |
|---|---|
| `~/.files/dsh/bin/dsh-web-login-url.sh` | 扫描逻辑包成 `scan_once()`；新增 `scan_until_verified()` 与 `--wait N`（每 2s 重扫，等新 token 落盘）；`usage()` 改为读文件头注释块（不再依赖 `sed -n '2,22p'` 行号区间）；`--open` 拒绝提示改写成「别急着重启」+「手工宿主 token 只在其终端里」 |
| `~/.files/dsh/bin/dp-open.sh` | 新增 `--wait N`（默认 `DP_OPEN_WAIT=15`），透传给 login-url；`usage()` 同步改读注释块 |
| `~/.zshrc`（`dp-token`） | 调用改 `--open --wait "${DP_TOKEN_WAIT:-15}"`；删掉「日志里没有它的 token ⇒ dp-restart 重启一次即可」，改为「已逐个实测都不通 / 可能还没落盘 / 过几秒再来一次 / 最后手段才是 dp-restart」；`grep -c` 口径（只数条数不打印值） |
| `~/.files/dsh/tests/dp-token-wait-test.sh` | **新增**回归：假宿主（`token=validTOKEN123` → 303，其余 401）复现「先只有死 token、2s 后才追加真 token」的时序 |

## 验证

```
LOGIN=... DP_OPEN=... ZSHRC=... /bin/bash ~/.files/dsh/tests/dp-token-wait-test.sh
  → PASS=21 FAIL=0
```

覆盖：无 `--wait` 时 fail-closed（exit 1、不开浏览器、不再提 dp-restart）；`--wait 8` 时自己重扫到
303 那条（exit 0）；`--wait 0` 立即返回；`--wait abc` → exit 2；`dp-open` 透传断言；
`/bin/bash -n` 语法（生产解释器 = macOS 3.2.57）；`LC_ALL=en_US.UTF-8` 下全角变量名检查 0 命中。

既有回归：`~/.files/dsh/tests/dp-offline-test.sh` 25/0（它用 awk 从 `.zshrc` 抽 `_dp_guard` 与各
dp-* 函数，本次改动在该区间之外）。

## 怎么确认真的生效

```bash
# 只取 URL、不打开；把 token 打码后再看（值不要进任何地方）
bash ~/.files/dsh/bin/dsh-web-login-url.sh --wait 15 | sed -E 's/token=[^ &]*/token=***/g'
# 新开一个 shell 或 source ~/.zshrc 后
dp-open
```

## 回滚

```bash
bash /Users/lijc/.files/dsh/patches/dp-token-wait-20261119/ROLLBACK.sh
```

## 遗留：两个宿主并存（需要先生在终端决定）

2026-11-19 20:19 实测：3080 = launchd 托管（cwd=`/`，没有会话在用它）；**8080 = 从终端手工
`dsh web --port 8080`（cwd=`~`），当时正在用的会话都跑在它上面**。

- 手工宿主的 token **只在它自己那条终端的滚屏里**，永远不进 `/tmp/dsh-web.log` ⇒ `dp-open`
  天然打不开"你正在用的那个"；反过来 `dp-restart` 重启的是你可能没用过的 3080。
- 收敛步骤（会中断 8080 上的会话，故须先生亲自执行）：① 在 8080 那个标签里把活干完/存好；
  ② `dp-open` 登录 3080；③ 关掉手工宿主所在的终端（或 `kill <8080 pid>`）；④ 以后只用 3080。
- 同一个会话不要在两个标签里同时操作（两个宿主共用 `~/.dsh`）。

## 红线

`~/.files/dsh/bin/dsh-web.sh`、`com.user.dsh-web` 的起停语义、plist 的 RunAtLoad/KeepAlive
**一律未改**。
