#!/usr/bin/env python3
"""hindsight-consolidation-arity-guard — A 方案（batch=1）回归看守

每次运行只做三件小事：
  ① 回归：新批次出现 "(2 memories" ⇒ batch_size 不再为 1（多半切档把 env 覆盖回去了）⇒ alert
  ② 回归：新日志出现 JSON 硬截断（Unterminated string / JSONDecodeError）⇒ alert
  ③ 取证：累计 ≥5 批且全为 1 条、零截断 ⇒ 播报一次「行为证据成立」，此后不再重复

状态：~/.dsh/hindsight-consolidation-arity.state（offset / positive_reported）
轮转：日志变小视为轮转，offset 归零。
退出码恒为 0（作业外壳 job-run.sh 对非 0 会再发 alert）。
"""
import json, os, re, subprocess, sys, time

HOME = os.path.expanduser("~")
LOG    = os.environ.get("HAG_LOG") or f"{HOME}/.hindsight/profiles/coding-agent.log"
STATE  = os.environ.get("HAG_STATE") or f"{HOME}/.dsh/hindsight-consolidation-arity.state"
DRY    = os.environ.get("HAG_DRY") == "1"      # 测试用：只打印不播报
NOTIFY = f"{HOME}/.files/dsh/bin/lib/notify.sh"
TAG    = "hindsight-consolidation-arity-guard"
BASELINE = "2026-10-16 19:22:00"      # A 方案生效点（daemon 重启完成）

BATCH  = re.compile(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}).*\[CONSOLIDATION\].*llm_batch #(\d+) \((\d+) memories")
LLMSEC = re.compile(r"llm=([0-9.]+)s")
TOKENS = re.compile(r"input_tokens=~(\d+)")
TSRE   = re.compile(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})")

def notify(level, title, message, points=None, cause=None, advice=None):
    if DRY:
        print(f"[DRY] {level} | {title} | {message} | {points} | {advice}")
        return
    persona = "anna" if level == "info" else "kagemusha"
    cmd = [NOTIFY, level, title, message, "--component", TAG, "--persona", persona]
    if points: cmd += ["--points", points]
    if cause:  cmd += ["--cause", cause]
    if advice: cmd += ["--advice", advice]
    try:
        subprocess.run(cmd, capture_output=True, timeout=30)
    except Exception as e:
        print(f"notify 失败: {e}", file=sys.stderr)

def main():
    try:
        st = json.load(open(STATE))
    except Exception:
        st = {"offset": 0, "positive_reported": False}
    if not os.path.exists(LOG):
        print(f"{time.strftime('%F %T')} 跳过：日志不存在"); return 0

    size = os.path.getsize(LOG)
    off  = int(st.get("offset") or 0)
    if size < off:
        off = 0                      # 轮转
    with open(LOG, "r", encoding="utf-8", errors="replace") as f:
        f.seek(off); chunk = f.read()
    st["offset"] = size

    arity, trunc, samples = {}, 0, []
    for line in chunk.splitlines():
        m = BATCH.match(line)
        if m:
            ts, n = m.group(1), int(m.group(3))
            if ts >= BASELINE:
                arity[n] = arity.get(n, 0) + 1
                s, t = LLMSEC.search(line), TOKENS.search(line)
                samples.append((n, s.group(1) if s else "?", t.group(1) if t else "?"))
        if "Unterminated string" in line or "JSONDecodeError" in line:
            mt = TSRE.match(line)
            if mt and mt.group(1) >= BASELINE:
                trunc += 1

    total = sum(arity.values())
    n2    = arity.get(2, 0) + sum(v for k, v in arity.items() if k > 2)
    print(f"{time.strftime('%F %T')} 新增批次={total} 元数分布={dict(sorted(arity.items()))} 截断={trunc}")

    if trunc > 0:
        notify("alert", "hindsight consolidation 又出现 JSON 硬截断",
               f"A 方案生效后仍出现 {trunc} 次输出截断（Unterminated string / JSONDecodeError）",
               points=f"本批新增批次 {total} 个；元数分布 {dict(sorted(arity.items()))}",
               cause="单批输出需求仍越过 num_predict 上限（8192），或档位文件被覆盖导致参数回退",
               advice="复核三档 env 的 BATCH_SIZE / SOURCE_FACTS / MAX_COMPLETION；必要时继续下调 batch")
    if n2 > 0:
        notify("alert", "hindsight A 方案可能已被回退（批次又出现多条记忆）",
               f"新批次中出现 {n2} 个「2 条及以上记忆」的批次，而 batch_size 应为 1",
               points=f"元数分布 {dict(sorted(arity.items()))}；总数 {total}",
               cause="多半是切档（hindsight-route.sh 的 cp）覆盖了主 env，或 daemon 未重启",
               advice="核对三档 env 的 HINDSIGHT_API_CONSOLIDATION_LLM_BATCH_SIZE 是否仍为 1")
    if (not st.get("positive_reported")) and total >= 5 and n2 == 0 and trunc == 0:
        tail = "；".join(f"{n}条 耗时{s}s in~{t}" for n, s, t in samples[-3:])
        notify("info", "hindsight A 方案行为证据成立",
               f"A 方案生效后累计 {total} 个 consolidation 批次，元数全部为 1，截断 0 次",
               points=f"元数分布 {dict(sorted(arity.items()))}；近期样本：{tail}",
               advice="无需处理。此后若再出现 2 条批次或截断，本看守会立刻告警")
        st["positive_reported"] = True

    try:
        os.makedirs(os.path.dirname(STATE), exist_ok=True)
        json.dump(st, open(STATE, "w"), ensure_ascii=False)
    except Exception as e:
        print(f"状态写失败: {e}", file=sys.stderr)
    return 0

if __name__ == "__main__":
    sys.exit(main())
