#!/usr/bin/env python3
"""hindsight-token-cap-guard.py — 先生规则（2026-09-26 亲令）自动执行链。

规则：hindsight 花费（daemon 侧云端 DeepSeek）≤ 1.5 × harness 花费（DSH agent 侧）
口径 C：同日累计花费 ¥；价格 PIN,PCACHE,POUT = 2.0/0.5/8.0 ¥/M（与 hindsight-cloud-notice.sh 完全一致）
harness 侧 = cost-meter 账本当日记账 − 外部源注入（byProviderModel 里 `hindsight:*` 桶，见 harness_today()）
越界动作：硬停 daemon（hardstop 标记 + disable + bootout）+ 置 ALL-SESSIONS-PAUSED + 通知 + 留痕
幂等：同一天同一状态只通知/留痕一次；绝不自动恢复（恢复须先生确认）
样本保护：harness 当日 < ¥0.10 时判为样本不足，不判比值（避免除零误报）
"""
import datetime, json, os, subprocess, urllib.parse, urllib.request

HOME = os.path.expanduser("~")
DSH = os.path.join(HOME, ".dsh")
LEDGER = os.path.join(DSH, "storages/cost-meter/ledger.json")
STATE = os.path.join(DSH, "hindsight-token-cap-guard-state.json")
BREACH = os.path.join(DSH, "hindsight-token-cap-breach.json")
LOG = os.path.join(DSH, "logs", "hindsight-token-cap-guard.log")   # §4 约定：日志一律放 ~/.dsh/logs/
HARD = os.path.join(DSH, "hindsight-cloud-hardstop")
PAUSE = os.path.join(DSH, "ALL-SESSIONS-PAUSED")
AUDIT = os.path.join(HOME, "env/dsh/scripts/security/audit-log.py")
API = "http://127.0.0.1:9077/v1/default/banks"
TZ = datetime.timezone(datetime.timedelta(hours=8))
CAP = 1.5
MIN_HARNESS = 0.10
RESUME_DELTA = 0.50   # 同日已执行过暂停链后，云端消耗再增超此额度才二次执行（防漏放）
PIN, PCACHE, POUT = 2.0, 0.5, 8.0
BANKS = ["coding-agent::harness", "coding-agent::life", "coding-agent::learning",
         "coding-agent::web", "coding-agent::ecas"]


def now():
    return datetime.datetime.now(TZ)


def log(msg):
    with open(LOG, "a") as fh:
        fh.write("[%s] %s\n" % (now().strftime("%F %T"), msg))


def load(path, default):
    try:
        with open(path) as fh:
            return json.load(fh)
    except Exception:
        return default


def harness_today():
    """harness 侧当日花费 = 账本当日总额 − 外部源注入部分（providerKey 前缀 `hindsight:`）。

    hindsight-cost-sync.mjs 会按先生 2026-09-26 批准的方案 A，把 daemon 自报用量
    写进同一个 cost-meter 账本（官方跨进程契约：withLedgerLock + applyAccount + writeLedger）。
    不减掉这部分，同一笔钱会被算进两侧、比值永远约等于 1.0，越界再也报不出来。
    """
    d = (load(LEDGER, {}).get("days") or {}).get(now().strftime("%F")) or {}
    total = float(d.get("cost") or 0.0)
    injected = 0.0
    for key, bucket in (d.get("byProviderModel") or {}).items():
        if isinstance(key, str) and key.startswith("hindsight:") and isinstance(bucket, dict):
            injected += float(bucket.get("cost") or 0.0)
    return max(0.0, total - injected), d


