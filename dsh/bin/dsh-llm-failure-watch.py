#!/usr/bin/env python3
# ~/.files/dsh/bin/dsh-llm-failure-watch.py — 模型请求失败侦测（502/5xx/网关型）
#
# 为什么存在（2026-09-29 先生令「必须严肃处理」502）：
#   模型请求失败时，错误只落在会话缓存的 prompt 行里，例如
#     "prompt": "运行失败：DeepSeek Messages request failed (502)"
#   默认没有任何播报，先生往往下次开会话才撞见（2026-09-28 17:50 那次即是）。
#   本看门把「新出现的失败证据」变成主动告警，并把证据留在状态文件里。
#
# 数据源（全部只读）：
#   ① 会话投影缓存近 WINDOW 秒内有改动的 *.json —— 只认 `"prompt": "运行失败…` 这种结构化留痕，
#      不认对话正文里的「讨论 502 的段落」，避免误报（如本会话就在讨论 502）。
#   ② $TMPDIR 与 /tmp 的 bili-proxy-*.log —— 上游 `tcp closed reason=error`（ECONNRESET）增量。
#   ③ /tmp/dsh-web.log —— 启动块里的 `SAFE MODE 激活`（destructive 被阻断）与 `EADDRINUSE`。
# 去重：同一指纹只播报一次（指纹变化＝新证据）。
# 由 launchd 每 120s 触发（com.user.dsh-llm-failure-watch，经 lib/job-run.sh --quiet 外壳）。
# 测试钩子：WATCH_STATE WATCH_SESSIONS_DIR WATCH_TMPDIR WATCH_WEBLOG WATCH_NOTIFY_CMD
#           WATCH_WINDOW_SECS WATCH_ERR_DELTA WATCH_FORCE WATCH_NOW WATCH_NO_NOTIFY
import glob
import hashlib
import json
import os
import re
import subprocess
import sys
import time

HOME = os.path.expanduser("~")
SESS = os.environ.get("WATCH_SESSIONS_DIR", os.path.join(HOME, ".dsh/storages/session_projcache/sessions"))
STATE = os.environ.get("WATCH_STATE", os.path.join(HOME, ".dsh/llm-failure-watch.state"))
WEBLOG = os.environ.get("WATCH_WEBLOG", "/tmp/dsh-web.log")
TMPD = os.environ.get("WATCH_TMPDIR", os.environ.get("TMPDIR", "/tmp"))
NOTIFY = os.environ.get("WATCH_NOTIFY_CMD", os.path.join(HOME, ".files/dsh/bin/lib/notify.sh"))
WINDOW = int(os.environ.get("WATCH_WINDOW_SECS", "900") or 900)
ERR_DELTA = int(os.environ.get("WATCH_ERR_DELTA", "3") or 3)
FORCE = os.environ.get("WATCH_FORCE", "0") == "1"
NO_NOTIFY = os.environ.get("WATCH_NO_NOTIFY", "0") == "1"
NOW = int(os.environ.get("WATCH_NOW") or time.time())
MODE = sys.argv[1] if len(sys.argv) > 1 else "tick"

FAIL_RE = re.compile(r'"prompt"\s*:\s*"(运行失败[^"]{0,140})"')
CONN_ERR_RE = re.compile(r"tcp closed reason=error")
FWD_RE = re.compile(r"forward (?:POST|GET)")


def fp(kind: str, *parts) -> str:
    raw = "|".join(str(p) for p in parts)
    return f"{kind}:{hashlib.sha1(raw.encode('utf-8', 'replace')).hexdigest()[:16]}"


def load_state() -> dict:
    try:
        with open(STATE, encoding="utf-8") as fh:
            data = json.load(fh)
        if isinstance(data, dict):
            data.setdefault("fingerprints", {})
            data.setdefault("bili", {})
            return data
    except Exception:
        pass
    return {"fingerprints": {}, "bili": {}}


def save_state(st: dict) -> None:
    fps = st.get("fingerprints", {})
    if len(fps) > 300:  # 只留最近 300 条指纹
        st["fingerprints"] = dict(sorted(fps.items(), key=lambda kv: kv[1])[-300:])
    tmp = STATE + ".tmp"
    try:
        os.makedirs(os.path.dirname(STATE), exist_ok=True)
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(st, fh, ensure_ascii=False, indent=1)
        os.replace(tmp, STATE)
    except Exception as exc:  # 状态写不进去也不能影响告警
        print(f"[warn] 状态写入失败: {exc}")


def scan_sessions() -> list[tuple[str, str]]:
    """返回 [(指纹, 说明)]，只认 prompt 字段里的失败留痕。"""
    out, seen = [], set()
    if not os.path.isdir(SESS):
        return out
    cutoff = NOW - WINDOW
    for path in glob.glob(os.path.join(SESS, "*.json")):
        try:
            mtime = int(os.path.getmtime(path))
        except OSError:
            continue
        if mtime < cutoff:
            continue
        try:
            with open(path, encoding="utf-8", errors="replace") as fh:
                text = fh.read()
        except OSError:
            continue
        for m in FAIL_RE.finditer(text):
            msg = m.group(1).strip()
            # ⚠️ 指纹只吃「文件基名 + 证据文本」，绝不吃 mtime ——宿主会周期性重写
            #    投影缓存（2026-09-29 09:02 实证：同一条 09-28 17:50 的 502 因 mtime 变化
            #    被当成新证据二次告警）。mtime 只用于窗口过滤与展示。
            key = fp("llm", os.path.basename(path), msg)
            if key in seen:
                continue
            seen.add(key)
            out.append((key, f"{os.path.basename(path)}  {intos(mtime)}  {msg}"))
    return out


