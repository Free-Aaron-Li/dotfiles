#!/usr/bin/env node
// obsidian-mcp-proxy.mjs —— 把 Obsidian「Local REST API with MCP」插件的 MCP 端点
// (https://127.0.0.1:27124/mcp/，要求 Bearer apiKey) 暴露成**无需鉴权头**的本地端点
// http://127.0.0.1:27125/mcp/，供 DSH 的 dsh-mcp-client（transport: streamable-http）挂载。
//
// 为什么需要它：DSH 的 cordis.yml / cordis.patch.yml 是明文配置，按 AGENTS.md §5 不得写密钥；
// 而 MCP 客户端只支持静态 headers（`!!js` 只能读 process.env，宿主启动脚本是红线不能改）。
// 于是把密钥留在钥匙串，由本代理在每次请求时注入 Authorization —— 配置里零密钥。
//
// 密钥来源（按序）：OBSIDIAN_API_KEY → 钥匙串服务名 obsidian-local-rest-api → 插件 data.json。
// 只监听 127.0.0.1；上游为自签名 HTTPS，故 rejectUnauthorized: false（仅限本机回环）。
// 纯 Node 内置模块，无第三方依赖；SSE 流式响应原样透传。

import http from 'node:http'
import https from 'node:https'
import { spawnSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import os from 'node:os'
import path from 'node:path'

const PORT = Number(process.env.OBSIDIAN_PROXY_PORT || 27125)
const TARGET = new URL(process.env.OBSIDIAN_MCP_TARGET || 'https://127.0.0.1:27124/mcp/')
const VAULT = process.env.OBSIDIAN_VAULT || path.join(os.homedir(), 'doc', 'obsidian')
const DATA = path.join(VAULT, '.obsidian', 'plugins', 'obsidian-local-rest-api', 'data.json')
const KEY_TTL_MS = 300_000

const HOP = new Set(['host', 'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization',
  'te', 'trailer', 'transfer-encoding', 'upgrade'])

let cached = { key: '', at: 0 }

function fromKeychain() {
  const r = spawnSync('security', ['find-generic-password', '-s', 'obsidian-local-rest-api', '-w'], { encoding: 'utf8' })
  return r.status === 0 ? (r.stdout || '').trim() : ''
}

function fromDataJson() {
  try {
    return String(JSON.parse(readFileSync(DATA, 'utf8')).apiKey || '').trim()
  } catch { return '' }
}

function apiKey() {
  if (process.env.OBSIDIAN_API_KEY) return process.env.OBSIDIAN_API_KEY.trim()
  const now = Date.now()
  if (cached.key && now - cached.at < KEY_TTL_MS) return cached.key
  const key = fromKeychain() || fromDataJson()
  cached = key ? { key, at: now } : { key: '', at: 0 }
  return key
}

function forwardHeaders(raw) {
  const out = {}
  for (const [k, v] of Object.entries(raw)) {
    if (HOP.has(k.toLowerCase()) || k.toLowerCase() === 'authorization') continue
    out[k] = v
  }
  const key = apiKey()
  if (key) out.authorization = `Bearer ${key}`
  else log('warn: 未找到 apiKey（钥匙串 obsidian-local-rest-api 与插件 data.json 都为空）')
  return out
}

function log(...a) {
  process.stdout.write(`[${new Date().toISOString()}] ${a.join(' ')}\n`)
}

const server = http.createServer((req, res) => {
  if (!(req.url || '').startsWith('/mcp')) {
    res.writeHead(404, { 'content-type': 'application/json' })
    res.end(JSON.stringify({ error: 'only /mcp is proxied' }))
    return
  }
  const headers = forwardHeaders(req.headers)
  const upstreamPath = TARGET.pathname + (req.url.includes('?') ? req.url.slice(req.url.indexOf('?')) : '')

  const up = https.request({
    protocol: 'https:',
    hostname: TARGET.hostname,
    port: TARGET.port || 443,
    method: req.method,
    path: upstreamPath,
    headers,
    rejectUnauthorized: false,
  }, (upRes) => {
    const out = {}
    for (const [k, v] of Object.entries(upRes.headers)) {
      if (HOP.has(k.toLowerCase())) continue
      out[k] = v
    }
    // 上游 401 ⇒ 可能需要换 key（轮换后 keychain 已更新），清缓存并原样回传
    if (upRes.statusCode === 401) cached = { key: '', at: 0 }
    res.writeHead(upRes.statusCode || 502, out)
    upRes.pipe(res)
  })

  up.on('error', (err) => {
    log('upstream error:', err.message)
    if (!res.headersSent) {
      res.writeHead(502, { 'content-type': 'application/json' })
      res.end(JSON.stringify({ error: `obsidian-mcp-proxy: ${err.message}` }))
    } else res.destroy(err)
  })

  req.pipe(up)
})

server.on('error', (err) => {
  log('listen error:', err.message)
  process.exit(1)
})

server.listen(PORT, '127.0.0.1', () => {
  log(`obsidian-mcp-proxy listening on http://127.0.0.1:${PORT}/mcp/ -> ${TARGET.href} (vault ${VAULT})`)
  if (!apiKey()) log('warn: 启动时未取到 apiKey，请求会在有 key 后自动补上')
})

for (const sig of ['SIGTERM', 'SIGINT']) {
  process.on(sig, () => { log(`${sig} received, closing`); server.close(() => process.exit(0)) })
}
