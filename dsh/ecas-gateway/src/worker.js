/**
 * data-monitor 网页网关（Worker 名 `gateway`）
 * 入口：https://gateway.xshky.org （主入口，先生自有域 xshky.org 的 Worker 自定义域，2026-09-27 绑定；国内可直连）
 *       备用：https://gateway.data-monitor.workers.dev （*.workers.dev 在国内被墙，仅境外/排障用）
 * 命名：ECAS 本体是 Qt 程序系统，网页层另用主名 ⇒ Worker 名 `gateway`；后续新增网页挂在本网关路径下，
 *       一次登录即可服务所有网页（账户层在网关，不在各网页）。
 *
 * 职责：
 *   ① 账户层：账户记录存在 **ECAS 后端的 PostgreSQL**（表 `web_account`，实现在 web/backend/app/accounts.py），
 *      本 Worker 只经 VPC 服务绑定调 `/internal/accounts*`（Bearer ECAS_TOKEN，不走公网）；
 *      会话是自己签的 HMAC-SHA256 cookie（7 天，改密/停用即失效）。
 *      未登录一律拦在门口：网页 → 302 /login，API/WS → 401 JSON。
 *   ② 凭据不外发：浏览器 localStorage 里只有占位符 `ecas_token=account-session`（HTML 注入），
 *      真实后端令牌由本 Worker 转发时注入（HTTP 的 Authorization + WS 的 ?token=）⇒ 令牌不再随页面下发。
 *   ③ 严格的 路径+方法 白名单，其余 403。
 *   ④ 原样中继到 VPC Service `ecas-api`（10.10.10.11:18080，outbound-only 隧道，ubuntu 不开入站端口）。
 *
 * 密钥只来自 wrangler secret（env.SESSION_SECRET / env.ECAS_TOKEN）；本文件不得写入任何凭据。
 * 账户记录（库表 `web_account`）：username / role('admin'|'user') / disabled / must_change /
 *   algo('pbkdf2-sha256') / iter / salt(b64url) / hash(b64url) / se / created_at / last_login_at。
 *   密码哈希**不出库**：本 Worker 只把明文转发给 `/internal/accounts/<u>/verify` 校验，
 *   列表/详情接口不返回 salt/hash。
 *   se = 会话世代：改密/重置/停用 +1 ⇒ 该账户此前发出的 cookie 全部立即失效。
 * KV（binding `ACCOUNTS`）现在**只**存登录限速计数 `rl:<ip>` 与 `rlu:<用户名>`（易失、可丢），
 *   不再存任何账户记录。限速是「双键 + 渐进延迟」：KV 最终一致，延迟那一半不依赖 KV（见 allowedByPolicy 下方的登录限速节）。
 */

// 静态资源：精确路径
const STATIC_EXACT = new Set([
  '/', '/index.html', '/favicon.svg', '/favicon.ico', '/manifest.webmanifest', '/robots.txt',
]);

// 静态资源：按扩展名放行（只用于 GET/HEAD）
const STATIC_EXT = new Set([
  '.js', '.mjs', '.css', '.svg', '.png', '.jpg', '.jpeg', '.gif', '.webp', '.avif', '.ico',
  '.woff', '.woff2', '.ttf', '.otf', '.json', '.map', '.txt', '.webmanifest', '.csv', '.xml',
]);

// 应用 API 精确白名单：路径 -> 允许的方法
const API_ROUTES = new Map([
  ['/healthz',            ['GET', 'HEAD']],
  ['/api/auth',           ['GET', 'HEAD', 'POST']],   // 值守门状态
  ['/api/health',         ['GET', 'HEAD']],
  ['/api/params',         ['GET', 'HEAD']],
  ['/api/summary',        ['GET', 'HEAD']],
  ['/api/readings',       ['GET', 'HEAD']],
  ['/api/alarms',         ['GET', 'HEAD']],
  ['/api/alarms/config',  ['GET', 'HEAD', 'PUT', 'DELETE']],
  ['/api/alarms/scan',    ['POST']],
  ['/api/export.csv',     ['GET', 'HEAD']],
  ['/api/export/shifts',  ['GET', 'HEAD']],           // 按班次导出 Excel（单班 xlsx / 多班 zip）
  ['/api/export/jobs',    ['POST']],                   // 建导出任务（2026-11-16 任务化；状态/下载是只读 GET，走下面的前缀放行）
  ['/api/shifts',         ['GET', 'HEAD']],           // 班次清单（导出前的预览）
  ['/ws/readings',        ['GET']],                   // WebSocket 升级
]);

const HOP_BY_HOP = new Set([
  'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization',
  'te', 'trailer', 'transfer-encoding',
]);

/* ============================ 账户层常量 ============================ */

const SESSION_COOKIE = 'dm_session';
const DEVICE_COOKIE = 'dm_dev';                     // 设备标识（2026-11-04 先生：账户限定设备数、单点在线）
const SESSION_TTL = 7 * 24 * 3600;                  // 秒
const DEVICE_COOKIE_TTL = 400 * 24 * 3600;          // 秒：只要不清理浏览器数据，这台设备就一直算同一台
/* 设备数量上限（2026-11-11 先生令：**取消全部账户的登录设备数量限制**）
   0 = 不限：仍登记设备（「登录设备」页可见/可踢），但不再因台数拒绝登录。
   保留常量是为了以后能按需恢复限制（设回正数即生效，代码不用改）。 */
const DEVICE_LIMIT = 0;
const ADMIN_DEVICE_LIMIT = 0;
const PLACEHOLDER = 'account-session';              // 前端 /^[\x20-\x7e]*$/ 判据下算“有效令牌”
const PBKDF2_ITER = 100000;                         // 记录进 KV(iter)，将来可升级而不破坏旧记录
const LOGIN_MAX_FAIL = 10;
const LOGIN_WINDOW = 15 * 60;                       // 秒
const USER_RE = /^[a-z0-9][a-z0-9._-]{1,31}$/;
const MIN_PW = 8;
const LOCAL_POST = new Set(['/login', '/logout', '/password', '/admin/accounts', '/admin/devices', '/api/devices/kick']);

/* ============================ 基础工具 ============================ */

const enc = new TextEncoder();
const dec = new TextDecoder();

function b64u(bytes) {
  const b = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  let s = '';
  for (let i = 0; i < b.length; i++) s += String.fromCharCode(b[i]);
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}
function unb64u(str) {
  const s = atob(String(str).replace(/-/g, '+').replace(/_/g, '/'));
  const out = new Uint8Array(s.length);
  for (let i = 0; i < s.length; i++) out[i] = s.charCodeAt(i);
  return out;
}
function esc(s) {
  return String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}