def intos(ts: int) -> str:
    return time.strftime("%m-%d %H:%M", time.localtime(ts))


def scan_bili(st: dict) -> list[tuple[str, str]]:
    """上游连接错误增量；记录每份日志的累计值。"""
    out = []
    prev = st.get("bili", {})
    cur = {}
    paths = sorted(set(glob.glob(os.path.join(TMPD, "bili-proxy-*.log")) + glob.glob("/tmp/bili-proxy-*.log")))
    for path in paths:
        try:
            with open(path, encoding="utf-8", errors="replace") as fh:
                text = fh.read()
        except OSError:
            continue
        errs, reqs = len(CONN_ERR_RE.findall(text)), len(FWD_RE.findall(text))
        cur[path] = {"errors": errs, "requests": reqs, "seen": NOW}
        before = prev.get(path, {}).get("errors")
        # 上游 ECONNRESET 常态化（实测 2 分钟 +5 次、累计 35/50）⇒ 只作上下文/日志，
        # 绝不单独告警（否则每 120s 刷屏）；仅当会话缓存里出现真实「运行失败」
        # 时才把它拼进告警正文，见 main() 的 ctx 分流。
        if before is not None and errs - before >= ERR_DELTA:
            out.append((fp("bili", path, errs), f"上游连接错误 +{errs - before}（累计 {errs}/{reqs} 次请求）：{os.path.basename(path)}"))
    st["bili"] = {k: v for k, v in cur.items() if NOW - v.get("seen", NOW) < 86400}
    return out


def scan_weblog() -> list[tuple[str, str]]:
    """启动块里的 SAFE MODE / EADDRINUSE（每次启动只报一次）。"""
    out = []
    try:
        with open(WEBLOG, encoding="utf-8", errors="replace") as fh:
            lines = fh.read().splitlines()
    except OSError:
        return out
    start = None
    for i, line in enumerate(lines):
        if "dsh web 启动" in line:
            start = i
    if start is None:
        return out
    block = lines[start:]
    stamp = lines[start].strip()
    if any("SAFE MODE 激活" in ln for ln in block):
        out.append((fp("safemode", stamp), f"SAFE MODE 仍在（destructive 被阻断），启动块 {stamp}"))
    if any("EADDRINUSE" in ln for ln in block):
        out.append((fp("eaddrinuse", stamp), f"端口占用 EADDRINUSE，启动块 {stamp}"))
    return out


def notify(title: str, message: str, cause: str = "", advice: str = "") -> None:
    if NO_NOTIFY:
        print(f"[dry] notify {title} :: {message}")
        return
    args = [NOTIFY, "alert", title, message[:150],
            "--component", "dsh-core", "--persona", "kagemusha"]
    if cause:
        args += ["--cause", cause]
    if advice:
        args += ["--advice", advice]
    try:
        subprocess.run(args, check=False, timeout=30)
    except Exception as exc:
        print(f"[warn] 播报失败: {exc}")


def main() -> int:
    st = load_state()
    findings = scan_sessions() + scan_bili(st) + scan_weblog()

    if MODE == "status":
        print(f"状态文件: {STATE}")
        print(f"已记录指纹: {len(st.get('fingerprints', {}))}")
        for key, desc in findings:
            print(f"  [当前] {desc}")
        return 0

    known = st.get("fingerprints", {})
    fresh = [(k, d) for k, d in findings if k not in known or FORCE]
    for key, _ in findings:
        known[key] = NOW
    if len(known) > 300:  # 只留最近 300 条指纹，防状态文件无限膨胀
        for stale in sorted(known, key=known.get)[: len(known) - 300]:
            known.pop(stale, None)
    st["fingerprints"] = known
    save_state(st)

    if not fresh:
        print(f"[{intos(NOW)}] 无新的模型请求失败证据（指纹 {len(known)} 条）")
        return 0

    lines = [d for _, d in fresh]
    print(f"[{intos(NOW)}] 发现 {len(lines)} 条新证据：")
    for line in lines:
        print(f"  · {line}")

    llm = [x for x in lines if "运行失败" in x]
    ctx = [x for x in lines if "上游连接错误" in x and x not in llm]  # 仅上下文，不单独播报
    if llm:
        body = "；".join(x.split("  ")[-1] for x in llm)
        if ctx:
            body += "｜同期 " + "；".join(x.split("  ")[-1] for x in ctx)
        notify(
            f"模型请求失败 ×{len(llm)}",
            body[:150],
            cause="模型请求被网关/上游拒绝（502 等 5xx ⇒ SERVER 类，默认已重试 5 次仍失败＝持续性故障）",
            advice="先看会话是否刚经历 dsh web 重启（重启会打断在途请求）；证据已归档 ~/.dsh/logs/dsh-incidents/",
        )
    other = [x for x in lines if "运行失败" not in x and x not in ctx]
    if other:
        notify(
            f"dsh 宿主异常 ×{len(other)}",
            "；".join(other)[:150],
            cause="上游连接错误激增 / SAFE MODE 未解除 / 端口占用",
            advice="查 ~/.dsh/logs/dsh-incidents/ 最近快照；SAFE MODE 需在 GUI 点「事故恢复」",
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
