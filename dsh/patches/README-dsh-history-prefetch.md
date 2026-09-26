# dsh-history 预取门控补丁（方案 1 + 去重）

## 症状
多工作区同时跑会话时，打开/切换任何会话都停在「载入历史…」，旧记录暂时看不到，等一会儿恢复。

## 根因
`dsh-history` 客户端在**每个会话 dock 挂载时无条件预取该会话的完整历史**
（`src/client/index.ts:237-248` 注释原文：The dock prefetches on mount (every session renders its own dock)），
`fetchFullHistory` 超时 `FETCH_TIMEOUT = 15000` ⇒ 面板可长时间停在 loading 态。会话越大越明显（最大 13MB zstd → 42.8MB / 11,786 行）。

## 改动（3 处 + 1 个去重函数）
1. `src/client/index.ts` / `lib/client.js`：新增 `loadFullHistory()`（module 级 `inflightHistory` 表，同会话请求合并，避免打开面板时 effect1/effect2 双发）。
2. 预取 effect 增加 `if (sessionId === undefined || !open) return`，deps 加 `open`。
3. 三处调用点 `fetchFullHistory(` → `loadFullHistory(`（定义本身不动）。

## 生效
浏览器**刷新页面**即可（宿主按请求读 `lib/client.js`）。若刷新后行为未变，说明宿主内存缓存了客户端包，需要重启 web 宿主 —— 那是先生红线，必须先问。

## 回退
```
cp -p <pkg>/src/client/index.ts.bak-20260926-175358 <pkg>/src/client/index.ts
cp -p <pkg>/lib/client.js.bak-20260926-175358      <pkg>/lib/client.js
```
`<pkg>` = `~/.dsh/profiles/web/node_modules/dsh-history`

## 升级注意
插件被 `dshmarket`/plugin-manager 升级后会覆盖本补丁，需按 `dsh-history-prefetch-gate.diff`（`patch -p1` 于包目录）重施。