def hindsight_today():
    today = now().date()
    tot = calls = ok = ti = to = tc = 0
    for bank in BANKS:
        off = 0
        while off < 600:
            try:
                url = "%s/%s/llm-requests?limit=200&offset=%d" % (API, urllib.parse.quote(bank), off)
                with urllib.request.urlopen(url, timeout=15) as resp:
                    d = json.loads(resp.read().decode())
                ok += 1
            except Exception:
                break
            items = d.get("items") or []
            if not items:
                break
            for i in items:
                if (i.get("provider") or "") != "deepseek" or (i.get("status") or "") != "success":
                    continue
                try:
                    t = datetime.datetime.fromisoformat(i["started_at"].replace("Z", "+00:00")).astimezone(TZ)
                except Exception:
                    continue
                if t.date() != today:
                    continue
                it = i.get("input_tokens") or 0
                ot = i.get("output_tokens") or 0
                ct = i.get("cached_tokens") or 0
                tot += (it - ct) / 1e6 * PIN + ct / 1e6 * PCACHE + ot / 1e6 * POUT
                calls += 1
                ti += it
                to += ot
                tc += ct
            off += 200
    return tot, calls, ti, to, tc, ok


def hard_stop(reason, harness, hind, ratio):
    with open(BREACH, "w") as fh:
        json.dump({"time": now().isoformat(timespec="seconds"),
                   "rule": "hindsight cost <= 1.5 x harness cost (口径 C)",
                   "harness_cost_yuan": round(harness, 4),
                   "hindsight_cost_yuan": round(hind, 4),
                   "ratio": round(ratio, 3), "cap": CAP, "reason": reason,
                   "actions": ["hardstop flag", "launchctl disable+bootout com.user.hindsight.daemon",
                               "ALL-SESSIONS-PAUSED", "desktop notify", "audit-log"],
                   "recover": "rm -f ~/.dsh/ALL-SESSIONS-PAUSED ~/.dsh/hindsight-cloud-hardstop ~/.dsh/hindsight-cloud-hardstop.logged; launchctl enable gui/%s/com.user.hindsight.daemon; launchctl bootstrap gui/%s ~/Library/LaunchAgents/com.user.hindsight.daemon.plist" % (os.getuid(), os.getuid())},
                  fh, ensure_ascii=False, indent=2)
    wrote_hard = not os.path.exists(HARD)
    if wrote_hard:
        with open(HARD, "w") as fh:
            fh.write("time: %s\ntrigger: 先生规则越界 —— 口径C（花费 ¥，上限 1.5×）\n"
                     "measured: hindsight ~= %.4f vs harness %.4f = %.2fx\n"
                     "action: launchctl disable + bootout com.user.hindsight.daemon\n"
                     "recover: 先生确认后 rm -f ~/.dsh/hindsight-cloud-hardstop ~/.dsh/ALL-SESSIONS-PAUSED\n"
                     % (now().strftime("%F %T"), hind, harness, ratio))
    uid = str(os.getuid())
    for args in (["launchctl", "disable", "gui/%s/com.user.hindsight.daemon" % uid],
                 ["launchctl", "bootout", "gui/%s/com.user.hindsight.daemon" % uid]):
        try:
            subprocess.run(args, capture_output=True, timeout=20)
        except Exception:
            pass
    with open(PAUSE, "w") as fh:
        fh.write("ALL SESSIONS PAUSED —— 先生规则触发（Hindsight 花费 > 1.5 x harness）\n"
                 "time: %s\nhindsight ~= %.4f  vs  harness %.4f  =  %.2fx （上限 1.5x）\n"
                 "reason: %s\n\n解除方法（先生确认后）：\n"
                 "  rm -f ~/.dsh/ALL-SESSIONS-PAUSED ~/.dsh/hindsight-cloud-hardstop ~/.dsh/hindsight-cloud-hardstop.logged\n"
                 "  launchctl enable   gui/%s/com.user.hindsight.daemon\n"
                 "  launchctl bootstrap gui/%s ~/Library/LaunchAgents/com.user.hindsight.daemon.plist\n"
                 % (now().strftime("%F %T"), hind, harness, ratio, reason, uid, uid))
    try:
        import sys as _sys
        _lib = os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib")
        if _lib not in _sys.path:
            _sys.path.insert(0, _lib)
        import notify as _notify
        _notify.notify("critical", "Hindsight 花费越界",
                       "hindsight %.2f vs harness %.2f = %.1f×（上限 1.5×）→ 已硬停 daemon + 暂停全部会话" % (hind, harness, ratio),
                       component="token-cap-guard", timeout=120,
                       points="触发上限 1.5×（口径 C：花费 ¥）；当前 %.1f×；已 hardstop + disable + bootout daemon；已置 ALL-SESSIONS-PAUSED" % ratio,
                       cause="hindsight 当日累计花费超过 harness 的 1.5 倍；今日主因是 11:17 起 reflect 扇出把同一批数据算了很多遍",
                       advice="先生确认后用 breach.json 的 recover 字段恢复；根治见 AGENTS.md §3（压单个工具结果上限），代码层钳制待批")
    except Exception:
        pass
    try:
        subprocess.run(["/usr/bin/python3", AUDIT,
                        "规则触发：暂停所有会话 + 硬停 daemon",
                        "com.user.hindsight.daemon / 全部 DSH 会话",
                        "hindsight-token-cap-guard.py 自动执行（hardstop + disable + bootout + ALL-SESSIONS-PAUSED + 通知）",
                        "口径C：hindsight ~= %.4f vs harness %.4f = %.2fx > 1.5x" % (hind, harness, ratio),
                        "证据：~/.dsh/hindsight-token-cap-breach.json"], capture_output=True, timeout=30)
    except Exception:
        pass
    return wrote_hard


