# 取消全部账户的登录设备数量限制（2026-11-11 先生令）

- 触发：先生 2026-11-11 11:43 截图报障「管理员账户只能绑定 1 台设备……」，并令「取消全部账户的登录设备数量限制」。
- 范围：生产网关 Worker（`gateway`，`https://gateway.xshky.org`）+ ECAS 前端 `AccountMenu`。

## 改动

### Worker（`~/.files/dsh/ecas-gateway/src/worker.js`）

1. `DEVICE_LIMIT = 5` → **0**；`ADMIN_DEVICE_LIMIT = 1` → **0**（0 = 不限）。
2. 登录设备登记处守卫改为 `if (limit > 0 && devices.length >= limit)` —— 上限为 0 时永不拒绝，但仍登记设备（「登录设备」页可见、可踢）。
3. 常量保留并加注释：以后要恢复限制，把数字改回正数即可，代码不用动。

### 前端（`web/frontend/src/components/AccountMenu.tsx`）

- `limit > 0` 时显示「已绑定 x/limit 台」；否则显示「x 台（不限）」。
- 底部说明：不限时改为「设备数量不限（2026-11-11 起），登录过就会登记在下方，可随时移除。」

## 部署

- Worker：`cred-keychain.sh run cf-api-token -- bash -c 'CLOUDFLARE_API_TOKEN="$CRED_VALUE" npx wrangler deploy'`
  - 新版本 **2ba416f5-a4e8-49a2-aefb-437fc5f10eb8**；上一版（回滚点）**bd4c7dd2-8f43-4579-97b4-21b12b97e73c**。
- 前端：`cd web/frontend && pnpm run build` → `rsync -az --delete dist/ ubuntu-super:/opt/ecas/frontend-dist/`
  - 旧包备份：`ubuntu-super:/tmp/frontend-dist-backup-20261111-114824.tgz`
  - 新 chunk：`assets/index-Dcam_xMS.js`（含「设备数量不限」）；`index.html` 已指向新 chunk。

## 验证

- 离线回归（本目录 `node offline-test.mjs`，Node 26，mock KV + ECAS_API）：**17/17 通过**
  - A：admin 台账已有 1 台（原上限 1）+ 新浏览器登录 ⇒ 302、下发新 `dm_dev`、台账 2 台、旧 403 文案消失
  - A2：普通账户台账 7 台（原上限 5）⇒ 302、台账 8 台
  - B–E：2026-11-09 的修复不回退（退出不清 `dm_dev`、同浏览器重登复用 id、踢自己仍清 `dm_dev`）
- 生产冒烟：`/healthz` 200、`/login` 200；未登录根路径仍 401（鉴权不回退）。
- 台账现状：`admin: 1 台已绑定`（`Mac · Safari`，2026-11-09 绑定，占用的正是原名额）。

## 安全权衡（先生知悉）

- 取消台数上限后，账户口令可在更多设备登录（原先 admin 1 台、普通 5 台）。**同一账户同一时间仍只允许一台设备在线**（新会话覆盖旧会话，旧设备自动退出），单点在线策略未变。
- 每次登录仍写 `login.ok` / `login.device_limit` 审计日志；「登录设备」页仍可逐台移除。
- 如需恢复：把 worker.js 的两个常量改回 1/5 再 `wrangler deploy`。

## 回滚

1. Worker：Cloudflare 控制台 → Workers → `gateway` → Deployments，回滚到 `bd4c7dd2-8f43-4579-97b4-21b12b97e73c`；或 `wrangler rollback bd4c7dd2`.
2. 前端：`ssh ubuntu-super 'cd /opt/ecas && rm -rf frontend-dist && tar xzf /tmp/frontend-dist-backup-20261111-114824.tgz'`。
