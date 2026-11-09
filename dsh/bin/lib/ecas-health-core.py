#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""ecas-health-core.py — ECAS 健康事件流的解析 / 去重 / 定级
被 ~/.files/dsh/bin/ecas-health-watch.sh 调用（先生 2026-09-29 选定方案 A：Mac 侧轮询）。

输入：一路事件流（JSONL）+ 一份扁平状态文件
输出：待播报动作，每行 10 个 TAB 分隔字段，供 bash 直接拼 notify.sh 的 argv：

    level  persona  title  message  points  cause  advice  detail  sound  component

设计要点
  · 首次运行只建基线：状态文件不存在时只登记指纹、不播报，避免把历史事件一次性刷屏。
  · 按内容指纹去重：同一行永不重复播报；指纹只保留最近 HASH_CAP 条。
  · 与服务器侧 ecas-watchdog.sh 同源语义：event=problem / cleared。
  · 数据源可达性：连续 FAIL_CONFIRM 拍取不到 ⇒ warn（只入事件流）；
    持续 DOWN_ALERT_SECS 仍取不到 ⇒ alert（横幅），恢复后报 info。
  · 只依赖标准库；兼容 macOS 自带 /usr/bin/python3 (3.9)。
"""
import argparse
import hashlib
import json
import os
import re
import sys
import time

TAB = "\t"
COMPONENT = "ecas-health"

# 采集/服务链路上的关键检查项：严重故障夜里也要能叫醒先生 ⇒ 直接 critical
DEFAULT_URGENT = "db,fresh,collector,api"

ADVICE = {
    "db": "在 ubuntu-super 上 `docker compose ps`、`docker logs --tail 50 ecas-db`",
    "fresh": "数据停更：先看 DTU 与采集器 `docker logs --tail 50 ecas-collector`，再查 485 链路",
    "collector": "`docker logs --tail 50 ecas-collector`；确认 MQTT 中转（腾讯云 ecas-mqtt-relay.service）在跑",
    "api": "`curl -s http://10.10.10.11:18080/healthz`；`docker logs --tail 50 ecas-api`",
    "backup": "看 /data 下最新 .dump 与 `systemctl list-timers ecas-backup.timer`",
    "disk": "`df -h /data /`；清理旧备份或扩容",
}
ADVICE_DEFAULT = "在 ubuntu-super 上手工跑 `bash /opt/ecas/watchdog/ecas-watchdog.sh` 复查"

SEC_RE = re.compile(r"口令|认证|伪造|劫持|越权|爆破|攻击|fail", re.I)
CRIT_RE = re.compile(r"严重|危险|致命|crit|error", re.I)
WARN_RE = re.compile(r"警告|warn", re.I)


def san(s, n=1200):
    """把值压成单行并限长：notify.sh 的字段不能含 TAB / 换行。"""
    if s is None:
        return ""
    s = str(s).replace("\t", " ").replace("\r", " ").replace("\n", " ")
    s = re.sub(r"\s{2,}", " ", s).strip()
    return s[:n]


def h16(line):
    return hashlib.sha256(line.encode("utf-8", "replace")).hexdigest()[:16]


def act(level, persona, title, msg, points="", cause="", advice="", detail="", sound=1):
    return TAB.join([
        san(level, 16), san(persona, 24), san(title, 200), san(msg, 600), san(points, 400),
        san(cause, 300), san(advice, 300), san(detail, 800), "1" if sound else "0", COMPONENT,
    ])


# ---------------------------------------------------------------- 状态文件
def load_state(path):
    scal, hashes = {}, []
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for ln in fh:
                ln = ln.rstrip("\n")
                if not ln:
                    continue
                if ln.startswith("h "):
                    hashes.append(ln[2:].strip())
                elif "=" in ln:
                    k, v = ln.split("=", 1)
                    scal[k.strip()] = v.strip()
    except (FileNotFoundError, NotADirectoryError):
        pass
    return scal, hashes


def save_state(path, scal, hashes):
    d = os.path.dirname(path)
    if d:
        os.makedirs(d, exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        for k in sorted(scal):
            fh.write("%s=%s\n" % (k, scal[k]))
        for h in hashes:
            fh.write("h %s\n" % h)
    os.replace(tmp, path)


# ---------------------------------------------------------------- 事件 → 动作
def from_watchdog(rec, raw, src_label, chk, urgent):
    """ubuntu-super /var/log/ecas/watchdog.jsonl
       {"ts":..,"check":..,"status":"ok|warn|crit","event":"problem|cleared","detail":..}"""
    check = san(rec.get("check") or "?", 40)
    status = san(rec.get("status") or "?", 16).lower()
    event = san(rec.get("event") or "", 16).lower()
    detail = san(rec.get("detail") or "", 500)
    ts = san(rec.get("ts") or "", 40)
    prev = chk.get(check, "warn")

    if event == "cleared" or (not event and status == "ok"):
        lvl = "alert" if prev == "crit" else "info"
        chk[check] = "ok"
        return act(lvl, "anna",
                   "✅ ECAS 看门狗已恢复：%s" % check,
                   detail or "已恢复正常",
                   points="时间 %s；检查项 %s；此前级别 %s" % (ts, check, prev),
                   cause="此前异常已消失，状态回到正常",
                   advice="无需处理；若同一项反复出现，按 ADVICE 里的对应处置",
                   detail="来源 %s；原始行 %s" % (src_label, raw),
                   sound=1 if lvl == "alert" else 0)

    crit = (status == "crit")
    if crit and check in urgent:
        lvl, sound = "critical", 1
    elif crit:
        lvl, sound = "alert", 1
    else:
        lvl, sound = "alert", 0
    chk[check] = status if status in ("warn", "crit") else "crit"
    return act(lvl, "kagemusha",
               "⚠️ ECAS 看门狗：%s %s" % (check, "严重" if crit else "警告"),
               detail or "(无 detail)",
               points="时间 %s；检查项 %s；级别 %s" % (ts, check, status),
               cause=detail or "看门狗判定该项异常",
               advice=ADVICE.get(check, ADVICE_DEFAULT),
               detail="来源 %s；原始行 %s" % (src_label, raw),
               sound=sound)


def from_mqttwatch(rec, raw, src_label):
    """腾讯云 /root/ecas/logs/mqtt-watch.jsonl
       {"ts":..,"level":"警告|..","kind":..,"detail":..,"ip":..,"client":..,"user":..}"""
    ts = san(rec.get("ts") or "", 40)
    lv_in = san(rec.get("level") or "", 16)
    kind = san(rec.get("kind") or "", 60)
    detail = san(rec.get("detail") or "", 500)
    ip = san(rec.get("ip") or "", 60)
    client = san(rec.get("client") or "", 60)
    user = san(rec.get("user") or "", 60)
    text = kind + " " + detail
    sec = bool(SEC_RE.search(text))

    if CRIT_RE.search(lv_in):
        lvl, sound = "alert", 1
    elif WARN_RE.search(lv_in):
        lvl, sound = "alert", (1 if sec else 0)
    else:
        lvl, sound = "info", 0

    pts = ["时间 %s" % ts, "类别 %s" % (kind or "?"), "级别 %s" % (lv_in or "?")]
    if ip:
        pts.append("来源 IP %s" % ip)
    if user:
        pts.append("账号 %s" % user)
    if client:
        pts.append("ClientId %s" % client)
    return act(lvl, "kagemusha",
               "🔐 云端 MQTT 监控：%s" % (kind or "事件"),
               detail or kind or "(无 detail)",
               points="；".join(pts),
               cause=detail or "MQTT 中转监控命中一条异常",
               advice=("口令/认证类事件：核对 mosquitto 账号白名单；"
                       "手册 §12.2 未完成项 —— DTU 账号 ecas → dpro66-dtu、切 TLS 8883"),
               detail="来源 %s；原始行 %s" % (src_label, raw),
               sound=sound)


# ---------------------------------------------------------------- 主流程
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--source", required=True, help="源标识（用于状态键）")
    ap.add_argument("--schema", required=True, choices=["watchdog", "mqttwatch"])
    ap.add_argument("--file", required=True, help="本次抓取到的事件流内容")
    ap.add_argument("--state", required=True)
    ap.add_argument("--label", default="", help="人读来源名，进 detail")
    ap.add_argument("--now", type=int, default=0)
    ap.add_argument("--fetch-ok", type=int, default=1)
    ap.add_argument("--fail-confirm", type=int, default=3)
    ap.add_argument("--down-alert-secs", type=int, default=1800)
    ap.add_argument("--urgent-checks", default=DEFAULT_URGENT)
    ap.add_argument("--hash-cap", type=int, default=400)
    ap.add_argument("--max-actions", type=int, default=12)
    a = ap.parse_args()

    now = a.now or int(time.time())
    urgent = set(x.strip() for x in a.urgent_checks.split(",") if x.strip())
    label = a.label or a.source
    sc, hashes = load_state(a.state)
    seen = set(hashes)
    out = []

    p = "src.%s." % a.source

    def gi(key, dv=0):
        try:
            return int(sc.get(p + key, dv))
        except ValueError:
            return dv

    # ---------- 数据源可达性 ----------
    if not a.fetch_ok:
        fail, ok = gi("fail") + 1, 0
        down_since = gi("down_since")
        alerted = gi("alerted")
        if fail == a.fail_confirm:
            down_since = down_since or now
            out.append(act("warn", "kagemusha",
                           "📡 ECAS 数据源取不到（%s）" % label,
                           "连续 %d 拍未能读取事件流；可能只是叠加网抖动" % fail,
                           points="来源 %s；连续失败 %d 拍" % (label, fail),
                           cause="ssh 经叠加网读取事件流失败（网络抖动或服务器不可达）",
                           advice="若持续会升级为 alert；可先 `ssh %s 'echo ok'` 手测" % label,
                           detail="数据源 %s" % label, sound=0))
        if down_since and (now - down_since) >= a.down_alert_secs and not alerted:
            out.append(act("alert", "kagemusha",
                           "📡 ECAS 数据源持续不可达（%s）" % label,
                           "已连续 %d 分钟取不到事件流，期间服务器侧告警无法送达" % ((now - down_since) // 60),
                           points="来源 %s；连续失败 %d 拍；已持续 %d 分钟" % (label, fail, (now - down_since) // 60),
                           cause="叠加网或服务器侧故障",
                           advice="在 Mac 上 `ssh %s 'echo ok'`、`pgrep -x easytier-core`；" % label +
                                  "叠加网卡死可用 osascript 提权 kickstart com.easytier.daemon",
                           detail="数据源 %s" % label, sound=1))
            alerted = 1
        sc[p + "fail"] = str(fail)
        sc[p + "ok"] = "0"
        sc[p + "down_since"] = str(down_since or 0)
        sc[p + "alerted"] = str(alerted)
        save_state(a.state, sc, hashes)
        sys.stdout.write("".join(x + "\n" for x in out[:a.max_actions]))
        return 0

    # ---------- 可达：先处理「恢复」 ----------
    fail, ok = 0, gi("ok") + 1
    if gi("fail") >= a.fail_confirm:
        was_down = gi("down_since") or 0
        mins = int((now - was_down) // 60) if was_down else 0
        lvl = "alert" if gi("alerted") else "info"
        out.append(act(lvl, "anna",
                       "✅ ECAS 数据源已恢复（%s）" % label,
                       "事件流重新可读（中断约 %d 分钟）" % mins,
                       points="来源 %s；中断约 %d 分钟" % (label, mins),
                       cause="叠加网/服务器已恢复",
                       advice="无需处理；其间错过的服务器告警已由服务器侧看门狗记入 health_event 表",
                       detail="数据源 %s" % label, sound=1 if lvl == "alert" else 0))
    sc[p + "fail"] = "0"
    sc[p + "ok"] = str(ok)
    sc[p + "down_since"] = "0"
    sc[p + "alerted"] = "0"

    # ---------- 读事件流 ----------
    try:
        with open(a.file, "r", encoding="utf-8", errors="replace") as fh:
            lines = [ln.rstrip("\r\n") for ln in fh]
    except OSError as exc:
        sys.stderr.write("ecas-health-core: 读不到 %s: %s\n" % (a.file, exc))
        save_state(a.state, sc, hashes)
        return 0

    first_run = (p + "base") not in sc
    chk = {}
    for k, v in sc.items():
        if k.startswith("chk.%s." % a.source):
            chk[k.split(".", 2)[2]] = v

    new_hashes = []
    for raw in lines:
        if not raw.strip():
            continue
        h = h16(raw)
        if h in seen:
            continue
        seen.add(h)
        new_hashes.append(h)
        if first_run:
            continue
        try:
            rec = json.loads(raw)
            if not isinstance(rec, dict):
                raise ValueError("not an object")
        except ValueError:
            out.append(act("warn", "kagemusha",
                           "❓ ECAS 事件流有无法解析的行（%s）" % label,
                           raw[:200],
                           points="来源 %s" % label,
                           cause="事件流里出现非 JSON 行（可能被截断或写坏）",
                           advice="到服务器上看该 .jsonl 的尾部；必要时保留现场再清理",
                           detail=raw[:600], sound=0))
            continue
        if a.schema == "watchdog":
            out.append(from_watchdog(rec, raw, label, chk, urgent))
        else:
            out.append(from_mqttwatch(rec, raw, label))

    if first_run:
        sc[p + "base"] = "1"
        out.append(act("info", "anna",
                       "🛡 ECAS 健康看门已上线（%s）" % label,
                       "已登记现有 %d 条历史事件为基线，此后只在状态变化时打扰先生" % len(new_hashes),
                       points="来源 %s；基线 %d 条；轮询 5 分钟" % (label, len(new_hashes)),
                       cause="首次运行，只建基线不补报历史",
                       advice="服务器侧发现问题（容器挂、数据停更、磁盘满、备份过期）会立刻弹出来",
                       detail="状态文件 %s" % a.state, sound=0))

    # 保存：指纹保留最近 hash_cap 条；检查项状态按源记录
    hashes = (hashes + new_hashes)[-a.hash_cap:]
    for k, v in chk.items():
        sc["chk.%s.%s" % (a.source, k)] = v

    save_state(a.state, sc, hashes)
    sys.stdout.write("".join(x + "\n" for x in out[:a.max_actions]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
