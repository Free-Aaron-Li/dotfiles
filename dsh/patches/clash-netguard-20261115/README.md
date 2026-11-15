# net-guard 修复（2026-11-15）

## 事故现象
先生报「clash-verge 导致整机断网，最近频繁发生」，恢复方式只有重启 Mac。
守卫 `com.user.net-guard`（2026-11-12 建立）在此期间**一次日志都没写**，等于完全没工作。

## 根因（两层，均已复现）

### A. 守卫自身的锁 bug —— 装完就死了（决定性）
`net-guard.sh` v1 第 158-165 行附近：

```bash
if ! mkdir "$LOCK" 2>/dev/null; then
  if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +5 2>/dev/null)" ]; then
    rmdir "$LOCK" 2>/dev/null          # ← 锁目录里有 pid 文件，rmdir 必失败
    mkdir "$LOCK" 2>/dev/null || exit 0
  else
    exit 0
  fi
fi
printf '%s' "$$" >"$LOCK/pid"
trap 'rmdir "$LOCK" 2>/dev/null' EXIT  # ← 同样删不掉非空目录
```

`rmdir` 只能删空目录，而锁目录里刚写了 `pid`。于是**每一次正常退出都留锁**；
下一拍 `mkdir` 失败、`rmdir` 又失败 ⇒ `exit 0` 静默退出。

实证：
- `~/.dsh/logs/.net-guard.lock/pid` = `13736`，该 pid 早已不存活，锁自 **2026-11-13 00:00** 残留至今；
- `bash ~/.files/dsh/bin/net-guard.sh --check` 无任何输出、rc=0（`bash -x` 显示走到 `rmdir` 失败 → `mkdir` 失败 → `exit 0`）；
- `~/.dsh/logs/net-guard.log` 只有 5 行、全部是 2026-11-12 23:57 的安装演练 ⇒ **上线后从未真正运行过一次巡检**；
- 独立复现脚本 `bash lockbug.sh`（见命令记录）：运行结束后锁残留、`mkdir` 报 `File exists`。

时间线与先生「最近频繁发生」吻合：11-13 起守卫死掉，11-14 01:26 `laptop-link` 报「断网已持续 58 分 30 秒」、11-15 13:34 `ecas-health` 报「Mac→腾讯云不可达」、11-15 21:21 睡醒后 Telegram 不通，最后 21:52 先生重启（boottime 21:55:14）。

### B. 判活盲区 —— 「直连通、代理死」被当成健康
v1 主流程：`if [ "$dir_ok" = 1 ]; then exit 0`（第 188 行）。
`dir_ok` 只验 `captive.apple.com` / `baidu.com` 这类直连目标，**不看代理通道**。
而本次故障的形态是：进程在、7897 在听、直连正常、**代理通道死**（clash-watch 记到 11-15 共 15 次 `Telegram 不可达 http=000`），
于是即使锁没坏，v1 也会判「健康」直接退出，既不告警也不自愈。

旁证（macOS 自带诊断 `~/Library/Logs/DiagnosticReports/SFA-rootNetworking.json_2026-11-15-173744_oppc.diag`，
`bug_type 226`）：17:37:44 的故障事件是 `processName=verge-mihomo, type=udp4, duration=5.1096972s, bytesOut=25, packetsOut=1, bytesIn=0`
—— 出口 UDP 流 5.1 秒零回包，正是「代理隧道死掉」；该时刻比 clash-watch 的 Telegram 失败（17:37:56）早 12 秒。
当前出口节点是 **Hysteria2（UDP-only）** `🇸🇬6新加坡-联通/移动(hy2)`，UDP 隧道在睡醒/NAT 重绑后没有 TCP 兜底，最易静默黑洞。

## 改了什么（仅 net-guard.sh，plist 不动）
1. **锁**：`pid` 存活判定 + `rm -rf` 清残锁 + `trap 'rm -rf'`；活锁跳过、死锁自愈。单测：连跑两拍均有输出、无残锁；伪 pid 残锁被清；真 pid 锁正确跳过。
2. **判活**：健康 = 网关 + IP + DNS(fake-ip 随机新域名) + 真实解析 + 直连 + **代理通道** + 7897 + 进程 + TUN 全绿；`--check` 打印九项。
3. **分层自愈**（按类型，且 240s 防抖）：
   - `relay`（直连通、代理死）：踢连接（`DELETE /connections`）→ 切到自动组（优先 Fallback，如 `🔯故障转移`）→ 重建 TUN（`PATCH /configs tun.enable` 关→开）→ 重启 Verge → Wi-Fi 断电重连；
   - `tun`（直连也死）：重建 TUN → 重启 Verge → Wi-Fi 断电重连；
   - `lan`（网关不通）：只告警，不动 Clash。
4. **唤醒感知**：两拍间隔 >150s（睡醒/长时间未跑）时单拍即取证+自愈（今天 15 次失败全部落在 Wake 后 0–40s）。
5. **取证加厚**：`pmset` 最近 Sleep/Wake、Wi-Fi 服务 DNS、`scutil --dns`、master 组当前节点与其延迟、连接数、TUN 运行时配置，保留 20 份。
6. 顺手修 HOME/PATH 依赖（launchd 环境无 HOME 时不再 `unbound variable`），`NET_GUARD_MASTER`/`NET_GUARD_MIXED`/`NET_GUARD_DRYRUN` 可覆盖（测试用）。

## 上线步骤
见 `install.sh`（幂等：备份 → 安装 → 语法校验 → 清残锁 → `--check` → kickstart → 校验无残锁）。
已执行记录见 `~/.dsh/logs/net-guard.log` 与 `~/.dsh/logs/notify-events.jsonl`。

## 仍未处理（需先生定）
- `tun.stack` 仍是 `system`；上游文档建议 macOS 用 `gvisor`。
- 出口节点是 UDP-only Hysteria2；建议把顶层选择器改到自动组（`🔯故障转移`/`♻️自动选择`）作为长期默认。
- Clash Verge 2.5.10 二进制里没有 `NSWorkspaceDidWakeNotification`（`strings` 实测），上游 #7593 的唤醒后回贴系统 DNS 修复（PR #7595）尚未进发行版 ⇒ 睡醒后系统 DNS 会被 macOS 还原（泄漏，重启 App 才回来）；等新版本升级即可。

## 追加（2026-11-15 22:2x，v3）
切换 `tun.stack: system → gvisor` 时发现：`PATCH /configs {"tun":{"stack":"gvisor"}}` 会让核心重建 TUN 并把 `tun.enable` 顺带置回 `false`（实测 route 1.1.1.1 掉回 en0/192.168.1.1，等于**悄悄失去代理**，而 v2 会判健康）。
故 v3 增加第 10 项探针 `probe_tunroute`：`route -n get 1.1.1.1` 的 gateway 必须为 `198.18.0.1`（或 interface 为承载 198.18.0.1 的 utun），否则自愈；`heal_tun` 改为先「只开 TUN」再退化为「关→开重建」。
落地：`~/.files/dsh/bin/net-guard.sh` v3（备份 `.bak-<ts>`），已 kickstart 验证。
