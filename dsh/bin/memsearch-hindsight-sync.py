#!/usr/bin/env python3
"""memsearch → Hindsight 全局同步（先生 2026-11-28 令）

把各项目 .memsearch 的语义记忆推送到 Hindsight 对应 bank（coding-agent::<repo>），
使 DSH 网页端与所有 harness 共享同一份项目记忆。

- 幂等：按内容 sha256 跳过未变文件；变更时先删旧 document 再重新 retain。
- 只推语义层（PROJECT / USER），不推 memory/*.md 的每日流水，避免噪声与成本。
- 只写本地 daemon（127.0.0.1:9077），不产生云端 LLM 调用；extraction 走 daemon 配置的本地模型。
"""
import argparse, hashlib, json, os, pathlib, subprocess, sys, urllib.error, urllib.parse, urllib.request
from datetime import datetime, timezone, timedelta

# 解释器闸门（2026-11-28）：本文件用了 PEP 604 的 `tuple[str, int] | None`，
# launchd 的 /usr/bin/python3 是 3.9 ⇒ 直接 TypeError 崩在 import 阶段。
# 明确报错优于每小时一条看不懂的堆栈；调用方请用 /opt/homebrew/bin/python3。
if sys.version_info < (3, 10):
    sys.exit(
        "需要 Python ≥3.10（PEP 604 类型注解）；当前 %s；"
        "launchd 请把 ProgramArguments 的解释器改为 /opt/homebrew/bin/python3"
        % sys.version.split()[0]
    )

API = os.environ.get("HINDSIGHT_API_URL", "http://127.0.0.1:9077")
HOME = pathlib.Path.home()
STATE = HOME / ".dsh/storages/memsearch-hindsight-sync/state.json"
LOG = HOME / ".dsh/logs/memsearch-hindsight-sync.log"
# 跳过/恢复的可见性状态（2026-11-28）：LLM 主机长时间离线时不再静默跳过。
SKIP_STATE = HOME / ".dsh/storages/memsearch-hindsight-sync/skip-state.json"
NOTIFY = HOME / ".files/dsh/bin/lib/notify.sh"
SKIP_ALERT_AFTER = 86400  # 连续跳过超过 24h 播报一次

REPOS = [
    (HOME / "env/harness", "coding-agent::harness"),
    (HOME / "env/life", "coding-agent::life"),
    (HOME / "env/learning", "coding-agent::learning"),
    (HOME / "source/qt/ecas", "coding-agent::ecas"),
]
# 只同步语义层；memory/PROJECT.md 是手工维护的事实页，一并推
FILES = [
    ".memsearch/PROJECT.md",
    ".memsearch/USER.md",
    ".memsearch/memory/PROJECT.md",
    ".memsearch/memory/USER.md",
]

def log(msg: str) -> None:
    line = f"[{datetime.now().astimezone().isoformat(timespec='seconds')}] {msg}"
    print(line)
    LOG.parent.mkdir(parents=True, exist_ok=True)
    with LOG.open("a") as fh:
        fh.write(line + "\n")

