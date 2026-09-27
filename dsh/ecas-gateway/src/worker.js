/**
 * data-monitor 网页网关（Worker 名 `gateway`）—— 把 ubuntu 上的内网页面经 Cloudflare Workers VPC 暴露给访客。
 * 入口：https://gateway.data-monitor.workers.dev （账号 workers.dev 子域 = data-monitor，2026-09-27 先生设）
 * 命名：ECAS 本体是 Qt 程序系统，网页层另用主名 ⇒ 本 Worker 不叫 ecas-gateway；
 *       当前在 `/` 挂载 ECAS「浓度计实时监测」页面，后续新增网页按路径追加白名单（或另建 `<页名>.data-monitor.workers.dev`）。
 *
 * 职责只有两件：
 *   ① 严格的 路径 + 方法 白名单（访客只能碰这个应用自己的静态资源与 API）；
 *   ② 把请求原样中继到 VPC Service `ecas-api`（Host 10.10.10.11:18080，经 outbound-only 隧道，
 *      ubuntu 侧不开任何入站端口）。
 *
 * 本 Worker 不做鉴权：ECAS 自身的 Bearer 令牌闸门照旧生效（令牌只存在访客浏览器里）。
 * 因此本文件里没有任何凭据，也不得写入任何凭据。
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
  ['/api/auth',           ['GET', 'HEAD', 'POST']],   // 值守门状态（无令牌）
  ['/api/health',         ['GET', 'HEAD']],
  ['/api/params',         ['GET', 'HEAD']],
  ['/api/summary',        ['GET', 'HEAD']],
  ['/api/readings',       ['GET', 'HEAD']],
  ['/api/alarms',         ['GET', 'HEAD']],
  ['/api/alarms/config',  ['GET', 'HEAD', 'PUT', 'DELETE']],
  ['/api/alarms/scan',    ['POST']],
  ['/api/export.csv',     ['GET', 'HEAD']],
  ['/ws/readings',        ['GET']],                   // WebSocket 升级
]);

const HOP_BY_HOP = new Set([
  'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization',
  'te', 'trailer', 'transfer-encoding',
]);

const MAX_AUDIENCE_NOTE = 'noindex';

function json(status, body) {
  return new Response(JSON.stringify(body) + '\n', {
    status,
    headers: { 'content-type': 'application/json; charset=utf-8', 'x-robots-tag': MAX_AUDIENCE_NOTE },
  });
}

function allowedByPolicy(path, method, isWs) {
  if (method === 'OPTIONS') return true;                      // 预检，无副作用
  const api = API_ROUTES.get(path);
  if (api) return api.includes(isWs ? 'GET' : method);
  if (method !== 'GET' && method !== 'HEAD') return false;    // 静态资源只读
  if (STATIC_EXACT.has(path)) return true;
  if (path.startsWith('/assets/')) return true;
  const dot = path.lastIndexOf('.');
  return dot > path.lastIndexOf('/') && STATIC_EXT.has(path.slice(dot).toLowerCase());
}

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

    if (!allowedByPolicy(path, method, isWs)) {
      return json(403, { error: 'not allowed', path, method });
    }

    const headers = new Headers();
    for (const [key, value] of request.headers) {
      const k = key.toLowerCase();
      if (k === 'host' || k.startsWith('cf-') || k.startsWith('x-forwarded-')) continue;
      // WebSocket 升级必须保留 `connection: Upgrade`；其余情况剥掉逐跳头
      if (HOP_BY_HOP.has(k) && !(isWs && k === 'connection')) continue;
      headers.set(key, value);
    }

    // WebSocket 升级：Workers 运行时可能在交给 Worker 前就拿掉了 `connection`，
    // 重建请求时必须显式补回，否则源站只看到普通 HTTP（实测表现为源站 404 而非 403）。
    if (isWs) {
      headers.set('connection', 'Upgrade');
      headers.set('upgrade', 'websocket');
    }

    const hasBody = method !== 'GET' && method !== 'HEAD';

    // ⚠️ 目标 VPC Service 是 type=http / http_port 18080。实测（2026-09-27）：
    //    直接把访客 URL 交给 binding 会报
    //    `port_not_open, Requested port not available for target service: ?failed to build target strategy: https?`
    //    ⇒ 上行 URL 显式写成服务号自己的 host:port（Host 头也随之为 10.10.10.11:18080，正是源站期望的）。
    const upstreamUrl = new URL(url.pathname + url.search, 'http://10.10.10.11:18080');

    let upstream;
    try {
      upstream = await env.ECAS_API.fetch(new Request(upstreamUrl.toString(), {
        method,
        headers,
        body: hasBody ? request.body : undefined,
        redirect: 'manual',
      }));
    } catch (err) {
      return json(502, { error: 'vpc fetch failed', detail: String(err && err.message || err) });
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
    out.set('x-robots-tag', MAX_AUDIENCE_NOTE);
    return new Response(upstream.body, {
      status: upstream.status,
      statusText: upstream.statusText,
      headers: out,
    });
  },
};
