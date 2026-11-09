// ECAS 网关 · 封锁桩（2026-10-26 先生令）
//
// 背景：网站只允许先生本人这台 Mac 访问，其他一律禁止。
//   ⇒ 本 Worker 一律返回 403，不再做登录、不再经 VPC 中继到任何后端。
//   真正的访问路径只剩：Mac 本机 launchd SSH 隧道 → http://127.0.0.1:18080
//
// 回滚：把 wrangler.jsonc 的 "main" 改回 "src/worker.js" 后重新 wrangler deploy。
export default {
  async fetch() {
    return new Response('ECAS gateway disabled.\n', {
      status: 403,
      headers: {
        'content-type': 'text/plain; charset=utf-8',
        'cache-control': 'no-store',
        'x-ecas-lockdown': '1',
      },
    });
  },
};
