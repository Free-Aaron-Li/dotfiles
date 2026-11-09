// 离线回归：验证 2026-11-09 设备绑定修复
//  1) 退出登录不再清 dm_dev
//  2) 退出后同一浏览器重登不再被「管理员上限 1 台」拒之门外（先生报障的原始路径）
//  3) 设备满额时的新文案可执行、不再指引「在原设备上退出登录」
import worker from './worker.mjs';

class KVMock {
  constructor() { this.m = new Map(); }
  async get(key, type) {
    if (!this.m.has(key)) return null;
    const v = this.m.get(key);
    return type === 'json' ? JSON.parse(v) : v;
  }
  async put(key, val) { this.m.set(key, String(val)); }
  async delete(key) { this.m.delete(key); }
}

const ACC = { username: 'admin', display_name: '管理员', role: 'admin', disabled: false, se: 1, must_change: false };
const UA = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.2 Safari/605.1.15';

function mkEnv(kv) {
  return {
    ACCOUNTS: kv,
    SESSION_SECRET: 'test-secret-not-real',
    ECAS_TOKEN: 'test-token',
    ECAS_API: {
      async fetch(req) {
        const u = new URL(req.url);
        if (u.pathname.endsWith('/verify')) return Response.json({ ok: true, account: ACC });
        if (u.pathname.endsWith('/internal/accounts/' + ACC.username)) return Response.json({ account: ACC });
        return Response.json({ detail: 'not found' }, { status: 404 });
      },
    },
  };
}

function req(path, { method = 'GET', cookie = '', form = null } = {}) {
  const headers = { accept: 'text/html', 'user-agent': UA, 'cf-connecting-ip': '203.0.113.9' };
  if (cookie) headers.cookie = cookie;
  let body;
  if (form) {
    body = new URLSearchParams(form).toString();
    headers['content-type'] = 'application/x-www-form-urlencoded';
  }
  return new Request('https://gateway.xshky.org' + path, { method, headers, body, redirect: 'manual' });
}

function cookies(res) {
  const out = {};
  for (const c of res.headers.getSetCookie()) {
    const [kv] = c.split(';');
    const i = kv.indexOf('=');
    out[kv.slice(0, i).trim()] = kv.slice(i + 1);
  }
  return out;
}

let fail = 0;
const ok = (name, cond, extra = '') => {
  console.log((cond ? 'PASS  ' : 'FAIL  ') + name + (cond || !extra ? '' : '  ← ' + extra));
  if (!cond) fail++;
};

const env = mkEnv(new KVMock());
const LOGIN = { username: 'admin', password: 'pw-not-real' };

// 线上现场：d:admin 里 1 台 Mac·Safari，s:admin 已无；浏览器 dm_dev 已丢失
const firstId = 'IVktJuqOlS-tP33Q';
await env.ACCOUNTS.put('d:admin', JSON.stringify([{ id: firstId, name: 'Mac · Safari', ip: '203.0.113.9', ua: UA, first: '2026-11-05T00:47:11.367Z', last: '2026-11-05T00:47:11.367Z' }]));

/* ---- A. 现场复现：无 dm_dev + 台账已满 ⇒ 403（修复前就是这个死局） ---- */
const a = await worker.fetch(req('/login', { method: 'POST', form: LOGIN }), env);
const aHtml = await a.text();
ok('A 无设备 cookie + 满额 ⇒ 403', a.status === 403, 'status=' + a.status);
ok('A 新文案点明「名额已被另一台设备占用」', aHtml.includes('名额已被另一台设备占用'));
ok('A 新文案不再叫人「在原设备上退出登录」', !aHtml.includes('在原设备上退出登录'));

/* ---- B. 先生这台浏览器清掉台账后重新登录 ⇒ 绑定成功，拿到 dm_dev ---- */
await env.ACCOUNTS.delete('d:admin');
const b = await worker.fetch(req('/login', { method: 'POST', form: LOGIN }), env);
const bDev = cookies(b)['dm_dev'];
ok('B 台账清空后重登成功（302）', b.status === 302, 'status=' + b.status);
ok('B 下发 dm_dev', !!bDev, 'got=' + bDev);
const bSess = cookies(b)['dm_sess'] || cookies(b)['ecas_sess'] || '';
const dmSessName = Object.keys(cookies(b)).find((k) => k !== 'dm_dev') || '';
const sessCookie = dmSessName ? dmSessName + '=' + cookies(b)[dmSessName] : '';

/* ---- C. 退出登录：只清会话，设备绑定必须留着 ---- */
const c = await worker.fetch(req('/logout', { method: 'POST', cookie: sessCookie + '; dm_dev=' + bDev }), env);
const cSet = c.headers.getSetCookie().join('\n');
ok('C 退出成功（302）', c.status === 302, 'status=' + c.status);
ok('C 退出响应不再删 dm_dev', !/dm_dev=;/.test(cSet), 'set-cookie=' + cSet.replace(/\n/g, ' | '));
const devsAfter = await env.ACCOUNTS.get('d:admin', 'json');
ok('C 台账仍有 1 台且 id 不变', Array.isArray(devsAfter) && devsAfter.length === 1 && devsAfter[0].id === bDev);
ok('C 会话登记已删', (await env.ACCOUNTS.get('s:admin')) === null);

/* ---- D. 原始报障路径：退出后同一浏览器再登录 ⇒ 必须成功，不能又 403 ---- */
const d = await worker.fetch(req('/login', { method: 'POST', cookie: 'dm_dev=' + bDev, form: LOGIN }), env);
ok('D 退出后同浏览器重登成功（不再 403）', d.status === 302, 'status=' + d.status);
ok('D 复用同一设备 id', cookies(d)['dm_dev'] === bDev, 'got=' + cookies(d)['dm_dev']);
const devsD = await env.ACCOUNTS.get('d:admin', 'json');
ok('D 台账没有多出新设备', Array.isArray(devsD) && devsD.length === 1, 'len=' + (devsD || []).length);

/* ---- E. 踢掉自己仍应清 dm_dev（另一路径，不能被顺手改坏） ---- */
const sessDName = Object.keys(cookies(d)).find((k) => k !== 'dm_dev') || '';
const cookieD = sessDName ? sessDName + '=' + cookies(d)[sessDName] + '; dm_dev=' + bDev : '';
const e = await worker.fetch(req('/api/devices/kick', {
  method: 'POST', cookie: cookieD,
  form: { id: bDev },
}), env);
const eSet = e.headers.getSetCookie().join('\n');
ok('E 踢自己仍清 dm_dev', /dm_dev=;/.test(eSet), 'set-cookie=' + eSet.replace(/\n/g, ' | '));
ok('E 踢自己后台账为空', ((await env.ACCOUNTS.get('d:admin', 'json')) || []).length === 0);

console.log(fail === 0 ? '\n全部通过（5 组）' : '\n失败 ' + fail + ' 项');
process.exit(fail === 0 ? 0 : 1);
