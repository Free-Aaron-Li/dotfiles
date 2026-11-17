# net-guard v4：App 视角探针 + 免重启恢复阶梯（2026-11-17）

## 现行版本在哪（2026-11-17 收口）

- **主副本（改这里）**：`~/.files/dsh/bin/net-guard.sh`、`~/.files/dsh/bin/net-heal.sh`
- **部署副本（root 侧，sudoers 只放行它）**：`/usr/local/libexec/net-heal.sh`
- **重新部署**：`bash ~/.files/dsh/bin/net-heal-install.sh`（弹一次管理员密码；`--check` 只校验）
- **人看的说明**：`~/env/docs/dsh/network/网络掉线排查与恢复.md`
- 本目录是**当时的改动留档**（含 v3→v4 的 diff 对照与回滚），不再作为运行副本。

## 为什么改

先生 2026-11-17 主诉：「完全没有解决 Mac 随时掉网问题，导致只能重启解决」。

复盘 11-12 / 11-15 两轮修复的失效原因：**net-guard v1–v3 的 10 个探针全部走 BSD socket**
（`ping` / `nc` / `curl` / `dig`），而 App（Safari / Chrome / 微信 / App Store / DSH）
走的是 **CFNetwork → NECP 路径判定**。系统一旦判定「无可用互联网路径」，请求**还没发出去**
就直接返回「未连接互联网」。于是出现「App 全死、探针全绿、看门人从不报警」。

实证（2026-11-17）：

| 时刻 | 视角 | 结果 |
|---|---|---|
| 11:15:10 | `curl`（BSD socket） | 全绿 |
| 11:15:39–41 | `airportd` 用 CFNetwork 探 captive.apple.com | 两次 2 秒超时 `-1001` |
| 11:15:41.327 | 系统 Broken Backhaul Monitor | `confirmed (quick probe)` |
| 11:15:43 | 先生关 Wi-Fi 再开 | 无效，仍须重启 |

外部同型故障：[tailscale/tailscale#17937](https://github.com/tailscale/tailscale/issues/17937)
（macOS Tahoe 唤醒后 TUN/VPN 型服务不重建 ⇒ App 报无网、`ping`/DNS 正常、开关 Wi-Fi 无效、只有重启）。

## 改了什么

`~/.files/dsh/bin/net-guard.sh`（v3 361 行 → v4 457 行）：

1. **新增 `probe_app()`**：用 `/usr/bin/nscurl` 请求 `https://captive.apple.com/hotspot-detect.html`，
   匹配 stdout 的 `Success`。`nscurl` 用 NSURLSession/CFNetwork，与 Safari 同一条 NECP 路径；
   失败样例 rc 仍为 0，所以**只能匹配 stdout**，不能看退出码。
2. **健康判定从 9 项扩到 10 项**（新增 `APP_NET_OK`），`status_line` 增 `app_net=ok|DEAD`。
3. **新增分级 `classify()`**：`appnet`（App 层死但 curl 通，过去完全漏掉的形态）/ `lan`
   （网关 + 公网 IP 均不可达）/ `dead`（整链断）/ `relay` / `tun`。
4. **修掉网关误报**：`probe_gw` 由单发 `ping -c1` 改为三拍确认；且**网关 ICMP 不通但公网 IP
   可达**时判为 ICMP 过滤误报，继续按应用层分级（旧版据此误判「局域网问题」直接 exit 0，从不动手）。
5. **`wait_recover` 复检加入 `probe_app`**：否则「curl 通」会把自愈骗成成功。
6. **新增 root 免重启阶梯** `heal_root_ladder()` → `sudo -n /bin/bash /usr/local/libexec/net-heal.sh <rung>`，
   逐级执行并每级复检，**记录是哪一级救回来的**（`RUNG_WIN`，写日志 + 通知正文）。
7. **取证增强**：capture 里加 App 视角、NE 会话（filter session 注册失败）、系统扩展状态、
   系统代理、Wi-Fi 电源/SSID。

## 安装的两件 root 资产

| 路径 | 属主/权限 | 作用 |
|---|---|---|
| `/usr/local/libexec/net-heal.sh` | root:wheel 755 | 固定 5 级动作（0=空动作探测授权；1=刷 DNS；2=DHCP 续租；3=重启 `system/com.apple.nesessionmanager`；4=网络服务停用→启用；5=en0 down/up+续租） |
| `/etc/sudoers.d/net-heal` | root:wheel 440 | 只放行 `lijc` 执行 **该脚本 + 数字参数 0..5**，无任意命令执行面 |

安装脚本：`install-root-heal.sh`（经 `osascript … with administrator privileges` 一次性执行）。
`visudo -c` 通过；实测 `sudo -n … 0` rc=0、参数 9 被 sudo 拒绝（`a password is required`）。

## 验证

- `bash -n net-guard.sh` → OK
- `bash net-guard.sh --check` → `gw=1 ip=1 dns=1 dns_real=1 direct=1 proxy=1 port7897=1 app=up tun=on tun_route=on app_net=ok`（1.5 s）
- `sudo -n /bin/bash /usr/local/libexec/net-heal.sh 0|1` → rc=0
- 计时作业未改：`com.user.net-guard` StartInterval=60，经 `lib/job-run.sh --quiet`

## 下次断网会发生什么

1. ≤60 s 内 `probe_app` 失败 → 判 `appnet`（若 curl 仍通）或 `dead`
2. capture 全量取证 → `~/.dsh/logs/net-guard-captures/`
3. 逐级自愈，每级复检；成功后通知写明「第 N 级（动作名）恢复」
4. 全阶梯失败才 alert，并给出人工命令（不再提示「重启」为唯一手段）

若再次复发，看 `~/.dsh/logs/net-guard.log` 里的 `自愈成功：root 阶梯第 N 级` 即可定位病灶。
