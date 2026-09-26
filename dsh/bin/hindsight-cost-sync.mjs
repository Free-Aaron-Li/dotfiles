#!/usr/bin/env node
/**
 * hindsight-cost-sync.mjs — 把 Hindsight daemon 侧（云端 DeepSeek）用量并入 dsh-cost-meter 账本。
 * 先生 2026-09-26 批准（方案 A）。
 *
 * 【为什么需要】
 *   dsh-cost-meter 的唯一计费入口是宿主事件 `ctx.on('llm/stream')`（插件 lib/index.js:2954），
 *   其 README.zh-CN.md:410 亲口写明边界：「记忆等插件若直接请求外部 API、未向宿主上报 usage，
 *   本插件无法统计该部分消耗」。Hindsight 的花费是本地 Python daemon 直连 DeepSeek 花的，
 *   全程不经过 harness ⇒ 插件天生看不到。
 *
 * 【怎么接进去】用插件自己的跨进程契约写账本，不改插件源码一行：
 *   withLedgerLock(path) → readLedger(path) → applyAccount(state, entry) → writeLedger(path, state)
 *   四个函数全部是 dsh-cost-meter 的公开导出（lib/ledger-persistence.js:13 / :57 / :86 / :69）。
 *   插件自己的落盘走同一把锁 + 三方重基合并（lib/store.js:2119-2136 → mergeLedger，
 *   lib/ledger-persistence.js:127 mergeDays: totals = disk + local − base），
 *   所以外部写入不会被覆盖，而是被正确 rebase 保留。
 *
 * 【口径】与 ~/.dsh/AGENTS.md §1、hindsight-token-cap-guard.py 完全一致：
 *   provider=deepseek 且 status=success 的成功调用；
 *   非缓存输入 ¥2.0/M、缓存读 ¥0.5/M、输出 ¥8.0/M（PIN/PCACHE/POUT）；
 *   values.input 记「非缓存输入」（与插件自身 input/cacheRead 的拆分一致）。
 *
 * 【收敛式幂等 —— 不存调用 id、不需要水位线】
 *   每个 (日期 × bank) 的目标值 = daemon 自报累计；账本里已有的 =
 *   days[date].byProviderModel['hindsight:<bank>']。每次只补「差值」⇒
 *   丢写会自愈、插件清空历史会自动重建、重复运行不会重复计账、调用记录被服务端裁剪也不会倒扣。
 *
 * 【providerKey 固定前缀 `hindsight:`】守卫据此把外部源从 harness 花费里减掉
 *   （hindsight-token-cap-guard.py harness_today()），从而 §1 的 1.5× 比值口径不变。
 *
 * 用法：hindsight-cost-sync.mjs [--dry-run] [--quiet] [--ledger P] [--api URL]
 *        [--banks a,b] [--providers deepseek] [--max-days N] [--max-pages N] [--fixture F]
 * 测试：--fixture 用本地 JSON（{"<bank>": [items...]}）替代 HTTP，配合 --ledger 指向账本副本。
 */
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

const HOME = process.env.HOME ?? ''
const DSH = process.env.DSH_HOME ?? join(HOME, '.dsh')
const LEDGER = join(DSH, 'storages/cost-meter/ledger.json')
const PLUGIN_LIB = process.env.COST_SYNC_PLUGIN_LIB
  ?? join(DSH, 'profiles/web/node_modules/dsh-cost-meter/lib/ledger-persistence.js')
const DEFAULT_API = 'http://127.0.0.1:9077/v1/default/banks'
const DEFAULT_BANKS = ['coding-agent::harness', 'coding-agent::life', 'coding-agent::learning',
  'coding-agent::web', 'coding-agent::ecas']
const PREFIX = 'hindsight:'
const PIN = 2.0      // ￥/M 非缓存输入
const PCACHE = 0.5   // ￥/M 缓存读
const POUT = 8.0     // ￥/M 输出
const PAGE = 200
const TZ_MS = 8 * 3600 * 1000
const FIELDS = ['input', 'output', 'cacheRead', 'cacheWrite', 'reasoning']

