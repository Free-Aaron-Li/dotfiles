# 回滚

```bash
# 1) 恢复 v1 脚本（备份名见下方 ls）
ls -1t ~/.files/dsh/bin/net-guard.sh.bak-* | head -3
cp ~/.files/dsh/bin/net-guard.sh.bak-<时间戳> ~/.files/dsh/bin/net-guard.sh
chmod 755 ~/.files/dsh/bin/net-guard.sh

# 2) 清掉 v2 可能留下的状态文件
rm -rf ~/.dsh/logs/.net-guard.lock ~/.dsh/logs/.net-guard-bad ~/.dsh/logs/.net-guard-ts.* ~/.dsh/logs/.net-guard-last

# 3) 让作业重读脚本（plist 未改动，bootout+bootstrap 亦可）
launchctl kickstart -k gui/501/com.user.net-guard
launchctl print gui/501/com.user.net-guard | grep -E "last exit code|runs"
```
注意：v1 有锁 bug，回滚等于回到「装了但永远不工作」的状态。若要临时止血，请保留 v2 并把 plist 的 `StartInterval` 临时设为 3600。