function eqConst(a, b) {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}
async function hmac(secret, msg) {
  const key = await crypto.subtle.importKey('raw', enc.encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return b64u(await crypto.subtle.sign('HMAC', key, enc.encode(msg)));
}

function secHeaders(extra) {
  return Object.assign({
    'x-robots-tag': 'noindex, nofollow',
    'referrer-policy': 'no-referrer',
    'x-content-type-options': 'nosniff',
    'x-frame-options': 'DENY',
    // 2026-09-28 安全审查 H-03：正式域名这侧下发 HSTS（旧 IP 入口的 nginx 自签阶段故意不开）。
    // 只钉本机名，不加 includeSubDomains —— gateway.xshky.org 之外还有别的子域，不替它们做决定。
    'strict-transport-security': 'max-age=15552000',
  }, extra || {});
}
function json(status, body) {
  return new Response(JSON.stringify(body) + '\n', {
    status,
    headers: secHeaders({ 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' }),
  });
}
function html(body, status = 200, extra) {
  return new Response(body, {
    status,
    headers: secHeaders(Object.assign({ 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' }, extra || {})),
  });
}
function redirect(location, extra) {
  return new Response(null, {
    status: 302,
    headers: secHeaders(Object.assign({ location, 'cache-control': 'no-store' }, extra || {})),
  });
}
// 需要同时下发多个 Set-Cookie（会话 + 设备）时用这个：Headers.append 才能写出两条
function redirectCookies(location, cookies) {
  const headers = new Headers(secHeaders({ location, 'cache-control': 'no-store' }));
  for (const c of cookies) headers.append('set-cookie', c);
  return new Response(null, { status: 302, headers });
}

/* ==================== 账户存取（走 ECAS 后端数据库） ==================== */
/* 账户的权威存储是 ECAS 后端的 PostgreSQL（表 web_account，见 web/backend/app/accounts.py）：
 *   · 本 Worker **不再**用 KV 存账户；KV 只留登录限速计数；
 *   · 密码哈希不出库 ⇒ 校验/改密都调后端，本 Worker 只转发；
 *   · 只走 VPC 服务绑定（env.ECAS_API）+ **内部令牌**（env.ECAS_INTERNAL_TOKEN，未设则回退
 *     env.ECAS_TOKEN），不经过公网。
 * 后端返回的状态码：401=密码错 / 404=账户不存在 / 409=已存在 / 400=校验不过 / 5xx=后端故障。 */
// ⚠️ VPC binding 必须用**目标服务自己的 host:port**（type=http / http_port 18080）：
//    写成别的域名会报 `port_not_open ... failed to build target strategy`
//    （同下方 /api/* 中继处的实测注释）。故与中继用同一个 origin。
const API_ORIGIN = 'http://10.10.10.11:18080';
const acctPath = (u) => '/internal/accounts/' + encodeURIComponent(String(u || '').trim().toLowerCase());
// M-02（2026-09-28 安全审查）：账号内部接口用**独立的**内部令牌。
// 对外令牌（env.ECAS_TOKEN）要注入到每个访客的 /api/* 请求里，泄露面更大；
// 而内部令牌只在 Worker→后端的服务绑定这条缝里用，泄露不出去 ⇒ 两把分开。
// 未设 ECAS_INTERNAL_TOKEN 时回退到 ECAS_TOKEN（过渡期，后端也会同时接受）。
const internalToken = (env) => env.ECAS_INTERNAL_TOKEN || env.ECAS_TOKEN;

async function apiFetch(env, path, init) {
  const req = new Request(API_ORIGIN + path, Object.assign({}, init || {}, {
    headers: Object.assign({
      'authorization': 'Bearer ' + internalToken(env),
      'content-type': 'application/json',
    }, (init && init.headers) || {}),
  }));
  return env.ECAS_API.fetch(req);
}
async function apiJson(env, path, init) {
  let res;
  try {
    res = await apiFetch(env, path, init);
  } catch (e) {
    console.log('ACCOUNT-API-UNREACHABLE', path, String(e));
    return { status: 0, ok: false, body: { detail: '账户服务不可达（服务绑定/令牌？）' } };
  }
  let body = {};
  try { body = await res.json(); } catch { /* 非 JSON（如 502 HTML）就当空 */ }
  return { status: res.status, ok: res.ok, body: body || {} };
}
function apiError(res) {
  const d = res && res.body && res.body.detail;
  if (typeof d === 'string' && d) return d;
  if (res && res.status === 401) return '用户名或密码不正确';
  if (res && res.status === 0) return '账户服务不可达，请稍后再试';
  return '账户服务出错（HTTP ' + ((res && res.status) || 0) + '）';
}
async function getAccount(env, u) {
  if (!u) return null;
  const r = await apiJson(env, acctPath(u), { method: 'GET' });
  return r.ok && r.body.account ? r.body.account : null;
}
async function listAccounts(env) {
  const r = await apiJson(env, '/internal/accounts', { method: 'GET' });
  return r.ok && Array.isArray(r.body.accounts) ? r.body.accounts : [];
}
/** 登录用：明文密码只在这一次转发里出现，返回后端的原始结果（调用方区分 401 与 5xx）。 */
async function verifyPassword(env, u, password) {
  return apiJson(env, acctPath(u) + '/verify', { method: 'POST', body: JSON.stringify({ password: password }) });
}
async function createAccount(env, username, password, role, mustChange) {
  return apiJson(env, '/internal/accounts', {
    method: 'POST',
    body: JSON.stringify({ username, password, role, must_change: !!mustChange, se: 1 }),
  });
}
async function changePassword(env, u, body) {
  return apiJson(env, acctPath(u) + '/password', { method: 'POST', body: JSON.stringify(body) });
}
async function patchAccount(env, u, patch) {
  return apiJson(env, acctPath(u), { method: 'PATCH', body: JSON.stringify(patch) });
}
async function deleteAccount(env, u) {
  return apiJson(env, acctPath(u), { method: 'DELETE' });
}

/* ============================ 会话 ============================ */

function readCookie(request, name) {
  const raw = request.headers.get('cookie') || '';
  for (const part of raw.split(';')) {
    const i = part.indexOf('=');
    if (i < 0) continue;
    if (part.slice(0, i).trim() === name) return part.slice(i + 1).trim();
  }
  return null;
}
function cookieHeader(value, maxAge) {
  return `${SESSION_COOKIE}=${value}; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=${maxAge}`;
}
// 审计：登录/下线/踢设备/改密都留痕，`npx wrangler tail` 可实时看到，Cloudflare 侧也可查询。
function audit(ev, data) {
  try {
    console.log(JSON.stringify({ t: new Date().toISOString(), ev, ...data }));
  } catch {
    /* 审计不影响主流程 */
  }
}

function newId() {
  return b64u(crypto.getRandomValues(new Uint8Array(12)));
}

/* 设备台账（KV）：`d:<用户名>` = [{ id, name, ip, ua, first, last }]
   设备 = 一个浏览器（靠 HttpOnly cookie `dm_dev` 里的随机 ID 认），清理浏览器数据后算新设备。 */
const devsKey = (u) => 'd:' + u;
const sessKey = (u) => 's:' + u;

async function loadDevices(env, user) {
  const list = await env.ACCOUNTS.get(devsKey(user), 'json');
  return Array.isArray(list) ? list : [];
}
async function saveDevices(env, user, list) {
  await env.ACCOUNTS.put(devsKey(user), JSON.stringify(list));
}
function deviceLabel(ua) {
  const s = String(ua || '');
  const os = /iPhone|iPad|Android|HarmonyOS|Mobile/.test(s) ? '手机'
    : /Macintosh|Mac OS X/.test(s) ? 'Mac'
    : /Windows/.test(s) ? 'Windows'
    : /Linux/.test(s) ? 'Linux' : '未知系统';
  const br = /Edg\//.test(s) ? 'Edge' : /OPR\//.test(s) ? 'Opera' : /Chrome\//.test(s) ? 'Chrome'
    : /Firefox\//.test(s) ? 'Firefox' : /Safari\//.test(s) ? 'Safari' : '浏览器';
  return os + ' · ' + br;
}

async function makeSession(env, acc, sid) {
  const payload = {
    u: acc.username, se: acc.se || 0, sid,
    exp: Math.floor(Date.now() / 1000) + SESSION_TTL,
  };
  const p = b64u(enc.encode(JSON.stringify(payload)));
  return p + '.' + (await hmac(env.SESSION_SECRET, p));
}

/* 返回 { acc, payload } / null。与旧版的区别：除了签名、se，还要与 KV 里的当前会话对得上
   —— 同一账户在新设备登录时会把登记覆盖掉，旧设备的 cookie 就再也验不过（单点在线）。 */
async function verifySession(request, env) {
  const raw = readCookie(request, SESSION_COOKIE);
  if (!raw) return null;
  const dot = raw.lastIndexOf('.');
  if (dot <= 0) return null;
  const p = raw.slice(0, dot);
  if (!eqConst(await hmac(env.SESSION_SECRET, p), raw.slice(dot + 1))) return null;
  let payload;
  try { payload = JSON.parse(dec.decode(unb64u(p))); } catch { return null; }
  if (!payload || typeof payload.u !== 'string' || !payload.exp || !payload.sid) return null;
  if (payload.exp < Math.floor(Date.now() / 1000)) return null;
  const acc = await getAccount(env, payload.u);
  if (!acc || acc.disabled) return null;
  if ((acc.se || 0) !== (payload.se || 0)) return null;   // 改密/重置后旧 cookie 立即失效
  const rec = await env.ACCOUNTS.get(sessKey(payload.u), 'json');
  if (!rec || rec.sid !== payload.sid) return null;       // 被别的设备顶掉 / 已退出
  return { acc, payload };
}

/* ============================ 登录限速 ============================ */

// L-06 加固（2026-09-29）：
//   ① **双键**：`rl:<ip>`（同 IP 撞）＋ `rlu:<用户名>`（同账户被撞）⇒ 换 IP 的分布式爆破也拦得住；
//   ② **渐进延迟**：失败越多回包越慢。CF KV 是**最终一致**的，跨 colo 并发时计数可能不准，
//      而延迟这一半不依赖 KV ⇒ 即便计数漏了，脚本爆破的吞吐也被压到不可用；
//   ③ 任一键到阈值即 429；登录成功清两个键（成功不惩罚）。
//   注意：延迟只在**登录失败**路径上，正常用户首两次失败几乎无感（250ms/500ms）。
const LOGIN_DELAY_STEP_MS = 250;
const LOGIN_DELAY_MAX_MS = 2000;
const sleepMs = (ms) => new Promise((r) => setTimeout(r, ms));

async function rlLoad(env, key) {
  const v = await env.ACCOUNTS.get(key, 'json');
  if (!v || !v.exp || v.exp < Date.now()) return { n: 0, exp: Date.now() + LOGIN_WINDOW * 1000 };
  return v;
}
async function rlBump(env, key, v) {
  v.n = (v.n || 0) + 1;
  await env.ACCOUNTS.put(key, JSON.stringify(v), { expirationTtl: LOGIN_WINDOW });
  return v;
}

/* ============================ 页面 ============================ */

const CSS = `
:root{color-scheme:dark}
*{box-sizing:border-box}
body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#0b0f14;color:#e6edf3;
 font:15px/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif}
.card{width:100%;max-width:380px;margin:24px;padding:26px 24px;border-radius:14px;background:#131a22;border:1px solid #22303c;box-shadow:0 12px 34px rgba(0,0,0,.4)}
.card.wide{max-width:820px;align-self:flex-start}
h1{margin:0 0 4px;font-size:19px;font-weight:600}
h2{margin:22px 0 6px;font-size:15px;font-weight:600;color:#c7d3e0}
p.sub{margin:0 0 16px;font-size:13px;color:#8b9bab}
label{display:block;margin:12px 0 6px;font-size:13px;color:#9fb0c0}
input,select{width:100%;padding:10px 12px;border-radius:9px;border:1px solid #2b3b49;background:#0e151c;color:#e6edf3;font-size:15px}
input:focus,select:focus{outline:none;border-color:#3b82f6}
button{margin-top:16px;width:100%;padding:11px;border:0;border-radius:9px;background:#3b82f6;color:#fff;font-size:15px;font-weight:600;cursor:pointer}
button:hover{background:#2f6fd0}
button.ghost{background:#1c2733;color:#c7d3e0;font-weight:500}
button.ghost:hover{background:#25333f}
button.mini{padding:5px 9px;font-size:12px;width:auto;margin:0 6px 0 0;display:inline-block}
.msg{margin:0 0 14px;padding:9px 12px;border-radius:8px;font-size:13px}
.msg.err{background:#3a1d1f;color:#ffb4b4;border:1px solid #6b2b2f}
.msg.ok{background:#16302a;color:#9ae6c4;border:1px solid #22634f}
.msg.warn{background:#3a301d;color:#ffd7a1;border:1px solid #6b5327}
table{width:100%;border-collapse:collapse;font-size:13px;margin-top:6px}
th,td{text-align:left;padding:7px 6px;border-bottom:1px solid #22303c;vertical-align:middle}
th{color:#8b9bab;font-weight:500}
.foot{margin-top:16px;font-size:12px;color:#6b7d8d;text-align:center}
.row{display:flex;gap:12px}.row>div{flex:1}
.hd{display:flex;align-items:baseline;justify-content:space-between}
.hd form{margin:0}.hd button{margin:0;width:auto;padding:7px 12px;font-size:13px}
a{color:#7cb0f0}

/* ── 管理台外壳（只用在账户管理页；登录 / 改密页仍是居中小卡片）── */
body.admin{display:block;background:#0b0f14}
.top{position:sticky;top:0;z-index:5;display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;
 padding:12px 22px;background:rgba(12,17,23,.94);border-bottom:1px solid #22303c}
.brand{font-size:15px;font-weight:600}
.brand .tag{margin-left:7px;padding:2px 8px;border-radius:999px;background:#1c2733;color:#8b9bab;font-size:11px;font-weight:500}
.top .right{display:flex;align-items:center;gap:10px;flex-wrap:wrap}
.who{font-size:13px;color:#8b9bab}
.top form{margin:0}
.top a{text-decoration:none}
.wrap{width:100%;max-width:1040px;margin:0 auto;padding:20px 22px 44px}
.stats{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:12px;margin-bottom:16px}
.stat{padding:12px 14px;border-radius:12px;background:#131a22;border:1px solid #22303c}
.stat .k{font-size:12px;color:#8b9bab}
.stat .v{margin-top:3px;font-size:22px;font-weight:600;font-variant-numeric:tabular-nums}
.stat.warn .v{color:#ffd7a1}
.stat.bad .v{color:#ffb4b4}
.panel{padding:18px;border-radius:12px;background:#131a22;border:1px solid #22303c}
.sec{margin:22px 0 10px;font-size:14px;color:#9fb0c0;font-weight:600}
.panel h2{margin:0 0 12px}
.cols{display:grid;grid-template-columns:1fr 1fr;gap:16px;margin-top:16px}
@media (max-width:820px){.cols{grid-template-columns:1fr}}
.tblwrap{margin-top:16px;border:1px solid #22303c;border-radius:12px;background:#131a22;overflow:hidden}
table.tbl{margin:0;font-size:13px}
table.tbl th{padding:10px 14px;background:#0f151c;font-size:12px;white-space:nowrap}
table.tbl td{padding:10px 14px}
table.tbl tr:last-child td{border-bottom:0}
table.tbl tbody tr:hover td{background:#161e26}
.mono{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-variant-numeric:tabular-nums}
.pill{display:inline-block;padding:2px 9px;border-radius:999px;font-size:12px;border:1px solid #2b3b49;color:#c7d3e0;background:#1c2733;white-space:nowrap}
.pill.ok{color:#9ae6c4;background:#12271f;border-color:#22634f}
.pill.warn{color:#ffd7a1;background:#2a2418;border-color:#6b5327}
.pill.off{color:#ffb4b4;background:#2a1a1c;border-color:#6b2b2f}
.pill.role{color:#a9c8f5;background:#141f2e;border-color:#2b4568}
.pill.me{margin-left:6px;padding:1px 7px;font-size:11px}
.acts{display:flex;gap:6px;flex-wrap:wrap}
.acts form{margin:0;display:flex;gap:6px;flex-wrap:wrap}
button.btn{width:auto;margin:0;padding:6px 11px;font-size:13px;font-weight:500;border-radius:8px;background:#1c2733;color:#c7d3e0}
button.btn:hover{background:#25333f}
button.btn.primary{background:#3b82f6;color:#fff}
button.btn.primary:hover{background:#2f6fd0}
button.btn.warn{background:#2a2418;color:#ffd7a1;border:1px solid #6b5327}
button.btn.warn:hover{background:#3a301d}
button.btn.danger{background:#2a1a1c;color:#ffb4b4;border:1px solid #6b2b2f}
button.btn.danger:hover{background:#3a1d1f}
.panel label{margin:12px 0 6px}
/* 先生 2026-11-04：表单提交按钮要与上方字段留出间隔（button.btn 的 margin 被重置为 0） */
.panel form button.btn[type='submit']{margin-top:14px}
.panel .row>div{min-width:0}
.hint{margin:10px 0 0;font-size:12px;line-height:1.5;color:#6b7d8d}

/* ── 移动端（先生 2026-11-04：改密页要适配手机）──
   三个坑一起处理：① .card 的 margin 24px 与 width:100% 叠加会横向溢出；
   ② 输入框 15px 会让 iOS 聚焦时自动放大整页（必须 ≥16px）；
   ③ 改密页「新密码 / 再输一遍」是两列 flex，390px 下挤成一团，改单列。 */
@media (max-width:520px){
  /* body 是 flex 容器：改密页有「修改密码」+「退出登录」两张 .card，
     不改方向就会并肩排、各占一半宽，手机上直接横向溢出。 */
  body{flex-direction:column;align-items:stretch;justify-content:flex-start;padding:0}
  /* width:100% 在 flex 列容器里会和 margin 叠加溢出，改 auto（由 stretch 撑满剩余宽度） */
  .card{width:auto;max-width:none;margin:12px;padding:20px 16px;border-radius:12px}
  .card.wide{align-self:stretch}
  .row{flex-direction:column;gap:0}
  input,select,button{font-size:16px}
  input,select{padding:12px}
  button{min-height:46px;padding:12px}
  button.btn{min-height:0;font-size:13px;padding:7px 11px}
  .top{padding:10px 12px}
  .wrap{padding:12px 12px 36px}
  .stats{grid-template-columns:repeat(2,minmax(0,1fr));gap:10px}
  .hd{flex-wrap:wrap;gap:8px}
  .tblwrap{overflow-x:auto;-webkit-overflow-scrolling:touch}
  table.tbl{min-width:600px}
  h1{font-size:18px}
}
`;

function pageHead(title, bodyClass = '') {
  return `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>${esc(title)}</title>
<meta name="robots" content="noindex,nofollow"><link rel="icon" href="/favicon.svg"><style>${CSS}</style></head><body${bodyClass ? ` class="${bodyClass}"` : ''}>`;
}

function pageLogin(msg, type = 'err') {
  return pageHead('登录 · data-monitor') + `
<form class="card" method="post" action="/login">
  <h1>data-monitor 网关</h1>
  <p class="sub">登录后可访问监控网页</p>
  ${msg ? `<p class="msg ${type}">${esc(msg)}</p>` : ''}
  <label for="u">用户名</label>
  <input id="u" name="username" autocomplete="username" autocapitalize="off" autocorrect="off"
         pattern="[a-z0-9]+" required autofocus>
  <label for="p">密码</label>
  <input id="p" name="password" type="password" autocomplete="current-password" required>
  <button type="submit">登录</button>
  <p class="foot">账户由管理员在网关侧创建</p>
</form></body></html>`;
}

function pagePassword(acc, msg, type = 'err') {
  return pageHead('修改密码 · data-monitor') + `
<form class="card" method="post" action="/password">
  <h1>修改密码</h1>
  <p class="sub">当前账户：<b>${esc(acc.username)}</b></p>
  ${acc.must_change ? '<p class="msg warn">这条密码曾在对话中明文出现过，必须先改成新密码才能使用监控网页。</p>' : ''}
  ${msg ? `<p class="msg ${type}">${esc(msg)}</p>` : ''}
  <label for="o">当前密码</label>
  <input id="o" name="old" type="password" autocomplete="current-password" required autofocus>
  <div class="row">
    <div><label for="n">新密码（≥${MIN_PW} 字符）</label>
      <input id="n" name="new" type="password" autocomplete="new-password" required></div>
    <div><label for="c">再输一遍</label>
      <input id="c" name="confirm" type="password" autocomplete="new-password" required></div>
  </div>
  <button type="submit">保存并进入</button>
</form>
<div class="card" style="margin-top:-6px">
  <a class="ghost" href="/logout" style="display:block;text-align:center;text-decoration:none;line-height:46px">退出登录</a>
</div></body></html>`;
}

async function renderAdmin(env, me, accounts, msg, type = 'ok') {
  const devicesByUser = {};
  await Promise.all(accounts.map(async (a) => {
    devicesByUser[a.username] = await loadDevices(env, a.username);
  }));
  return pageAdmin(me, accounts, msg, type, devicesByUser);
}

function pageAdmin(me, accounts, msg, type = 'ok', devicesByUser = {}) {
  const admins = accounts.filter((a) => a.role === 'admin').length;
  const pending = accounts.filter((a) => a.must_change && !a.disabled).length;
  const off = accounts.filter((a) => a.disabled).length;

  const rows = accounts.map((a) => {
    const self = a.username === me.username;
    const state = a.disabled
      ? '<span class="pill off">已停用</span>'
      : a.must_change ? '<span class="pill warn">待改密</span>' : '<span class="pill ok">正常</span>';
    const role = a.role === 'admin' ? '<span class="pill role">管理员</span>' : '<span class="pill">普通</span>';
    return `<tr>
      <td class="mono">${esc(a.username)}${self ? '<span class="pill me">当前账户</span>' : ''}</td>
      <td>${role}</td>
      <td>${state}</td>
      <td class="mono" style="color:#8b9bab" title="${esc(a.created_at || '')}">${esc((a.created_at || '').slice(0, 10) || '—')}</td>
      <td><form method="post" action="/admin/accounts" class="acts">
        <input type="hidden" name="username" value="${esc(a.username)}">
        <button class="btn ${a.disabled ? 'primary' : 'warn'}" name="action" value="${a.disabled ? 'enable' : 'disable'}">${a.disabled ? '启用' : '停用'}</button>
        ${a.disabled ? '' : '<button class="btn" name="action" value="force_change">强制改密</button>'}
        ${self ? '' : `<button class="btn danger" name="action" value="delete" onclick='return confirm("删除账户 ${esc(a.username)}？此操作不可恢复。")'>删除</button>`}
      </form></td></tr>`;
  }).join('');

  const deviceRows = accounts.map((a) => {
    const list = devicesByUser[a.username] || [];
    if (!list.length) {
      return `<tr><td class="mono">${esc(a.username)}</td><td colspan="3" style="color:#8b9bab">无绑定设备</td><td>—</td></tr>`;
    }
    return list.map((d, i) => `<tr>
      ${i === 0 ? `<td class="mono" rowspan="${list.length}">${esc(a.username)}</td>` : ''}
      <td>${esc(d.name || '未知设备')}</td>
      <td class="mono">${esc(d.ip || '—')}</td>
      <td class="mono" style="color:#8b9bab">${esc(String(d.last || d.first || '').slice(0, 16).replace('T', ' ') || '—')}</td>
      <td><form method="post" action="/admin/devices" class="acts">
        <input type="hidden" name="username" value="${esc(a.username)}">
        <input type="hidden" name="id" value="${esc(d.id)}">
        <button class="btn danger" name="action" value="kick">移除</button>
        ${i === 0 ? '<button class="btn warn" name="action" value="clear">全部移除</button>' : ''}
      </form></td></tr>`).join('');
  }).join('');

  return pageHead('账户管理 · data-monitor', 'admin') + `
<header class="top">
  <div class="brand">data-monitor<span class="tag">网关 · 管理台</span></div>
  <div class="right">
    <a class="pill role" href="/">← 进入监控看板</a>
    <span class="who">${esc(me.username)} · 管理员</span>
    <a class="btn" href="/logout" style="text-decoration:none">退出登录</a>
  </div>
</header>
<main class="wrap">
  ${msg ? `<p class="msg ${type}">${esc(msg)}</p>` : ''}
  <div class="stats">
    <div class="stat"><div class="k">账户总数</div><div class="v">${accounts.length}</div></div>
    <div class="stat"><div class="k">管理员</div><div class="v">${admins}</div></div>
    <div class="stat warn"><div class="k">待改密</div><div class="v">${pending}</div></div>
    <div class="stat bad"><div class="k">已停用</div><div class="v">${off}</div></div>
  </div>

  <div class="tblwrap">
    <table class="tbl"><thead><tr><th>用户名</th><th>角色</th><th>状态</th><th>创建</th><th>操作</th></tr></thead>
    <tbody>${rows || '<tr><td colspan="5" style="color:#8b9bab">还没有账户</td></tr>'}</tbody></table>
  </div>

  <h2 class="sec">登录设备（所有账户）</h2>
  <div class="tblwrap">
    <table class="tbl"><thead><tr><th>账户</th><th>设备</th><th>IP</th><th>最近使用</th><th>操作</th></tr></thead>
    <tbody>${deviceRows}</tbody></table>
  </div>

  <div class="cols">
    <section class="panel">
      <h2>新建账户</h2>
      <form method="post" action="/admin/accounts">
        <input type="hidden" name="action" value="create">
        <label for="nu">用户名</label>
        <input id="nu" name="username" autocapitalize="off" autocorrect="off" placeholder="小写字母 / 数字 / . _ -" required>
        <label for="np">初始密码</label>
        <input id="np" name="password" type="password" autocomplete="new-password" placeholder="至少 ${MIN_PW} 个字符" required>
        <div class="row">
          <div><label for="nr">角色</label>
            <select id="nr" name="role"><option value="user">普通</option><option value="admin">管理员</option></select></div>
          <div><label for="nm">首次登录</label>
            <select id="nm" name="must_change"><option value="1">强制改密</option><option value="0">直接可用</option></select></div>
        </div>
        <button class="btn primary" type="submit">创建账户</button>
        <p class="hint">这里创建的账户只写进网关 KV，明文密码不留备份；需要留档的账户请用 gateway-accounts.sh 创建（会双存到钥匙串与 /Volumes/keys）。</p>
      </form>
    </section>

    <section class="panel">
      <h2>重置密码</h2>
      <form method="post" action="/admin/accounts">
        <input type="hidden" name="action" value="reset">
        <label for="ru">用户名</label>
        <input id="ru" name="username" autocapitalize="off" placeholder="要重置哪个账户" required>
        <label for="rp">新密码</label>
        <input id="rp" name="password" type="password" autocomplete="new-password" placeholder="至少 ${MIN_PW} 个字符" required>
        <button class="btn primary" type="submit">重置并强制改密</button>
        <p class="hint">重置会把会话世代 +1，该账户已发出的登录 cookie 立即失效。</p>
      </form>
    </section>
  </div>

  <p class="foot">停用 / 重置 / 强制改密都会让该账户已发出的登录 cookie 立即失效；不能停用或删除自己正在使用的账户。</p>
</main></body></html>`;
}

const FAVICON = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" rx="7" fill="#0e151c"/><path d="M5 21l4-9 4 6 3-4 3 7 4-11 4 11" fill="none" stroke="#3b82f6" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/></svg>';

/* ============================ 转发白名单 ============================ */

// 绝不外发的内部前缀（后端 `/internal/*` 只走 VPC 服务绑定，公网一律拒）
const API_BLOCK_PREFIX = ['/internal/'];

// WebSocket 升级必须**逐条登记**：`API_ROUTES` 里的 `['GET']` 无法区分「HTTP GET 接口」与
// 「允许升级的 WS 路径」——沿用 `isWs ? 'GET' : method` 会让**任何 GET 接口**都接受 Upgrade
// （2026-09-29 离线回归抓到）。后端目前只有一个 WS 端点：
// `web/backend/app/main.py:674` `@app.websocket("/ws/readings")`。
const WS_ROUTES = new Set(['/ws/readings']);

/**
 * 路径 + 方法 转发策略（2026-09-29 起「只读免维护」）：
 *   ① WebSocket 升级只认 `WS_ROUTES` 白名单（升级后不再回到本函数 ⇒ fail-closed）；
 *   ② 精确表 `API_ROUTES` 命中 ⇒ 按表内方法（写方法必须显式登记）；
 *   ③ `/api/` 前缀下的**只读** GET/HEAD 直接放行 ⇒ 后端新增只读接口时**不必改本文件、不必重新部署**，
 *      根治 2026-09-29 那次「新接口没同步白名单 ⇒ 403」的故障模式；
 *   ④ 其余按静态资源规则（只读 + 扩展名白名单）。
 * 不变式：**写方法（POST/PUT/PATCH/DELETE）永远要显式登记** ⇒ 忘记同步时是 403（安全失败），
 *         而不是被静默放行；`/internal/*` 连只读也永不外发。
 */
function allowedByPolicy(path, method, isWs) {
  for (const p of API_BLOCK_PREFIX) if (path.startsWith(p)) return false;
  if (isWs) return WS_ROUTES.has(path);                       // WS 只认显式白名单
  const api = API_ROUTES.get(path);
  if (api) return api.includes(method);
  const readOnly = method === 'GET' || method === 'HEAD';
  if (readOnly && path.startsWith('/api/')) return true;      // 只读接口免维护
  if (!readOnly) return false;                                // 静态资源只读
  if (STATIC_EXACT.has(path)) return true;
  if (path.startsWith('/assets/')) return true;
  const dot = path.lastIndexOf('.');
  return dot > path.lastIndexOf('/') && STATIC_EXT.has(path.slice(dot).toLowerCase());
}

// 前端把令牌存在 localStorage.ecas_token；这里预置占位符 ⇒ 前端照常发请求，真实令牌由网关注入
function injectPlaceholder(body) {
  const tag = `<script>try{localStorage.setItem("ecas_token",${JSON.stringify(PLACEHOLDER)})}catch(e){}</script>`;
  return /<\/head>/i.test(body) ? body.replace(/<\/head>/i, tag + '</head>') : tag + body;
}

/* ============================ 入口 ============================ */

export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    let path;
    try {
      path = decodeURIComponent(url.pathname);
    } catch {
      return json(400, { error: 'bad path' });
    }
    if (path.includes('..') || path.includes('\\') || /[\u0000-\u001f\u007f]/.test(path)) {
      return json(400, { error: 'bad path' });
    }

    const method = request.method.toUpperCase();
    const isWs = (request.headers.get('upgrade') || '').toLowerCase() === 'websocket';
    const accept = request.headers.get('accept') || '';
    const wantsHtml = accept.includes('text/html');
    const ip = request.headers.get('cf-connecting-ip') || '0.0.0.0';

    if (method === 'OPTIONS') {
      return new Response(null, { status: 204, headers: secHeaders({ allow: 'GET, HEAD, POST, PUT, DELETE, OPTIONS' }) });
    }
    if (path === '/healthz') return json(200, { ok: true, gateway: 'gateway', ts: new Date().toISOString() });
    if (path === '/favicon.svg') {
      return new Response(FAVICON, { status: 200, headers: secHeaders({ 'content-type': 'image/svg+xml', 'cache-control': 'public, max-age=86400' }) });
    }

    // 表单 POST 的 CSRF 兜底：Origin 同源 + Sec-Fetch-Site 非跨站
    // ⚠️ 沙箱化/不透明来源（<iframe sandbox>、扩展、隐私模式等）会把 Origin 发成字符串 "null"，
    //    那不是「跨站」而是「来源不明」——不能一律 403（2026-09-27 先生登录时踩到）。
    //    真正的跨站防御由下面 Sec-Fetch-Site 兜住；会话 cookie 另有 SameSite=Lax + Secure。
    if (method === 'POST' && LOCAL_POST.has(path)) {
      const o = request.headers.get('origin');
      const sfs = request.headers.get('sec-fetch-site');
      if (o && o !== 'null' && o !== url.origin) {
        return json(403, { error: 'bad origin', detail: { got: o, want: url.origin } });
      }
      if (sfs === 'cross-site') return json(403, { error: 'cross-site request blocked' });
    }

    /* ---------- 公开：登录 ---------- */
    if (path === '/login') {
      const cur = await verifySession(request, env);
      if (method === 'GET' || method === 'HEAD') {
        if (cur) return redirect(cur.acc.must_change ? '/password' : '/');
        return html(pageLogin(url.searchParams.get('m') || ''));
      }
      if (method !== 'POST') return json(405, { error: 'method not allowed' });

      const form = await request.formData();
      // NFKC 归一：中文输入法/全角状态打出的 ｘｓｈ 会被折成 xsh，避免「用户名或密码不正确」的无谓误判
      const username = String(form.get('username') || '').normalize('NFKC').trim().toLowerCase();
      const password = String(form.get('password') || '');

      // 双键限速（L-06 加固）：IP 键总是记；用户名键只在格式合法时记，免得垃圾用户名灌满 KV
      const ipKey = 'rl:' + ip;
      const userKey = USER_RE.test(username) ? 'rlu:' + username : null;
      const ipRl = await rlLoad(env, ipKey);
      const userRl = userKey ? await rlLoad(env, userKey) : { n: 0 };
      if (ipRl.n >= LOGIN_MAX_FAIL || userRl.n >= LOGIN_MAX_FAIL) {
        return html(pageLogin('失败次数过多，请 15 分钟后再试'), 429);
      }

      const vr = await verifyPassword(env, username, password);
      if (!vr.ok && vr.status !== 401 && vr.status !== 404) {
        console.log('LOGIN-UPSTREAM-FAIL', JSON.stringify({ user: username, status: vr.status }));
        return html(pageLogin('账户服务暂时不可用，请稍后再试'), 503);
      }
      const acc = vr.ok ? vr.body.account : null;
      if (!acc || acc.disabled) {
        const bumped = await rlBump(env, ipKey, ipRl);
        if (userKey) await rlBump(env, userKey, userRl);
        // 仅记用户名与输入特征（绝不记密码），便于 wrangler tail 定位浏览器侧输入问题
        console.log('LOGIN-FAIL', JSON.stringify({ user: username, len: password.length, n: bumped.n || 0,
          nonascii: /[^\x20-\x7e]/.test(password), ua: String(request.headers.get('user-agent') || '').slice(0, 70) }));
        audit('login.fail', { user: username, ip, ua: String(request.headers.get('user-agent') || '').slice(0, 60) });
        // 渐进延迟：不依赖 KV ⇒ 即使跨 colo 计数漏了，也把脚本爆破的吞吐压到不可用
        await sleepMs(Math.min(LOGIN_DELAY_MAX_MS, LOGIN_DELAY_STEP_MS * (bumped.n || 1)));
        return html(pageLogin('用户名或密码不正确'), 401);
      }
      try {
        await env.ACCOUNTS.delete(ipKey);
        if (userKey) await env.ACCOUNTS.delete(userKey);
      } catch { /* 限速键过期即等价 */ }

      /* ---- 设备登记（2026-11-04 先生）：普通账户 5 台、admin 1 台 ---- */
      const ua = String(request.headers.get('user-agent') || '');
      const limit = acc.role === 'admin' ? ADMIN_DEVICE_LIMIT : DEVICE_LIMIT;
      const devices = await loadDevices(env, acc.username);
      let devId = readCookie(request, DEVICE_COOKIE);
      let dev = devices.find((d) => d && d.id === devId) || null;
      const nowIso = new Date().toISOString();
      if (!dev) {
        if (limit > 0 && devices.length >= limit) {
          audit('login.device_limit', { user: acc.username, role: acc.role, bound: devices.length, limit, ip });
          const who = acc.role === 'admin'
            ? `管理员账户只能绑定 ${limit} 台设备，名额已被另一台设备占用`
            : `该账户已绑定 ${devices.length} 台设备（上限 ${limit} 台）`;
          // 旧文案叫人「在原设备上退出登录」⇒ 那一步会把设备 cookie 删掉，直接锁死；改成可执行的指引。
          return html(pageLogin(`${who}。请在那台已绑定的设备上登录，于右上角「登录设备」中移除本机或旧设备；那台设备已不可用时，用运维命令清空该账户的设备绑定`), 403);
        }
        devId = newId();
        dev = { id: devId, name: deviceLabel(ua), ip, ua: ua.slice(0, 140), first: nowIso, last: nowIso };
        devices.push(dev);
      } else {
        dev.last = nowIso;
        dev.ip = ip;
        dev.ua = ua.slice(0, 140);
        dev.name = dev.name || deviceLabel(ua);
      }
      await saveDevices(env, acc.username, devices);

      // 单点在线：新会话覆盖登记，旧设备的 cookie 立刻验不过（页面上会提示「已在其他设备登录」）
      const sid = newId();
      await env.ACCOUNTS.put(
        sessKey(acc.username),
        JSON.stringify({ sid, dev: devId, ip, ua: ua.slice(0, 140), start: nowIso }),
        { expirationTtl: SESSION_TTL },
      );

      const cookie = cookieHeader(await makeSession(env, acc, sid), SESSION_TTL);
      const devCookie = `${DEVICE_COOKIE}=${devId}; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=${DEVICE_COOKIE_TTL}`;
      audit('login.ok', { user: acc.username, name: acc.display_name || '', role: acc.role, dev: devId,
        devName: dev.name, ip, mustChange: !!acc.must_change });
      // 先生 2026-11-04：登录成功不要弹提示，直接进页面；只有强制改密才跳改密页（也不加提示语）
      const q = acc.must_change ? '/password' : '/';
      return redirectCookies(q, [cookie, devCookie]);
    }

    if (path === '/logout') {
      if (method !== 'POST' && method !== 'GET') return json(405, { error: 'method not allowed' });
      // 必须把 POST 的请求体读完：表单提交后直接 302 而请求体未消费，部分浏览器（Safari）
      // 会把它当成连接被复位，页面显示「无法打开网页」，刷新一下才进登录页（先生 2026-11-05 报障）。
      if (method === 'POST') { try { await request.text(); } catch { /* 读不到也要继续退出 */ } }
      // 退出时把服务端登记也删掉（否则同一 sid 还能用），会话 cookie 立即作废。
      // ⚠️ 2026-11-09 修（先生报「同一台电脑 / 同一浏览器仍提示设备上限」）：**不再清 `dm_dev`**。
      //    设备 = 一个浏览器，绑定必须跨登录保留。旧实现「清 cookie、留台账」会让 admin
      //    （上限 1 台）退出后永久锁死：浏览器丢了设备标识 ⇒ 每次登录都被判成新设备 ⇒
      //    1 >= 1 ⇒ 403，而旧提示语恰恰叫「在原设备上退出登录」，照做就是把门锁死。
      const gone = await verifySession(request, env);
      if (gone) {
        try { await env.ACCOUNTS.delete(sessKey(gone.acc.username)); } catch { /* 过期即等价 */ }
      }
      return redirectCookies('/login?m=' + encodeURIComponent('已退出登录'), [cookieHeader('x', 0)]);
    }

    /* ---------- 以下都需要会话 ---------- */
    const session = await verifySession(request, env);
    const sess = session ? session.acc : null;
    if (!sess) {
      // 带着会话 cookie 却验不过 ⇒ 多半是同一账户在另一台设备登录把这里顶掉了
      const had = readCookie(request, SESSION_COOKIE);
      const msg = had ? '您的账号已在另一台设备登录，本设备已被强制退出' : '';
      if (isWs || !wantsHtml) {
        if (had) audit('session.revoked', { ip, path, ua: String(request.headers.get('user-agent') || '').slice(0, 60) });
      return json(401, { error: had ? 'revoked' : 'unauthorized', login: '/login', message: msg });
      }
      return redirect('/login' + (msg ? '?m=' + encodeURIComponent(msg) : ''));
    }
    const curDevId = readCookie(request, DEVICE_COOKIE) || (session.payload && session.payload.dev) || '';

    if (path === '/api/session') {
      if (method !== 'GET') return json(405, { error: 'method not allowed' });
      const devices = await loadDevices(env, sess.username);
      const limit = sess.role === 'admin' ? ADMIN_DEVICE_LIMIT : DEVICE_LIMIT;
      return json(200, {
        user: sess.username,
        name: sess.display_name || '',
        role: sess.role,
        must_change: !!sess.must_change,
        device: curDevId,
        limit,
        devices: devices.map((d) => ({
          id: d.id, name: d.name || '', ip: d.ip || '', first: d.first || '', last: d.last || '',
          current: d.id === curDevId,
        })),
      });
    }

    /* ---------- 登录设备管理（只动自己账户下的设备） ---------- */
    if (path === '/api/devices/kick') {
      if (method !== 'POST') return json(405, { error: 'method not allowed' });
      let target = '';
      // 前端发 JSON；也兼容表单提交（clone 一份，避免 json() 失败时把 body 读空）
      try {
        const body = await request.clone().json();
        target = String((body && body.id) || '');
      } catch {
        target = '';
      }
      if (!target) {
        const form = await request.formData().catch(() => null);
        target = String((form && form.get('id')) || '');
      }
      if (!target) return json(400, { error: 'missing device id' });
      const devices = await loadDevices(env, sess.username);
      const keep = devices.filter((d) => d && d.id !== target);
      if (keep.length === devices.length) return json(404, { error: 'device not found' });
      await saveDevices(env, sess.username, keep);
      audit('device.kick', { user: sess.username, target, self: target === curDevId, left: keep.length, ip });
      // 踢的正是当前设备 ⇒ 连同服务端会话一起注销
      if (target === curDevId) {
        try { await env.ACCOUNTS.delete(sessKey(sess.username)); } catch { /* 过期即等价 */ }
        return redirectCookies('/login?m=' + encodeURIComponent('本设备已从账户中移除，请重新登录'), [
          cookieHeader('x', 0),
          `${DEVICE_COOKIE}=; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=0`,
        ]);
      }
      return json(200, { ok: true, devices: keep.map((d) => ({ id: d.id, name: d.name || '', ip: d.ip || '', first: d.first || '', last: d.last || '', current: d.id === curDevId })) });
    }

    if (path === '/password') {
      if (method === 'GET' || method === 'HEAD') {
        const note = new URL(request.url).searchParams.get('m') || '';
        return html(pagePassword(sess, note, 'ok'));
      }
      if (method !== 'POST') return json(405, { error: 'method not allowed' });
      const form = await request.formData();
      const oldPw = String(form.get('old') || '');
      const newPw = String(form.get('new') || '');
      const confirm = String(form.get('confirm') || '');
      const vold = await verifyPassword(env, sess.username, oldPw);
      if (!vold.ok && vold.status !== 401 && vold.status !== 404) {
        return html(pagePassword(sess, '账户服务暂时不可用，请稍后再试'), 503);
      }
      if (!vold.ok) return html(pagePassword(sess, '当前密码不正确'), 401);
      if (newPw.length < MIN_PW) return html(pagePassword(sess, `新密码至少 ${MIN_PW} 个字符`), 400);
      if (newPw !== confirm) return html(pagePassword(sess, '两次输入的新密码不一致'), 400);
      if (newPw === oldPw) return html(pagePassword(sess, '新密码不能与当前密码相同'), 400);
      audit('password.change', { user: sess.username, ip });
      const pr = await changePassword(env, sess.username, { new_password: newPw, must_change: false });
      if (!pr.ok) return html(pagePassword(sess, apiError(pr)), 400);
      const updated = pr.body.account;   // 后端已 se+1，下面据此重签 cookie
      const sidKeep = (session && session.payload && session.payload.sid) || newId();
      await env.ACCOUNTS.put(
        sessKey(updated.username),
        JSON.stringify({ sid: sidKeep, dev: curDevId, ip, ua: String(request.headers.get('user-agent') || '').slice(0, 140), start: new Date().toISOString() }),
        { expirationTtl: SESSION_TTL },
      );
      return redirect('/', { 'set-cookie': cookieHeader(await makeSession(env, updated, sidKeep), SESSION_TTL) });
    }

    /* ---------- 账户管理（仅管理员） ---------- */
    if (path === '/admin' || path === '/admin/accounts' || path === '/admin/accounts.json') {
      if (sess.role !== 'admin') return json(403, { error: 'admin only' });
      const all = await listAccounts(env);

      if (path === '/admin' && (method === 'GET' || method === 'HEAD')) {
        return html(await renderAdmin(env, sess, all, url.searchParams.get('m') || ''));
      }
      // 机器可读清单：给本地 CLI（gateway-accounts.sh）用，只认管理员会话
      if (path === '/admin/accounts.json' && (method === 'GET' || method === 'HEAD')) {
        return json(200, { accounts: all });
      }
      if (path !== '/admin/accounts' || method !== 'POST') return json(405, { error: 'method not allowed' });

      const form = await request.formData();
      const action = String(form.get('action') || '');
      const username = String(form.get('username') || '').trim().toLowerCase();
      const target = await getAccount(env, username);

      if (action === 'create') {
        const password = String(form.get('password') || '');
        const role = String(form.get('role') || 'user');
        const mustChange = String(form.get('must_change') || '0') === '1';
        if (!USER_RE.test(username)) return html(await renderAdmin(env, sess, all, '用户名不合法：2–32 位小写字母/数字/._-，须以字母或数字开头', 'err'), 400);
        if (target) return html(await renderAdmin(env, sess, all, `账户 ${username} 已存在`, 'err'), 409);
        if (password.length < MIN_PW) return html(await renderAdmin(env, sess, all, `初始密码至少 ${MIN_PW} 个字符`, 'err'), 400);
        const cr = await createAccount(env, username, password, role, mustChange);
        if (!cr.ok) return html(await renderAdmin(env, sess, all, apiError(cr), 'err'), cr.status === 409 ? 409 : 400);
        return redirect('/admin?m=' + encodeURIComponent(`已创建账户 ${username}`));
      }

      if (!target) return html(await renderAdmin(env, sess, all, `账户 ${username} 不存在`, 'err'), 404);
      if (username === sess.username && (action === 'disable' || action === 'delete')) {
        return html(await renderAdmin(env, sess, all, '不能停用或删除自己正在使用的账户', 'err'), 400);
      }

      if (action === 'disable' || action === 'enable') {
        const disabled = action === 'disable';
        const r = await patchAccount(env, username, { disabled });   // 停用同时 se+1，踢掉既有会话
        if (!r.ok) return html(await renderAdmin(env, sess, all, apiError(r), 'err'), 400);
        return redirect('/admin?m=' + encodeURIComponent(`已${disabled ? '停用' : '启用'} ${username}`));
      }
      if (action === 'force_change') {
        const r = await patchAccount(env, username, { must_change: true });
        if (!r.ok) return html(await renderAdmin(env, sess, all, apiError(r), 'err'), 400);
        return redirect('/admin?m=' + encodeURIComponent(`${username} 下次登录须改密`));
      }
      if (action === 'reset') {
        const password = String(form.get('password') || '');
        if (password.length < MIN_PW) return html(await renderAdmin(env, sess, all, `新密码至少 ${MIN_PW} 个字符`, 'err'), 400);
        // must_change 默认 1（网页重置后首登改密）；CLI 的 passwd 传 0 = 不强制
        const mustChange = String(form.get('must_change') ?? '1') === '1';
        const r = await changePassword(env, username, { new_password: password, must_change: mustChange });
        if (!r.ok) return html(await renderAdmin(env, sess, all, apiError(r), 'err'), 400);
        return redirect('/admin?m=' + encodeURIComponent(`已重置 ${username} 的密码`));
      }
      if (action === 'delete') {
        const r = await deleteAccount(env, username);
        if (!r.ok) return html(await renderAdmin(env, sess, all, apiError(r), 'err'), 400);
        return redirect('/admin?m=' + encodeURIComponent(`已删除账户 ${username}`));
      }
      return json(400, { error: 'unknown action' });
    }

    /* ---------- 管理台：跨账户管理登录设备（2026-11-04 先生要求） ---------- */
    if (path === '/admin/devices' && method === 'POST') {
      const form = await request.formData();
      const action = String(form.get('action') || 'kick');
      const username = String(form.get('username') || '').trim().toLowerCase();
      const id = String(form.get('id') || '');
      if (!USER_RE.test(username)) return json(400, { error: 'bad username' });
      const target = await getAccount(env, username);
      if (!target) return json(404, { error: 'account not found' });

      const before = await loadDevices(env, username);
      const after = action === 'clear' ? [] : before.filter((d) => d.id !== id);
      if (action !== 'clear' && before.length === after.length) {
        return redirect('/admin?m=' + encodeURIComponent(`设备不存在或已移除`));
      }
      await saveDevices(env, username, after);
      // 被移除的正是该账户当前会话所在的设备 ⇒ 让它的会话立即失效（等于强制下线）
      const reg = await env.ACCOUNTS.get(sessKey(username), 'json');
      if (reg && (action === 'clear' || reg.dev === id)) {
        await env.ACCOUNTS.delete(sessKey(username));
      }
      const removed = before.length - after.length;
      audit('device.kick', { by: sess.username, user: username, removed, action, ip });
      return redirect('/admin?m=' + encodeURIComponent(`已移除 ${username} 的 ${removed} 台设备`));
    }

    /* ---------- 首次登录强制改密：其余路径一律挡住 ---------- */
    if (sess.must_change) {
      if (isWs || !wantsHtml) return json(403, { error: 'must change password', password_url: '/password' });
      return redirect('/password');
    }

    /* ---------- 转发到 ECAS（白名单 + 令牌注入） ---------- */
    if (!allowedByPolicy(path, method, isWs)) {
      return json(403, { error: 'not allowed', path, method });
    }

    const headers = new Headers();
    for (const [key, value] of request.headers) {
      const k = key.toLowerCase();
      if (k === 'host' || k.startsWith('cf-') || k.startsWith('x-forwarded-')) continue;
      if (k === 'authorization') continue;                       // 访客令牌作废，改为注入后端令牌
      if (HOP_BY_HOP.has(k) && !(isWs && k === 'connection')) continue;
      headers.set(key, value);
    }
    headers.set('authorization', 'Bearer ' + env.ECAS_TOKEN);

    if (isWs) {
      headers.set('connection', 'Upgrade');
      headers.set('upgrade', 'websocket');
    }

    const hasBody = method !== 'GET' && method !== 'HEAD';

    // ⚠️ 目标 VPC Service 是 type=http / http_port 18080。实测（2026-09-27）：
    //    直接把访客 URL 交给 binding 会报
    //    `port_not_open, Requested port not available for target service: ?failed to build target strategy: https?`
    //    ⇒ 上行 URL 显式写成服务号自己的 host:port。
    const upstreamUrl = new URL(path + url.search, 'http://10.10.10.11:18080');
    if (path === '/ws/readings') upstreamUrl.searchParams.set('token', env.ECAS_TOKEN);   // WS 的令牌走查询串

    let upstream;
    try {
      upstream = await env.ECAS_API.fetch(new Request(upstreamUrl.toString(), {
        method,
        headers,
        body: hasBody ? request.body : undefined,
        redirect: 'manual',
      }));
    } catch (err) {
      return json(502, { error: 'vpc fetch failed', detail: String((err && err.message) || err) });
    }

    // WebSocket：在访客与源站 socket 之间双向转发
    if (upstream.webSocket || upstream.status === 101) {
      if (!upstream.webSocket) {
        return json(502, { error: 'upstream 101 without webSocket handle (WS through VPC unsupported?)' });
      }
      const pair = new WebSocketPair();
      const client = pair[0];
      const server = pair[1];
      server.accept();
      upstream.webSocket.accept();
      upstream.webSocket.addEventListener('message', (event) => {
        try { server.send(event.data); } catch { /* 对端已关 */ }
      });
      upstream.webSocket.addEventListener('close', (event) => {
        try { server.close(event.code, event.reason); } catch { /* 已关 */ }
      });
      server.addEventListener('message', (event) => {
        try { upstream.webSocket.send(event.data); } catch { /* 对端已关 */ }
      });
      server.addEventListener('close', (event) => {
        try { upstream.webSocket.close(event.code, event.reason); } catch { /* 已关 */ }
      });
      return new Response(null, { status: 101, webSocket: client });
    }

    const out = new Headers(upstream.headers);
    for (const hop of HOP_BY_HOP) out.delete(hop);
    for (const [k, v] of Object.entries(secHeaders())) out.set(k, v);

    // SPA 入口页：注入占位符，让前端“令牌闸门”直接放行（真实令牌由网关注入）
    const ctype = out.get('content-type') || '';
    if (ctype.includes('text/html')) {
      const body = injectPlaceholder(await upstream.text());
      out.delete('content-length');
      out.set('cache-control', 'no-store');
      return new Response(body, { status: upstream.status, headers: out });
    }

    return new Response(upstream.body, {
      status: upstream.status,
      statusText: upstream.statusText,
      headers: out,
    });
  },
};
