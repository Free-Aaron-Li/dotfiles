# 补丁：dsh-experimental-inspector 与 billion-context 的 fetch accessor 冲突

- 日期：2026-11-17
- 目标包：`@deepseek-ai/dsh-experimental-inspector` **0.2.2-rc.1**
- 补丁文件：`/opt/homebrew/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai/dsh-experimental-inspector/lib/index.js`
- 症状：插件管理页「开发者工具」卡片红色 **异常**，原因
  `inspector: globalThis.fetch is an accessor and cannot be observed safely`；
  宿主日志 `/tmp/dsh-web.log` 有 2 次启动失败栈（`installFetchObserver … index.js:40:63` ← `startInspector … :1876:39`），
  前一行 `dsh: warning: 1 entry did not activate`。

## 根因

1. `billion-context`（ACP 上下文压缩插件）在 profile 里把 `globalThis.fetch` 装成**存取器**：
   `~/.dsh/profiles/web/node_modules/billion-context/dist/agent/{opencode-native,dsh-native}.js`
   里 `Object.defineProperty(globalThis,"fetch",{configurable:true, get:()=>top, set:v2=>{ top = makeChain(v2) }})`，
   其 #1158 自愈逻辑会把第三方后装的 fetch 再套一层——这是压缩链路的关键，不能动。
2. inspector 的 `installFetchObserver()` 只接受**数据属性**：原第 40 行
   `if (descriptor !== void 0 && !("value" in descriptor)) throw new Error("inspector: globalThis.fetch is an accessor and cannot be observed safely");`
   ⇒ 两者结构性冲突（普通 Node 的 `fetch` 是数据属性，所以上游没遇到过）。
3. 排除了「配置关掉 capture」的方案：`captureFetch:false` 会让 DevTools 的 Network 面板失效，
   只是绕过冲突而非修类问题。

## 改动（4 处，均在同一文件）

1. 第 39–42 行：保留 `typeof original !== "function"` 的报错；新增
   `const isAccessor = descriptor !== void 0 && !("value" in descriptor);` 与
   `if (isAccessor && descriptor.configurable === false) throw new Error("inspector: globalThis.fetch is a non-configurable accessor and cannot be observed safely");`，
   并引入 `let downstream = original;`
2. 第 86 行：转发改为 `response = await Reflect.apply(downstream, globalThis, [request]);`（跟随下游是否被替换）。
3. 第 136 行起：为存取器场景构造**协作式存取器**
   - `accessorGet = () => observedFetch`
   - `accessorSet = (value) => { … descriptor.set.call(globalThis, value); downstream = 链上取回的函数 ?? value }`
   - 安装改为三分支：无描述符 → 数据属性；`isAccessor` → `{get: accessorGet, set: accessorSet, enumerable, configurable:true}`；否则保留原描述符换 `value`。
4. 第 165 行起：`stop()` 的识别改为
   `const installed = current !== void 0 && ("value" in current ? current.value === observedFetch : current.get === accessorGet);`
   卸载时按原描述符还原（含存取器）。

## 验证（离线，已执行）

临时副本 `lib/tmp-fetch-observer-test.mjs`（复制 + `export { installFetchObserver }`）与驱动
`lib/tmp-fetch-observer-run.mjs`，覆盖 5 个场景：
存取器式捕获（`fetch/start`、`fetch/response`、`fetch/request-body-end`、`fetch/end` 全部发布，响应体 "pong" 正常）；
安装期间第三方 `globalThis.fetch = fn`（bili setter 只重链一次，观察者采纳替换）；
`stop()` 还原原存取器 getter；数据属性形态安装/还原；不可配置存取器仍按预期抛 `/non-configurable accessor/`。
结果：`ALL SCENARIOS PASSED`。两个临时文件已删除。

## 重施（dsh 升级 / auto_upgrade 会覆盖此文件）

```bash
bash ~/.files/dsh/patches/inspector-fetch-accessor-20261117/apply.sh
```

脚本会核对目标包版本必须为 `0.2.2-rc.1`（版本不符即拒绝，因为整文件复制只对同版本成立），
备份现存 `index.js` 到 `index.js.bak-<时间戳>`，再覆盖。重施后**必须重启宿主**才生效：

```bash
bash ~/.files/dsh/bin/dsh-web-restart.sh "重施 inspector fetch accessor 补丁"
```

## 回滚

```bash
bash ~/.files/dsh/patches/inspector-fetch-accessor-20261117/apply.sh --rollback
```

或用备份恢复（`ls /opt/.../lib/index.js.bak-*` 取最新一份覆盖回去）；
最彻底是重装宿主包（`auto_upgrade`/homebrew 重装即恢复上游原样）。

## 备注

- 宿主启用了 HMR 插件，但 base bundle 的 `root: []` ⇒ 不监听源码，改文件必须重启宿主。
- 重启会打断会话内正在进行的模型请求，故重启动作需先生确认后执行。