def req(method: str, path: str, body=None, timeout=30):
    data = json.dumps(body).encode() if body is not None else None
    r = urllib.request.Request(API + path, data=data, method=method,
                               headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(r, timeout=timeout) as resp:
        return resp.status, resp.read().decode()

def q(s: str) -> str:
    return urllib.parse.quote(s, safe="")
def llm_host() -> tuple[str, int] | None:
    """从 Hindsight profile 读 LLM base URL，返回 (host, port)。"""
    import socket, urllib.parse as up
    env = HOME / ".hindsight/profiles/coding-agent.env"
    url = "http://10.10.10.13:11434/v1"
    if env.exists():
        for line in env.read_text(errors="replace").splitlines():
            line = line.strip()
            if line.startswith("HINDSIGHT_API_LLM_BASE_URL="):
                url = line.split("=", 1)[1].strip()
            elif line.startswith("HINDSIGHT_API_LLM_BASE_URL="):
                pass
    u = up.urlparse(url)
    if not u.hostname:
        return None
    return u.hostname, u.port or (443 if u.scheme == "https" else 80)

def llm_reachable(timeout: float = 3.0) -> bool:
    import socket
    hp = llm_host()
    if not hp:
        return False
    try:
        with socket.create_connection(hp, timeout=timeout):
            return True
    except OSError:
        return False

def _notify(level: str, title: str, message: str, points=None) -> None:
    """经 Kagemusha 通知库播报；通知失败不影响同步主流程。"""
    if not NOTIFY.exists():
        return
    args = [str(NOTIFY), level, title, message,
            "--component", "memsearch-hindsight-sync", "--persona", "anna"]
    for pt in (points or []):
        args += ["--points", pt]
    try:
        subprocess.run(args, check=False, timeout=20,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except Exception:  # noqa: BLE001
        pass


def note_skip(reason: str) -> None:
    """记录一次跳过；连续跳过超过 24h 只播报一次，避免静默失败。"""
    now = datetime.now(timezone.utc)
    try:
        data = json.loads(SKIP_STATE.read_text()) if SKIP_STATE.exists() else {}
    except Exception:  # noqa: BLE001
        data = {}
    data.setdefault("first_skip_at", now.isoformat())
    data["last_skip_at"] = now.isoformat()
    data["reason"] = reason
    data["count"] = int(data.get("count", 0)) + 1
    elapsed = (now - datetime.fromisoformat(data["first_skip_at"])).total_seconds()
    data["elapsed_hours"] = round(elapsed / 3600, 1)
    if elapsed >= SKIP_ALERT_AFTER and not data.get("alerted"):
        _notify("warn", "记忆同步已 %d 小时未推送" % int(elapsed / 3600),
                "memsearch → Hindsight 同步连续跳过，项目记忆在网页端不会更新。",
                ["原因：%s" % reason,
                 "累计跳过 %d 次（首次 %s）" % (data["count"], data["first_skip_at"]),
                 "LLM 主机恢复后下一次运行会自动补推，无需人工干预"])
        data["alerted"] = True
        log("WARN 已播报：连续跳过超过 24h（%s）" % reason)
    try:
        SKIP_STATE.parent.mkdir(parents=True, exist_ok=True)
        SKIP_STATE.write_text(json.dumps(data, ensure_ascii=False, indent=1))
    except OSError:
        pass


def clear_skip(pushed: int) -> None:
    """恢复同步：清掉跳过状态；若之前报过警则播报恢复。"""
    if not SKIP_STATE.exists():
        return
    try:
        data = json.loads(SKIP_STATE.read_text())
    except Exception:  # noqa: BLE001
        data = {}
    had_alert = bool(data.get("alerted"))
    try:
        SKIP_STATE.unlink()
    except OSError:
        pass
    if had_alert:
        _notify("info", "记忆同步已恢复",
                "memsearch → Hindsight 同步重新工作（本次推送 %d 份）。" % pushed)


def doc_exists(bank: str, did: str) -> bool:
    try:
        req("GET", f"/v1/default/banks/{q(bank)}/documents/{q(did)}", timeout=10)
        return True
    except urllib.error.HTTPError as e:
        return e.code != 404
    except Exception:  # noqa: BLE001
        return True

def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--only", help="只同步某个 repo 名或 bank")
    args = ap.parse_args()

    try:
        code, _ = req("GET", "/health", timeout=5)
        if code != 200:
            log(f"SKIP：Hindsight daemon 不健康（{code}）")
            return 0
    except Exception as e:  # noqa: BLE001
        log(f"SKIP：Hindsight daemon 不可达：{e}")
        return 0

    if not args.force and not args.dry_run and not llm_reachable():
        host = llm_host()
        reason = "LLM 后端不可达（%s）" % ("%s:%s" % host if host else "未配置 base_url")
        log(f"SKIP：{reason}，本轮不排队；上线后自动补推")
        note_skip(reason)
        return 0

    state = json.loads(STATE.read_text()) if STATE.exists() else {}
    # 清理「推过但文档没落地」的陈旧状态（例如上次 LLM 离线导致 extraction 失败）
    now_ts = datetime.now(timezone.utc)
    for key in list(state):
        entry = state[key]
        try:
            age = (now_ts - datetime.fromisoformat(entry["pushed_at"])).total_seconds()
        except Exception:  # noqa: BLE001
            age = 0
        bank_from_key = key.split("|", 1)[0]
        if age > 3600 and not doc_exists(bank_from_key, entry["doc_id"]):
            state.pop(key, None)

    pushed = skipped = failed = 0
    now = datetime.now(timezone(timedelta(hours=8))).isoformat(timespec="seconds")

    for repo, bank in REPOS:
        if args.only and args.only not in (repo.name, bank):
            continue
        for rel in FILES:
            f = repo / rel
            if not f.exists():
                continue
            try:
                content = f.read_text(errors="replace")
            except OSError as e:
                log(f"FAIL 读取 {f}: {e}")
                failed += 1
                continue
            if len(content.strip()) < 20:
                continue
            sha = hashlib.sha256(content.encode()).hexdigest()
            key = f"{bank}|{rel}"
            prev = state.get(key, {})
            if not args.force and prev.get("sha") == sha:
                skipped += 1
                continue

            did = f"memsearch:{repo.name}:{rel}"
            tags = ["source:memsearch", "knowledge:decision" if "PROJECT" in rel else "knowledge:convention"]
            payload = {
                "items": [{
                    "content": content,
                    "context": f"memsearch semantic memory · {repo.name} · {rel}",
                    "document_id": did,
                    "tags": tags,
                    "strategy": "document",
                    "observation_scopes": "shared",
                }],
                "async": True,
            }
            log(f"{'DRY ' if args.dry_run else ''}PUSH {bank} {rel} sha={sha[:8]} doc={did}")
            if args.dry_run:
                continue
            try:
                try:
                    req("DELETE", f"/v1/default/banks/{q(bank)}/documents/{q(did)}")
                except urllib.error.HTTPError as e:
                    if e.code != 404:
                        raise
                code, body = req("POST", f"/v1/default/banks/{q(bank)}/memories", payload, timeout=60)
                if code not in (200, 201, 202):
                    raise RuntimeError(f"HTTP {code}: {body[:200]}")
                state[key] = {"sha": sha, "doc_id": did, "pushed_at": now}
                pushed += 1
            except Exception as e:  # noqa: BLE001
                log(f"FAIL 推送 {bank} {rel}: {e}")
                failed += 1

    if not args.dry_run:
        STATE.parent.mkdir(parents=True, exist_ok=True)
        tmp = STATE.with_suffix(".tmp")
        tmp.write_text(json.dumps(state, ensure_ascii=False, indent=1))
        tmp.replace(STATE)
    if not args.dry_run:
        clear_skip(pushed)
    log(f"DONE pushed={pushed} skipped={skipped} failed={failed}")
    return 1 if failed else 0

if __name__ == "__main__":
    sys.exit(main())
