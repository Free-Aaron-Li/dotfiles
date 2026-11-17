# ROLLBACK — net-guard v4 / net-heal

## 只回滚脚本（保留 root 阶梯）

```bash
cp ~/.files/dsh/patches/net-appview-guard-20261117/net-guard.sh.prev-20261117 \
   ~/.files/dsh/bin/net-guard.sh
chmod 755 ~/.files/dsh/bin/net-guard.sh
bash ~/.files/dsh/bin/net-guard.sh --check   # 应输出 9 项旧格式状态行
```

回滚后作业无需重载（`com.user.net-guard` 下一拍自然用旧代码）。
注意：旧版会把 `appnet` 类故障当成健康 ⇒ 又回到「App 全死但看门人不报警」。

## 连 root 阶梯一起卸载

```bash
sudo rm -f /usr/local/libexec/net-heal.sh /etc/sudoers.d/net-heal
sudo visudo -c          # 应仍 parsed OK
```

卸载后 `heal_root_ladder()` 会因 `sudo -n` 失败自动降级为「用户级自愈 + 告警」，不会报错崩。

## 时间点

- 改动时间：2026-11-17 12:03–12:05
- 上一版备份：本目录 `net-guard.sh.prev-20261117`（v3，361 行，2026-11-15）
- 更早版本：`~/.files/dsh/patches/clash-netguard-20261115/`、`~/.files/dsh/patches/clash-netguard-20261112/`