const log = (...parts) => console.log('[cost-sync]', ...parts)
const num = value => (Number.isFinite(Number(value)) ? Number(value) : 0)
const localDate = ms => new Date(ms + TZ_MS).toISOString().slice(0, 10)
const yuan = tokens => tokens / 1e6

function parseArgs(argv) {
  const opt = {
    dryRun: false, quiet: false, maxDays: 90, maxPages: 30,
    api: DEFAULT_API, ledger: LEDGER, fixture: null,
    banks: DEFAULT_BANKS, providers: ['deepseek'], help: false,
  }
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]
    const next = () => argv[++i]
    switch (arg) {
      case '--dry-run': opt.dryRun = true; break
      case '--quiet': opt.quiet = true; break
      case '--ledger': opt.ledger = next(); break
      case '--api': opt.api = next(); break
      case '--fixture': opt.fixture = next(); break
      case '--banks': opt.banks = String(next()).split(',').map(s => s.trim()).filter(Boolean); break
      case '--providers': opt.providers = String(next()).split(',').map(s => s.trim()).filter(Boolean); break
      case '--max-days': opt.maxDays = Number(next()) || 90; break
      case '--max-pages': opt.maxPages = Number(next()) || 30; break
      case '-h': case '--help': opt.help = true; break
      default: throw new Error(`未知参数 ${arg}`)
    }
  }
  return opt
}

const USAGE = `用法: hindsight-cost-sync.mjs [--dry-run] [--quiet] [--ledger P] [--api URL]
       [--banks a,b] [--providers deepseek] [--max-days N] [--max-pages N] [--fixture F]`

async function importPlugin(libPath) {
  let mod
  try {
    mod = await import(pathToFileURL(libPath).href)
  } catch (error) {
    throw new Error(`无法加载 dsh-cost-meter 内部模块 ${libPath}：${error.message}（插件可能升级改名/移动）`)
  }
  for (const fn of ['withLedgerLock', 'readLedger', 'writeLedger', 'applyAccount']) {
    if (typeof mod[fn] !== 'function') throw new Error(`${libPath} 缺少导出 ${fn}（插件内部结构已变，本脚本需同步）`)
  }
  return mod
}

async function fetchBank(bank, opt) {
  const items = []
  for (let page = 0; page < opt.maxPages; page++) {
    const url = `${opt.api}/${encodeURIComponent(bank)}/llm-requests?limit=${PAGE}&offset=${page * PAGE}`
    const res = await fetch(url, { signal: AbortSignal.timeout(15000) })
    if (!res.ok) throw new Error(`HTTP ${res.status}`)
    const data = await res.json()
    const list = Array.isArray(data.items) ? data.items : []
    items.push(...list)
    if (list.length < PAGE) break
  }
  return items
}

function loadFixture(path) {
  const raw = JSON.parse(readFileSync(path, 'utf8'))
  return raw.banks ?? raw
}

/** 把一批 llm-request 归并成 Map<'YYYY-MM-DD', {非缓存输入, 缓存读, 输出, 调用数, 末次时间}> */
function aggregate(items, providers) {
  const byDate = new Map()
  for (const item of items) {
    if (!providers.includes(String(item.provider ?? ''))) continue
    if (String(item.status ?? '') !== 'success') continue
    const atMs = Date.parse(String(item.started_at ?? ''))
    if (!Number.isFinite(atMs)) continue
    const date = localDate(atMs)
    const cached = Math.max(0, num(item.cached_tokens))
    const rawIn = Math.max(0, num(item.input_tokens))
    const row = byDate.get(date) ?? { input: 0, cacheRead: 0, output: 0, calls: 0, lastAt: 0 }
    row.input += Math.max(0, rawIn - cached)   // 非缓存输入
    row.cacheRead += cached
    row.output += Math.max(0, num(item.output_tokens))
    row.calls += 1
    row.lastAt = Math.max(row.lastAt, atMs)
    byDate.set(date, row)
  }
  return byDate
}