def main():
    state = load(STATE, {})
    today = now().strftime("%F")
    harness, _ = harness_today()
    hind, calls, ti, to, tc, ok = hindsight_today()
    state["last_run"] = now().isoformat(timespec="seconds")
    state["harness_cost_yuan"] = round(harness, 4)
    state["hindsight_cost_yuan"] = round(hind, 4)
    state["hindsight_calls"] = calls
    if ok == 0:
        state["verdict"] = "daemon-down-or-api-unreachable"
        log("API 不可达（daemon 已停）→ 无新增消耗，跳过核算；harness 今日 %.4f" % harness)
    elif harness < MIN_HARNESS:
        state["verdict"] = "insufficient-harness-sample"
        log("harness 今日 %.4f < %.2f 样本不足 → 不判比值；hindsight 今日 %.4f（%d 次）" % (harness, MIN_HARNESS, hind, calls))
    else:
        ratio = hind / harness
        state["ratio"] = round(ratio, 3)
        if ratio > CAP:
            first = state.get("breached_date") != today
            try:
                prev = float(state.get("breached_hind"))
            except (TypeError, ValueError):
                prev = None
            resumed = prev is not None and (hind - prev) > RESUME_DELTA
            state["breached_date"] = today
            state["verdict"] = "breach"
            if first or resumed:
                state["breached_hind"] = round(hind, 4)
                log("越界：hindsight %.4f vs harness %.4f = %.2fx > %.1fx（%s→执行暂停链）"
                    % (hind, harness, ratio, CAP,
                       "首次" if first else "停用后云端消耗又增 ¥%.2f" % (hind - (prev or 0))))
                wrote = hard_stop("hindsight/harness = %.2fx > %.2f 倍上限" % (ratio, CAP), harness, hind, ratio)
                log("已执行：hardstop=%s、disable+bootout、ALL-SESSIONS-PAUSED、通知、留痕" % ("新写" if wrote else "已存在"))
            else:
                log("越界：hindsight %.4f vs harness %.4f = %.2fx > %.1fx（幂等跳过：自上次执行以来云端消耗未再增长，不重复停机）"
                    % (hind, harness, ratio, CAP))
        else:
            state["verdict"] = "ok"
            log("合规：hindsight %.4f vs harness %.4f = %.2fx <= %.1fx" % (hind, harness, ratio, CAP))
    with open(STATE, "w") as fh:
        json.dump(state, fh, ensure_ascii=False, indent=2)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
