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
  · 监控通道可达性：连续 FAIL_CONFIRM 拍取不到 ⇒ warn（只入事件流）；
    持续 DOWN_ALERT_SECS 仍取不到 ⇒ alert（横幅），恢复后报 info。
  · 措辞口径（2026-11-15 先生令「合理化纠正」）：这条链路断的是「Mac 读服务器事件流」，
    不是 ECAS 采集/入库 ⇒ 标题一律写「ECAS 监控通道」，并按 --down-class 归因
    （本机无路由 / 本机出网不通 / 叠加网或服务器侧 / 未定），避免被误读成生产断流。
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
DEFAULT_URGENT = "db,fresh,conc,flow,collector,api,broker,rtu"

ADVICE = {
    "db": "在 ubuntu-super 上 `docker compose ps`、`docker logs --tail 50 ecas-db`",
    "fresh": "数据停更：先看 DTU 与采集器 `docker logs --tail 50 ecas-collector`，再查 485 链路",
    "collector": "`docker logs --tail 50 ecas-collector`；确认 MQTT 中转（腾讯云 ecas-mqtt-relay.service）在跑",
    "api": "`curl -s http://10.10.10.11:18080/healthz`；`docker logs --tail 50 ecas-api`",
    "conc": "浓度计断流：`docker ps | grep mosquitto`、`docker logs --tail 50 ecas-mosquitto`；"
            "再看 /opt/ecas/rtu-master/logs/rtu-live.jsonl 里浓度帧的 mqtt 字段是否为 true",
    "flow": "流量计断流：`tail -20 /opt/ecas/flow/*.jsonl`；`systemctl status ecas-flow-ingest`",
    "broker": "MQTT broker 异常：`docker inspect -f '{{.State.Status}}' ecas-mosquitto`；"
              "`ss -ltn | grep -E ':(1883|8884)'`；配置缺失时跑 `bash /opt/ecas/watchdog/ecas-mqtt-selfheal.sh`",
    "rtu": "采集主站异常：`docker logs --tail 50 ecas-rtu-master`；"
           "`stat -c %y /opt/ecas/rtu-master/logs/rtu-live.jsonl`（超过 3 分钟不动=采集停了）",
    "config": "MQTT 三份配置有缺失：`ls -la /opt/ecas/mqtt/`；自愈 `bash /opt/ecas/watchdog/ecas-mqtt-selfheal.sh`",
    "backup": "看 /data 下最新 .dump 与 `systemctl list-timers ecas-backup.timer`",
    "disk": "`df -h /data /`；清理旧备份或扩容",
}
ADVICE_DEFAULT = "在 ubuntu-super 上手工跑 `bash /opt/ecas/watchdog/ecas-watchdog.sh` 复查"