const costOf = row => yuan(row.input) * PIN + yuan(row.cacheRead) * PCACHE + yuan(row.output) * POUT

function valuesOf(delta) {
  return {
    input: delta.input, output: delta.output, cacheRead: delta.cacheRead, cacheWrite: 0,
    reasoning: 0, calls: delta.calls, cost: costOf(delta), apiCost: costOf(delta),
  }
}

async function main() {
  const opt = parseArgs(process.argv.slice(2))
  if (opt.help) { console.log(USAGE); return 0 }

  const plugin = await importPlugin(PLUGIN_LIB)
  const wanted = new Map()   // bank -> Map<date, row>

  if (opt.fixture !== null) {
    const fixture = loadFixture(opt.fixture)
    for (const bank of opt.banks) {
      const items = Array.isArray(fixture[bank]) ? fixture[bank] : []
      wanted.set(bank, aggregate(items, opt.providers))
    }
  } else {
    let reachable = 0
    const errors = []
    for (const bank of opt.banks) {
      try {
        const items = await fetchBank(bank, opt)
        reachable += 1
        wanted.set(bank, aggregate(items, opt.providers))
      } catch (error) {
        errors.push(`${bank}: ${error.message}`)
      }
    }
    if (reachable === 0) {
      log(`daemon 不可达（${errors[0] ?? '未知原因'}）→ 无新增可并入，跳过`)
      return 0
    }
  }

  const cutoff = localDate(Date.now() - opt.maxDays * 86400e3)
  const added = []
  let scanned = 0

  plugin.withLedgerLock(opt.ledger, () => {
    const state = plugin.readLedger(opt.ledger)
    if (state === null) throw new Error(`账本不存在：${opt.ledger}（先让 cost-meter 跑起来再来接）`)
    if (state.days === null || typeof state.days !== 'object') state.days = {}

    for (const [bank, byDate] of wanted) {
      for (const [date, want] of byDate) {
        if (date < cutoff) continue
        scanned += 1
        const providerKey = `${PREFIX}${bank}`
        const bucket = state.days[date]?.byProviderModel?.[providerKey] ?? null
        const delta = {
          input: want.input - num(bucket?.input),
          output: want.output - num(bucket?.output),
          cacheRead: want.cacheRead - num(bucket?.cacheRead),
          calls: want.calls - num(bucket?.calls),
        }
        // 差值全为空或为负（服务端裁剪、或插件已重建过）⇒ 不写、不倒扣。
        if (delta.calls <= 0 && delta.input <= 0 && delta.output <= 0 && delta.cacheRead <= 0) continue
        const values = valuesOf(delta)
        plugin.applyAccount(state, {
          date, sessionId: `${PREFIX}${bank}`, atMs: want.lastAt || Date.now(),
          providerKey, values, planId: null,
        })
        added.push({ bank, date, delta, cost: values.cost, total: costOf(want), calls: want.calls })
      }
    }
    if (!opt.dryRun && added.length > 0) plugin.writeLedger(opt.ledger, state)
  })

  if (added.length === 0) {
    if (!opt.quiet) log(`已是最新（扫描 ${scanned} 个 日期×bank 桶，无差值可补）${opt.dryRun ? ' [dry-run]' : ''}`)
    return 0
  }

  const sum = added.reduce((acc, row) => acc + row.cost, 0)
  for (const row of added) {
    log(`${row.date} ${row.bank}: +¥${row.cost.toFixed(4)}（+${row.delta.calls} 调用，累计 ${row.calls} 调用 / ¥${row.total.toFixed(4)}）`)
  }
  log(`共 ${added.length} 个桶，合计 +¥${sum.toFixed(4)}${opt.dryRun ? ' [dry-run 未写入]' : ''}`)
  return 0
}

try {
  process.exitCode = await main()
} catch (error) {
  console.error(`[cost-sync] 失败：${error?.message ?? error}`)
  process.exitCode = 1
}
