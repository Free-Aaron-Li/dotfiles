# 回滚

```bash
bash ~/.files/dsh/patches/inspector-fetch-accessor-20261117/apply.sh --rollback
bash ~/.files/dsh/bin/dsh-web-restart.sh "回滚 inspector fetch accessor 补丁"
```

`--rollback` 取 `lib/index.js.bak-*` 最新一份覆盖回去。若备份已被清理，
重装宿主包（`dsh-upgrade.sh` / `dsh-core-upgrade.sh` / auto_upgrade）即恢复上游原样。

回滚后「开发者工具」插件会重新报 异常（`globalThis.fetch is an accessor…`），
DevTools 面板与网络捕获失效——这是上游与本机 billion-context 的已知冲突，属预期现象。
