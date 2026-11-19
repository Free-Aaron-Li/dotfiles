# dp-* 打开 DSH web 不可靠 —— 修复留档（2026-11-19）

## 症状（先生原话）
「dp-start && dp-token 有时无法打开网页，我需要 dsh web 打开。」

## 取证
- `/tmp/dsh-web.log` 里 7 条不同 token 的登录 URL（19:45–20:03 各一次启动），逐条 curl：**7/7 全 HTTP 401**；
  裸地址 `http://127.0.0.1:3080/` 也是 401。`dsh-web-login-url.sh --check` 同结论。
- 当时 3080 的持有者是 `pid 17990`：cwd `/Users/lijc`（launchd 拉起会是 `/`）、fd 1/2 = `/dev/ttys000`
  ⇒ **从终端手工启动的 `dsh web`**。它的 token 只打印在那个终端，**永远不进日志**。
- `launchctl print gui/501/com.user.dsh-web` → `Could not find service`（未加载）；同域 hindsight 作业可读 ⇒ 非沙箱假象。
- `/tmp/dsh-web-guard.heartbeat` 末条 `20:03:08 verdict=free`；`~/.dsh/logs/dsh-incidents/` 在 20:02:43、
  20:03:03、20:03:18 连出三次 dp-stop 快照 ⇒ 用户在 20:02–20:03 反复 stop/start，最后被手工宿主接管。
- token 机制（`@deepseek-ai/dsh-client-connection/lib/index.js`）：launch token 每进程随机、**只在内存**
  （`PROCESS_LAUNCH_TOKENS` WeakMap），不落盘；cookie 签名密钥持久化在凭据库 ⇒ cookie 跨重启存活、旧 token 立刻失效。

## 根因（同一 owner：dp-* 打开路径）
1. `dp-token`（旧）`grep -oE '…token=[A-Za-z0-9_-]+' /tmp/dsh-web.log | tail -1` 后直接 `open`，**从不校验**：
   日志里是历次已死进程的 token ⇒ 打开只看到 `authentication required` 空页；且硬编码 3080；还把 URL 打终端。
2. `dp-start` 对已托管宿主机无条件 `launchctl kickstart -k`（重启健康的宿主、把 token 换掉），
   然后只 `sleep 2` 返回；宿主实测要 10–40s（auto_upgrade 查 npm + 插件加载）才监听 ⇒ 打开时端口还没起来。

## 改动
| 文件 | 改动 |
| --- | --- |
| `~/.files/dsh/bin/dsh-web-login-url.sh` | 新增 `--force-open`；`--open` 改为 **fail-closed**：`verified != 1` 且未 `--force-open` 时 `warn` + 不打开 + `exit 1`；`usage()` 去空行、补两条用法 |
| `~/.zshrc` | 新增 `_dp_http`（探 HTTP 状态码）/`_dp_holder_info`（pid + cwd）；`dp-start` 改为**幂等**（端口有应答即跳过）+ **轮询等就绪**（2s×45=90s 上限）；`dp-token` 改为调用 `dsh-web-login-url.sh --open`，失败时按 cwd 指纹给「托管实例→dp-restart」/「手工宿主→回那个终端」的定位提示；新增 `dp-open`（= start + token 一条命令） |
| `~/.files/dsh/tests/dp-offline-test.sh` | 新增 **C10**：端口已有 HTTP 应答时 `dp-start` 必须明说「跳过重启」，且垫片日志里**不得出现 kickstart/bootstrap**；cleanup 增 `httpd.pid` |

未改动：`dsh-web.sh`、`lib/dsh-web-guard.sh`、plist（AGENTS §4 红线）。

## 验证
- `zsh -n ~/.zshrc`、`bash -n dsh-web-login-url.sh`、`--help` ✓
- `bash ~/.files/dsh/tests/dp-offline-test.sh` → **27 通过 / 0 失败**（原 23 项 + C10 四项）
- 真实坏状态下 `dp-token`：输出「拒绝自动打开未验证的 URL」+ 持有者 `pid=17990 cwd=/Users/lijc` +
  「这像是从某个终端手工启动的 dsh web…」→ `rc=1`，**没有打开 401 空页**

## 回滚
见同目录 `ROLLBACK.md`（备份在 `~/.files/.attic/manual-backups/*-bak-20261119-200947`）。

## 用法（以后只需记两条）
```
dp-open        # 确保宿主在跑（健康的就不重启）+ 实测可用 token + 打开浏览器
dp-restart     # 把宿主交回 launchd（会重启宿主：正在进行的 DSH 会话会中断）
```

## 补记（同日自查发现并修）
`_dp_http` 首版写成 `curl … -w '%{http_code}' … || echo 000`：连接被拒时 curl **自己**也打印 `000` 且退出码非 0
⇒ 命令替换得到两行 `000\n000`，与 `000` 比较不相等 ⇒ 会把「没有宿主」误判成「已有宿主在服务」。
现改为只接受恰好三位的状态码（`[[ "$c" =~ '^[0-9]{3}$' ]] || c=000`），实测：死端口 `000`（len=3）、活宿主 `401`。
