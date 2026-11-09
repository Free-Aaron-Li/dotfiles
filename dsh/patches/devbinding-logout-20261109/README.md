# 修复：管理员账户退出登录后永久锁死（设备绑定上限 1 台）

- 日期：2026-11-09
- 触发：先生报「同一台电脑、同一个浏览器登录仍提示：管理员账户只能绑定 1 台设备……」
- 范围：ECAS 网页网关 Worker（`gateway`，`https://gateway.xshky.org`）+ 运维脚本 `~/.files/dsh/bin/gateway-accounts.sh`
- 改动文件：
  - `~/.files/dsh/ecas-gateway/src/worker.js`
  - `~/.files/dsh/bin/gateway-accounts.sh`

## 根因（代码级自锁）

设备身份 = HttpOnly cookie `dm_dev`（随机 id，400 天）+ KV 台账 `d:<用户名>`（数组）。
`/logout` 原实现：删会话登记 `s:<用户名>`，并用 `Set-Cookie: dm_dev=; Max-Age=0` 把浏览器设备标识也删掉，
同时在台账里**保留**该设备记录（注释写「设备绑定保留」）。

于是 admin（`ADMIN_DEVICE_LIMIT = 1`）退出后：台账仍有 1 条，浏览器却没有 `dm_dev` ⇒
下次登录被判为新设备 ⇒ `devices.length(1) >= limit(1)` ⇒ 403。
而旧 403 文案恰恰写「或在原设备上退出登录」——照做就是把门锁死（先生踩的正是这条）。

线上现场证据：`d:admin` 有 1 条 `Mac · Safari`（first/last 2026-11-05T00:47:11Z），`s:admin` 已不存在。

## 改动

### worker.js（3 处）

1. `/logout`：**不再清 `dm_dev`**，只清会话 cookie 与会话登记；附原因注释。
2. 设备上限 403 文案：改为「管理员账户只能绑定 N 台设备，名额已被另一台设备占用」+
   「请在那台已绑定的设备上登录，于右上角「登录设备」中移除本机或旧设备；那台设备已不可用时，用运维命令清空该账户的设备绑定」。
3. 注释说明旧文案是死路（防止后人改回去）。

### gateway-accounts.sh（新增逃生口，6 处）

- `devices list <用户名>`：直连 Cloudflare KV 列出设备台账。
- `devices clear <用户名>`：清 `d:<用户名>` + `s:<用户名>`（需输入 `yes` 确认）。
- 为什么直连 KV：自锁时管理员自己也登不进网关，只能绕开 Worker；token 走钥匙串 `cf-api-token`（`cred-keychain.sh run`），不进 argv、不回显。
- 新增常量 `CF_ACCOUNT / CF_KV_NS / CF_CRED / CF_KV_URL`（可按环境覆盖），helper `kv_key()` / `cf_kv()`。

## 部署与验证

- 部署：`wrangler deploy`，Worker 版本 **bd4c7dd2-8f43-4579-97b4-21b12b97e73c**（2026-11-09 11:10 本地）。
- 离线回归：`node offline-test.mjs`（Node 26，mock KV + ECAS_API）**15/15 通过**
  - A 无 `dm_dev` + 满额 ⇒ 403 且新文案生效、旧死路文案消失
  - B 清台账后重登 ⇒ 302 且下发 `dm_dev`
  - C 退出 ⇒ 不再删 `dm_dev`、台账保留、`s:admin` 删除
  - D 退出后同浏览器重登 ⇒ 302、复用同一设备 id、台账不增长（原始报障路径）
  - E `/api/devices/kick` 踢自己仍清 `dm_dev`（另一路径未被改坏）
- 生产只读冒烟：`/healthz` 200、`/login` 200（7522B）、`POST /logout`（无会话）302 且 set-cookie 只有 `dm_session=x`、**无** `dm_dev` 删除行。
- `gateway-accounts.sh devices list admin` ⇒ `admin: 0 台已绑定`（KV 已按先生批准清空，等待这台浏览器重新绑定）。

## 相关但未在本次范围

- `gateway-accounts.sh` 的 `ADMIN_USER=xsh` 已过时（`xsh` 账户不存在；现存 admin + ldw/dwf/zcf/xb/pxk/qgb/dds），
  且 `/Volumes/keys/ecas/` 无 admin 明文口令文件 ⇒ 脚本「管理员会话」路径当前不可用，需另行处理。
- 本机隧道 `http://127.0.0.1:18080/health` 不通（000），回归因此走离线 + 生产只读。

## 回滚

见 `ROLLBACK.md`。