# 监控通道失联的归因（由 ecas-health-watch.sh 探测后经 --down-class 传入）
DOWN_CLASS_SHORT = {
    "no-route": "本机当前无默认路由",
    "local-egress": "本机出网不通",
    "overlay": "云端可达，疑本地服务器/叠加网",
    "unknown": "原因未定",
}
DOWN_CLASS_CAUSE = {
    "no-route": "本机没有默认路由（Mac 未联网或刚唤醒），与 ECAS 采集无关",
    "local-egress": "本机有默认路由但出网不通（Wi-Fi 关联/网关/DNS），与 ECAS 采集无关",
    "overlay": "Mac→腾讯云可达，问题在本地服务器或叠加网本地端",
    "unknown": "Mac 读取服务器事件流失败（本机网络、叠加网或服务器侧）",
}
DOWN_CLASS_ADVICE = {
    "no-route": "本机联网后自愈；若怀疑合盖休眠：`pmset -g log | grep -i 'Clamshell Sleep'`",
    "local-egress": "查本机网络：`ipconfig getsummary en0`、`ipconfig getifaddr en0`；重连 Wi-Fi 后再看下一拍",
    "overlay": "`ssh ubuntu-super 'echo ok'`、`pgrep -x easytier-core`；叠加网卡死时重载 com.easytier.daemon；若同时收到「本地算力链路中断」，两条链路共用同一张叠加网 ⇒ 先查 EasyTier 本地端",
    "unknown": "`ssh ubuntu-super 'echo ok'`；再看本机是否刚唤醒/断网（`pmset -g log`）",
}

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
def from_watchdog(rec, raw, src_label, chk, urgent, now=0, gap=3600, lastt=None):
    """ubuntu-super /var/log/ecas/watchdog.jsonl
       {"ts":..,"check":..,"status":"ok|warn|crit","event":"problem|cleared","detail":..}"""
    check = san(rec.get("check") or "?", 40)
    status = san(rec.get("status") or "?", 16).lower()
    event = san(rec.get("event") or "", 16).lower()
    detail = san(rec.get("detail") or "", 500)
    ts = san(rec.get("ts") or "", 40)
    prev = chk.get(check, "warn")

    if event == "cleared" or (not event and status == "ok"):
        # 2026-11-11 先生令「看门狗提示不要那么频繁」：恢复正常只入事件流，不弹横幅/不响铃
        lvl = "info"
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
        lvl, sound = "warn", 0
    # 间隔限流（2026-11-11）：同一检查项同一级别 gap 秒内只打扰一次；
    # 级别升级（warn→crit）不受限，避免把真故障也压掉。
    key = check
    last = 0
    if lastt is not None:
        try:
            last = int(lastt.get(key, 0))
        except ValueError:
            last = 0
    escalated = (status == "crit" and prev != "crit")
    if lastt is not None and not escalated and last and (now - last) < gap:
        chk[check] = status if status in ("warn", "crit") else "crit"
        return None
    if lastt is not None:
        lastt[key] = now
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
    ap.add_argument("--down-note", default="", help="监控通道不可达时的旁证（例如云端是否可达）")
    ap.add_argument("--suppress-down", action="store_true",
                    help="本拍失联已由另一路源按同一归因播报过时，只记账不重复播报")
    ap.add_argument("--down-class", default="unknown",
                    choices=["no-route", "local-egress", "overlay", "unknown"],
                    help="监控通道失联归因：本机无路由 / 本机出网不通 / 叠加网或服务器侧 / 未定")
    ap.add_argument("--notify-gap", type=int, default=3600,
                    help="同一检查项同级别的播报最小间隔（秒），默认 3600")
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
        cls = a.down_class if a.down_class in DOWN_CLASS_CAUSE else "unknown"
        if fail == a.fail_confirm:
            down_since = down_since or now
            out.append(act("warn", "kagemusha",
                           "📡 ECAS 监控通道失联（%s）" % label,
                           "连续 %d 拍未能读取事件流（%s）；断的是 Mac 读服务器的通道，"
                           "不是 ECAS 采集/入库" % (fail, DOWN_CLASS_SHORT[cls]),
                           points="；".join(x for x in ["来源 %s" % label, "连续失败 %d 拍" % fail,
                                                        "归因 %s" % cls,
                                                        san(a.down_note, 120)] if x),
                           cause=DOWN_CLASS_CAUSE[cls],
                           advice=DOWN_CLASS_ADVICE[cls],
                           detail="监控通道 %s（事件流）" % label, sound=0))
        if down_since and (now - down_since) >= a.down_alert_secs and not alerted:
            mins = (now - down_since) // 60
            out.append(act("alert", "kagemusha",
                           "📡 ECAS 监控通道中断 %d 分钟（%s）" % (mins, label),
                           "已连续 %d 分钟（%d 拍）取不到事件流：这段时间是监控盲区，"
                           "服务器侧采集仍在跑，只是告警送不到你面前（%s）"
                           % (mins, fail, DOWN_CLASS_SHORT[cls]),
                           points="；".join(x for x in ["来源 %s" % label, "连续失败 %d 拍" % fail,
                                                        "已持续 %d 分钟" % mins, "归因 %s" % cls,
                                                        san(a.down_note, 120)] if x),
                           cause=DOWN_CLASS_CAUSE[cls],
                           advice=DOWN_CLASS_ADVICE[cls] + "；盲区内容见服务器 health_event 表",
                           detail="监控通道 %s（事件流）" % label, sound=1))
            alerted = 1
        sc[p + "fail"] = str(fail)
        sc[p + "ok"] = "0"
        sc[p + "down_since"] = str(down_since or 0)
        sc[p + "alerted"] = str(alerted)
        if a.suppress_down:
            out = []   # 同一拍里另一路源已按同一归因播报 ⇒ 不双横幅，但状态照记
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
                       "✅ ECAS 监控通道已恢复（%s）" % label,
                       "事件流重新可读，监控盲区约 %d 分钟（%d 拍失败）；"
                       "其间服务器侧若有事件，已记入 health_event 表"
                       % (mins, gi("fail")),
                       points="来源 %s；盲区约 %d 分钟" % (label, mins),
                       cause="本机网络、叠加网或服务器已恢复",
                       advice="核对盲区：`ssh ubuntu-super` 后查 health_event 表该时间段行数；无需其他处理",
                       detail="监控通道 %s（事件流）" % label, sound=1 if lvl == "alert" else 0))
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
    lastt = {}
    for k, v in sc.items():
        if k.startswith("notif.%s." % a.source):
            lastt[k.split(".", 2)[2]] = v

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
            got = from_watchdog(rec, raw, label, chk, urgent, now=now, gap=a.notify_gap, lastt=lastt)
            if got:
                out.append(got)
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
    for k, v in lastt.items():
        sc["notif.%s.%s" % (a.source, k)] = str(v)
    for k, v in chk.items():
        sc["chk.%s.%s" % (a.source, k)] = v

    save_state(a.state, sc, hashes)
    sys.stdout.write("".join(x + "\n" for x in out[:a.max_actions]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
