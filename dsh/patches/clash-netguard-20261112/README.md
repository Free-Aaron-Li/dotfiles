# Clash Verge「断网但进程活着」修正 + net-guard 探针（2026-11-12）

## 背景
本机 macOS 27.2.1 反复出现：公网全断、换 Wi‑Fi/热点无效、只能重启 Mac。
取证（clash-watch / ticktick / laptop-link-watch / wifi.log / pmset）显示：
- 网关可达、Wi‑Fi 链路 0 次 `E_CONNECTION_LOSS`、EasyTier 全程 73 拍正常 ⇒ **不是网卡/路由器/ISP**；
- 断网时刻 7897 **仍在监听**、mihomo 进程在、日志无核心重启 ⇒ 不是进程死了；
- 38~41 条公网路由指向 TUN（`198.18.0.1`，fake-ip），DNS 全被 `dns-hijack: any:53` 劫持 ⇒
  **卡死在 mihomo 的 TUN/转发/fake-ip DNS 这一层**，重建整套栈（重启）才恢复。

## 改了什么
1. `profiles/Merge.yaml`（全局扩展配置，订阅更新不覆盖）追加 `dns.prefer-h3: false`
   —— 关掉 DoH3（QUIC/UDP），避免 UDP 亚健康时 DNS 成片超时。备份：`Merge.yaml.bak-20261112-235640`。
2. 新增 `~/.files/dsh/bin/net-guard.sh` + launchd `com.user.net-guard`（StartInterval 60s，经 `lib/job-run.sh --quiet`）。
3. **`tun.stack` 未改**：实测 base `config.yaml` 与运行时 `/configs` 都已是 `system`（早期读数 gVisor 是旧快照）。

## net-guard 判据
分层探针：网关 ping → 字面 IP TCP(223.5.5.5/1.1.1.1) → mihomo DNS(:5335) → DIRECT 域名 HTTP → 代理端口(7897)。
- 网关不通 → 判局域网问题，只告警不动 Clash；
- 网关通 + DIRECT 不通，且 Verge 在跑、TUN 开启 → 连续两次（间隔 15s）判定 TUN/DNS 卡死 →
  取证到 `~/.dsh/logs/net-guard-captures/`（保留 20 份）→ 重启 Clash Verge → 复测；
- 自愈成功 → info；失败 → alert 附三条手动命令（设备名动态取 198.18.0.1 的 utun）。

## 演练与验证
- `bash ~/.files/dsh/bin/net-guard.sh --check` 只打印探针；
- `NET_GUARD_DRILL=1 bash ~/.files/dsh/bin/net-guard.sh --heal` 演练自愈（不发通知）；
- 2026-11-12 23:57 演练：重启 Verge 后 3s 恢复，proxy 与 direct 均 ok；launchd `runs=2 last exit=0`。

## 回滚
```
cp "$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/profiles/Merge.yaml.bak-20261112-235640" \
   "$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/profiles/Merge.yaml"
launchctl bootout gui/$(id -u)/com.user.net-guard
rm -f ~/Library/LaunchAgents/com.user.net-guard.plist ~/.files/dsh/bin/net-guard.sh
# 然后重启 Clash Verge 使原配置生效
```
