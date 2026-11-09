# dsh 启动链加固（2026-11-03，先生令「补上缺陷，并给出具体方法」）

## 事故链（2026-11-02）
1. 15:21:01 包装脚本 `auto_upgrade` 执行 `npm install -g @deepseek-ai/dsh@0.2.1-rc.5`，npm 被 SIGTERM 打断。
2. 半装态把 `/opt/homebrew/bin/dsh` 软链摘掉 ⇒ 15:26/15:34/15:35 三次 launchd 拉起全部
   `dsh-web.sh: line 93: /opt/homebrew/bin/dsh: No such file or directory`，**不写失败标记、不发告警**。
3. 15:36 先生手工 `dsh web` 起宿主（PID 8844, cwd=/Users/lijc）。此后每次 launchd 拉起，单例守卫
   `dsh-web-guard.sh` 见到 3080 有 HTTP 响应就 `exit 0` 让位；包装脚本 exit 0 ⇒ launchd 记成功，
   KeepAlive+ThrottleInterval=60 ⇒ 每分钟空转，永不接管。**`dp-start` 于是等于空操作**。
4. `dp-status` 旧逻辑只要 launchctl 认得作业就报 `✅ 托管中 (PID: ?)`，把这个状态盖住了。

## 三处修补
| 文件 | 改动 |
| --- | --- |
| `bin/lib/dsh-web-preflight.sh`（新） | 启动前自检 `dsh` 是否可执行：① 包内入口在 ⇒ 重建软链；② 丢执行位 ⇒ 补 755；③ 包体残缺 ⇒ 按 package.json 版本重装；④ 全不成 ⇒ `exit 78` |
| `bin/dsh-web.sh` | 在 `exec` 前、以及 `auto_upgrade` 之后再各跑一次 preflight；失败即 `exit 78` + `notify.sh alert`（不再静默） |
| `bin/lib/dsh-web-guard.sh` | 让位时用 `holder_info()` 记录 3080 持有者的 `pid/ppid/cwd/exe`（写日志+心跳）；持有者 `cwd != /`（即非 launchd 拉起）时，每换一次持有者播一条 warn |
| `~/.zshrc` (`dp-status`) | 按「有没有真 PID + 3080 被谁占」三态如实报告：托管中 / 作业空转但端口被非托管进程占 / 作业在但无进程 |

判据：launchd 拉起的宿主 `cwd=/`，手工从终端起的 `cwd=~`。

## 复现 / 回归
```bash
bash /Users/lijc/env/harness/.dshfix/build.sh            # 由 .orig 逐字锚点替换生成 .new + 全角加固 + 语法检查
~/.files/dsh/tests/dsh-web-preflight-test.sh             # 16 条断言（自愈/明确失败）
bash ~/.files/dsh/tests/dp-offline-test.sh               # 25 条断言，含 C9 dp-status 真话（假 launchctl 垫片）
zsh -f -c 'source /tmp/dpfuncs.zsh; DP_ALLOW_IN_DSH=1; dp-status'   # 真实只读核对
```

## 回滚
```bash
cp -p ~/.files/dsh/bin/dsh-web.sh.bak-20261103-085135            ~/.files/dsh/bin/dsh-web.sh
cp -p ~/.files/dsh/bin/lib/dsh-web-guard.sh.bak-20261103-085135  ~/.files/dsh/bin/lib/dsh-web-guard.sh
rm -f ~/.files/dsh/bin/lib/dsh-web-preflight.sh
cp -p ~/.zshrc.bak-20261103-085135                               ~/.zshrc
cp -p ~/.files/dsh/tests/dp-offline-test.sh.bak-20261103-085135  ~/.files/dsh/tests/dp-offline-test.sh
```

## 尚未完成（需先生决定）
3080 现仍由手工宿主 PID 8844 持有，launchd 作业持续空转。交还托管（**会中断当前会话**）：
```bash
bash ~/.files/dsh/bin/dsh-web-restart.sh "把宿主交还 launchd 托管"
```
