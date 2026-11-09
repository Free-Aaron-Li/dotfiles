# 回滚：devbinding-logout-20261109

修复版本：`bd4c7dd2-8f43-4579-97b4-21b12b97e73c`（2026-11-09 03:09Z / 本地 11:10）
回滚前生产版本：`12df42b5-c666-4e8d-959a-2efcbed458cc`（2026-11-05 01:04Z）

## 方案 A（推荐，秒级，不改源码）

```bash
cd ~/.files/dsh/ecas-gateway
bash ~/.files/dsh/bin/cred-keychain.sh run cf-api-token -- bash -c '
  cd "$HOME/.files/dsh/ecas-gateway" &&
  CLOUDFLARE_API_TOKEN="$CRED_VALUE" \
  "$HOME/.npm/_npx/c943b712072b77c4/node_modules/.bin/wrangler" \
  rollback --version-id 12df42b5-c666-4e8d-959a-2efcbed458cc'
```

回滚后冒烟：`curl -sS https://gateway.xshky.org/healthz` 应为 `200`；`POST /logout` 的 set-cookie 会重新出现
`dm_dev=;`（即回到旧行为——注意这会把管理员再次置于自锁风险，除非只是临时止血）。

## 方案 B（源码级回退再部署）

```bash
cd ~/.files/dsh/ecas-gateway
cp src/worker.js.bak-20261109-devbinding src/worker.js
bash ~/.files/dsh/bin/cred-keychain.sh run cf-api-token -- bash -c '
  cd "$HOME/.files/dsh/ecas-gateway" &&
  CLOUDFLARE_API_TOKEN="$CRED_VALUE" \
  "$HOME/.npm/_npx/c943b712072b77c4/node_modules/.bin/wrangler" deploy'
```

## 运维脚本回滚

```bash
cd ~/.files/dsh
cp bin/gateway-accounts.sh.bak-20261109-devbinding bin/gateway-accounts.sh
```

（`gateway-accounts.sh` 只在本机运行，回滚不影响线上；`devices` 子命令可保留，它是纯读/显式确认后清 KV 的逃生口。）

## 数据侧注意

本次已按批准清空过生产 KV `d:admin`（清前备份内容见 README「线上现场证据」）。回滚代码**不会**恢复该台账；
若回滚到旧代码，务必确认 `d:admin` 与浏览器 `dm_dev` 一致，否则会再次 403。
