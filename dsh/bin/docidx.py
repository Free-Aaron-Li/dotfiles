#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""docidx — ~/Documents 全文索引 / 全局归纳 / 脱敏审核（先生 2026-11-03 令）

三条铁律（先生 2026-11-03 定）
1. 分类照旧：文件按主题留在 ~/Documents 各业务目录，索引只做旁挂，不搬不改文件。
2. 不批量拉回离线文件：只对本地可读文件做全文与归纳；离线文件按需单个 brctl 拉回。
3. 输出一律过脱敏 + 留审核痕迹：任何打印到终端/会话的正文都先 scrub()，
   并把「查了什么、命中多少、抹掉几处」写进 audit.jsonl。

子命令
  build / update            建/增量更新索引
  find 词...                检索（文件名 > 路径 > 正文），输出已脱敏
  digest 词...              全局归纳素材（每份本地可读文件一段摘要，已脱敏）
  open 词... | --path X     打开单个文件打印正文（已脱敏；离线会自动拉回）
  stats                     索引概览 + 全文覆盖率
  audit [N]                 最近 N 条审核记录
  hydrate                   手动补全（默认不跑，先生要求不批量拉回）
"""
import argparse
import html
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
import zipfile
from pathlib import Path

# launchd 下 PATH 极简，pdftotext/textutil 会找不到 → 自己补上
os.environ["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + os.environ.get("PATH", "/usr/bin:/bin")

ROOT = Path(os.environ.get("DOCIDX_ROOT", "/Users/lijc/Documents")).expanduser()
DB = Path(os.environ.get("DOCIDX_DB", str(ROOT / ".index" / "documents.db")))
AUDIT = Path(os.environ.get("DOCIDX_AUDIT", "~/.dsh/logs/docidx/audit.jsonl")).expanduser()
AUDIT_FALLBACK = Path("~/env/life/logs/docidx/audit.jsonl").expanduser()
SKIP_DIR_NAMES = {".index", ".git", "node_modules", "__pycache__", ".Trash", ".Spotlight-V100"}
SKIP_DIR_SUFFIX = (".sparsebundle",)
MAX_TEXT = 200_000
PDF_MAX_PAGES = 40
TIMEOUT = 30

ZIP_PARTS = re.compile(
    r"^(word/document\.xml|word/(header|footer)\d*\.xml|ppt/slides/slide\d+\.xml|"
    r"ppt/notesSlides/notesSlide\d+\.xml|xl/sharedStrings\.xml|xl/worksheets/sheet\d+\.xml)$")
TEXT_EXT = {".md", ".markdown", ".txt", ".csv", ".tsv", ".json", ".xml", ".html", ".htm",
            ".yaml", ".yml", ".py", ".sh", ".js", ".css", ".log", ".ini", ".conf"}
OFFICE_ZIP_EXT = {".docx", ".docm", ".dotx", ".dotm", ".wpt", ".pptx", ".ppsx", ".potx",
                  ".xlsx", ".xlsm", ".xltx"}

# ---------------------------------------------------------------- 脱敏（审核前置）
# 顺序有意义：先 18 位身份证，再手机号，再 16–19 位账号，再邮箱，最后通用密钥。
_RULES = [
    ("idcard",  re.compile(r"(?<![0-9A-Za-z])(\d{17}[0-9Xx])(?![0-9A-Za-z])")),
    ("phone",   re.compile(r"(?<!\d)(1[3-9]\d{9})(?!\d)")),
    ("account", re.compile(r"(?<!\d)(\d{16,19})(?!\d)")),
    ("email",   re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")),
    ("secret",  re.compile(r"(?i)((?:密码|口令|密钥|令牌|账号密码|token|secret|api[_-]?key|"
                           r"access[_-]?key)\s*[:：=]\s*)(\S{3,})")),
]


def scrub(text):
    """返回 (脱敏后的文本, {类别: 次数})。原文绝不外流。"""
    if not text:
        return "", {}
    counts = {}
    out = text
    for label, rx in _RULES:
        def _rep(m, label=label):
            counts[label] = counts.get(label, 0) + 1
            if label == "secret":
                return m.group(1) + "[已屏蔽]"
            return "[" + label + ":已屏蔽]"
        out = rx.sub(_rep, out)
    return out, counts


def audit(cmd, args, hits=None, redactions=None, extra=None):
    """审核痕迹：每次查询/打开都落一行 JSONL。"""
    rec = None
    try:
        rec = {"ts": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "cmd": cmd,
               "args": {k: (scrub(str(v))[0] if isinstance(v, str) else v)
                        for k, v in args.items()},
               "hits": hits, "redactions": redactions or {}}
        if extra:
            rec.update(extra)
    except Exception:
        return
    for target in (AUDIT, AUDIT_FALLBACK):
        try:
            target.parent.mkdir(parents=True, exist_ok=True)
            with open(target, "a", encoding="utf-8") as fh:
                fh.write(json.dumps(rec, ensure_ascii=False) + "\n")
            return
        except Exception:
            continue


# ---------------------------------------------------------------- 抽取
def _clean(s):
    s = s.replace("\x00", " ")
    s = re.sub(r"[ \t\u00a0\u3000]+", " ", s)
    s = re.sub(r"\n{2,}", "\n", s)
    return s.strip()[:MAX_TEXT]


def _from_zip_office(p):
    out = []
    with zipfile.ZipFile(p) as z:
        names = sorted(n for n in z.namelist() if ZIP_PARTS.match(n))
        for n in names[:120]:
            try:
                raw = z.read(n).decode("utf-8", "ignore")
            except Exception:
                continue
            raw = re.sub(r"</(w:p|a:p|w:tr)>", "\n", raw)
            out.append(html.unescape(re.sub(r"<[^>]+>", " ", raw)))
    return _clean("\n".join(out))


def _from_pdf(p):
    r = subprocess.run(["pdftotext", "-layout", "-f", "1", "-l", str(PDF_MAX_PAGES), str(p), "-"],
                       capture_output=True, timeout=TIMEOUT)
    return _clean(r.stdout.decode("utf-8", "ignore"))


def _from_doc(p):
    r = subprocess.run(["textutil", "-convert", "txt", "-stdout", str(p)],
                       capture_output=True, timeout=TIMEOUT)
    return _clean(r.stdout.decode("utf-8", "ignore"))


def _materialize(p, timeout=180):
    """iCloud dataless 占位：brctl download 拉回，并轮询到本地可读。"""
    subprocess.run(["brctl", "download", str(p)], capture_output=True, timeout=60)
    t0 = time.time()
    while time.time() - t0 < timeout:
        r = subprocess.run(["ls", "-lO", str(p)], capture_output=True, text=True)
        if "dataless" not in r.stdout:
            return True
        time.sleep(1)
    return False


def extract(p):
    ext = p.suffix.lower()
    try:
        return _extract_once(p, ext)
    except (zipfile.BadZipFile, OSError) as e:
        if ext in OFFICE_ZIP_EXT:
            _materialize(p)          # 可能是 iCloud 占位，拉回后重试一次
            try:
                return _extract_once(p, ext)
            except Exception as e2:  # noqa: BLE001
                return "", "error:" + type(e2).__name__
        return "", "error:" + type(e).__name__
    except subprocess.TimeoutExpired:
        return "", "timeout"
    except Exception as e:  # noqa: BLE001
        return "", "error:" + type(e).__name__


def _extract_once(p, ext):
    try:
        if ext in TEXT_EXT:
            return _clean(p.read_text(encoding="utf-8", errors="ignore")), "ok"
        if ext in OFFICE_ZIP_EXT:
            t = _from_zip_office(p)
            return t, ("ok" if t else "empty")
        if ext == ".pdf":
            t = _from_pdf(p)
            return t, ("ok" if t else "empty")
        if ext == ".doc":
            t = _from_doc(p)
            return t, ("ok" if t else "empty")
        return "", "name-only"
    except subprocess.TimeoutExpired:
        raise
    except Exception:
        raise


# ---------------------------------------------------------------- 存储
SCHEMA = """
CREATE TABLE IF NOT EXISTS docs(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  path TEXT UNIQUE NOT NULL, name TEXT NOT NULL, topic TEXT, sub TEXT, ext TEXT,
  size INTEGER, mtime REAL, text TEXT, status TEXT);
CREATE INDEX IF NOT EXISTS ix_topic ON docs(topic);
CREATE INDEX IF NOT EXISTS ix_ext ON docs(ext);
CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT);
"""


def connect(create=True):
    if create:
        DB.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(DB))
    conn.executescript(SCHEMA)
    return conn


def iter_files(root):
    for dirpath, dirnames, filenames in os.walk(root, onerror=lambda e: None):
        dirnames[:] = [d for d in dirnames
                       if d not in SKIP_DIR_NAMES and not d.startswith(".")
                       and not d.endswith(SKIP_DIR_SUFFIX)]
        for fn in filenames:
            if fn == ".DS_Store" or fn.startswith("._"):
                continue
            yield Path(dirpath) / fn


def row_of(p):
    rel = p.relative_to(ROOT)
    parts = rel.parts
    st = p.stat()
    return dict(path=str(rel), name=p.name,
                topic=parts[0] if len(parts) > 1 else "",
                sub=parts[1] if len(parts) > 2 else "",
                ext=p.suffix.lower()[1:], size=st.st_size, mtime=st.st_mtime)


def build(full=False):
    conn = connect()
    known = {r[0]: (r[1], r[2]) for r in conn.execute("SELECT path, mtime, size FROM docs")}
    seen, added, changed, failed = set(), 0, 0, []
    t0 = time.time()
    for p in iter_files(ROOT):
        try:
            r = row_of(p)
        except OSError as e:
            failed.append(str(p) + ": " + type(e).__name__)
            continue
        seen.add(r["path"])
        old = known.get(r["path"])
        if not full and old and abs(old[0] - r["mtime"]) < 1e-6 and old[1] == r["size"]:
            continue
        text, status = extract(p)
        prev = conn.execute("SELECT status FROM docs WHERE path=?", (r["path"],)).fetchone()
        if not text and prev and (prev[0] or "").startswith("ocr"):
            continue  # 已由 OCR 补全全文，别被空文本层覆盖（docidx_ocr.py）
        conn.execute(
            """INSERT INTO docs(path,name,topic,sub,ext,size,mtime,text,status)
               VALUES(:path,:name,:topic,:sub,:ext,:size,:mtime,:text,:status)
               ON CONFLICT(path) DO UPDATE SET
                 name=excluded.name, topic=excluded.topic, sub=excluded.sub, ext=excluded.ext,
                 size=excluded.size, mtime=excluded.mtime, text=excluded.text,
                 status=excluded.status""",
            dict(r, text=text, status=status))
        changed += 1 if old else 0
        added += 0 if old else 1
        if status.startswith(("error", "timeout")):
            failed.append(r["path"] + ": " + status)
    removed = [k for k in known if k not in seen]
    conn.executemany("DELETE FROM docs WHERE path=?", [(k,) for k in removed])
    conn.execute("INSERT OR REPLACE INTO meta VALUES('built_at',?)", (str(time.time()),))
    conn.execute("INSERT OR REPLACE INTO meta VALUES('root',?)", (str(ROOT),))
    conn.commit()
    total = conn.execute("SELECT COUNT(*) FROM docs").fetchone()[0]
    conn.close()
    result = {"total": total, "added": added, "changed": changed,
              "removed": len(removed), "failed": failed,
              "seconds": round(time.time() - t0, 1), "db": str(DB)}
    audit("build", {"full": full}, total, {},
          {"added": added, "changed": changed, "removed": len(removed),
           "failed": len(failed), "seconds": result["seconds"]})
    return result


# ---------------------------------------------------------------- 检索
def _snippet(text, terms, span=90):
    low, pos = text.lower(), -1
    for t in terms:
        pos = low.find(t.lower())
        if pos >= 0:
            break
    if pos < 0:
        return ""
    a, b = max(0, pos - 40), min(len(text), pos + span)
    s = text[a:b].replace("\n", " ")
    return ("…" if a else "") + s + ("…" if b < len(text) else "")


def _rows():
    conn = connect()
    rows = conn.execute(
        "SELECT path,name,topic,sub,ext,size,mtime,text,status FROM docs").fetchall()
    conn.close()
    return rows


def find(terms, topic=None, exts=None, since=None, limit=20, need_text=False):
    rows = _rows()
    if topic:
        rows = [r for r in rows if r[2] == topic or r[2].startswith(topic)]
    if exts:
        rows = [r for r in rows if r[4] in exts]
    if since:
        cut = time.time() - since * 86400
        rows = [r for r in rows if r[6] >= cut]
    hits = []
    for path, name, tpc, sub, ext, size, mtime, text, status in rows:
        if need_text and not text:
            continue
        hn, hp, ht = name.lower(), path.lower(), (text or "").lower()
        score, ok = 0, True
        for t in terms:
            tl = t.lower()
            if tl in hn:
                score += 100
            elif tl in hp:
                score += 20
            elif tl in ht:
                score += min(ht.count(tl), 20)
            else:
                ok = False
                break
        if ok:
            hits.append((score, mtime, dict(path=path, name=name, topic=tpc, sub=sub, ext=ext,
                                            size=size, mtime=mtime, status=status,
                                            has_text=bool(text),
                                            snippet=_snippet(text or "", terms))))
    hits.sort(key=lambda x: (-x[0], -x[1]))
    return [h[2] for h in hits[:limit]]


def human(n):
    n = float(n or 0)
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return ("%.0f%s" % (n, unit)) if unit == "B" else ("%.1f%s" % (n, unit))
        n /= 1024.0


def _print_hits(hits):
    for h in hits:
        ts = time.strftime("%Y-%m-%d %H:%M", time.localtime(h["mtime"]))
        st = h.get("status") or ""
        if st.startswith("ocr"):
            tag = h["ext"] + ("/OCR" + ("·低置信" if st == "ocr-lowconf" else ""))
        else:
            tag = h["ext"] + ("/有全文" if h["has_text"] else "/仅文件名")
        print("· " + h["path"])
        print("  " + human(h["size"]) + "  " + ts + "  [" + tag + "]")
        if h["snippet"]:
            clean, counts = scrub(h["snippet"])
            print("  " + clean)
            if counts:
                print("  （摘要已脱敏 " + str(counts) + "）")


def cmd_find(args):
    t0 = time.time()
    hits = find(args.terms, args.topic, set(args.ext.lower().split(",")) if args.ext else None,
                args.since, args.limit)
    if args.json:
        print(json.dumps([dict(h, snippet=scrub(h["snippet"])[0]) for h in hits],
                         ensure_ascii=False, indent=1))
    elif not hits:
        print("未命中：「" + " ".join(args.terms) + "」")
    else:
        print("命中 %d 条（文件名优先，其次路径，再次正文）\n" % len(hits))
        _print_hits(hits)
    audit("find", {"terms": " ".join(args.terms), "topic": args.topic, "ext": args.ext,
                   "limit": args.limit}, len(hits), {},
          {"ms": int((time.time() - t0) * 1000)})
    return 0 if hits else 1


def cmd_digest(args):
    """全局归纳素材：只取本地有全文的文件，逐份给一段脱敏摘要 + 覆盖统计。"""
    t0 = time.time()
    hits = find(args.terms, args.topic, set(args.ext.lower().split(",")) if args.ext else None,
                args.since, args.limit, need_text=True)
    red, topics, payload = {}, {}, []
    if not args.json:
        print("主题：「" + " ".join(args.terms) + "」　覆盖 %d 份本地可读文件"
              "（离线文件不计入归纳）" % len(hits))
        print("=" * 64)
    for h in hits:
        raw = h["snippet"] or _head(h["path"])
        toks = raw.split()
        if (not raw or len(raw.strip()) < 80
                or (len(toks) >= 3 and len(set(toks)) <= 2)):
            raw = "（无有效文本层：扫描件或离线文件，不计入归纳）"
        clean, counts = scrub(raw)
        for k, v in counts.items():
            red[k] = red.get(k, 0) + v
        topics[h["topic"]] = topics.get(h["topic"], 0) + 1
        if args.json:
            payload.append({"path": h["path"], "topic": h["topic"], "size": h["size"],
                            "mtime": h["mtime"], "excerpt": clean})
        else:
            ts = time.strftime("%Y-%m-%d", time.localtime(h["mtime"]))
            print("\n### " + h["path"] + "｜" + human(h["size"]) + "｜" + ts)
            print(clean)
    if args.json:
        print(json.dumps({"query": args.terms, "topics": topics, "files": payload,
                          "redactions": red}, ensure_ascii=False, indent=1))
    else:
        print("\n" + "=" * 64)
        print("主题分布：" + "　".join(k + ":" + str(v) for k, v in
                                 sorted(topics.items(), key=lambda x: -x[1])))
        print("脱敏：" + (str(red) if red else "无命中") + "　（原文未出库，只有摘要经 scrub 后打印）")
    audit("digest", {"terms": " ".join(args.terms), "topic": args.topic,
                     "limit": args.limit}, len(hits), red,
          {"ms": int((time.time() - t0) * 1000)})
    return 0 if hits else 1


def _head(path, n=160):
    conn = connect()
    row = conn.execute("SELECT substr(text,1,?) FROM docs WHERE path=?", (n, path)).fetchone()
    conn.close()
    return (row[0] or "") if row else ""


def _brctl_download(p, wait=0.0):
    try:
        subprocess.run(["brctl", "download", str(p)], capture_output=True, timeout=180)
    except Exception:
        return False
    if wait:
        time.sleep(wait)
    try:
        with open(p, "rb") as fh:
            fh.read(4)
        return True
    except OSError:
        return False


def cmd_open(args):
    if args.path:
        target = args.path
    else:
        hits = find(args.terms, args.topic, None, None, 1)
        if not hits:
            print("未命中：「" + " ".join(args.terms) + "」")
            audit("open", {"terms": " ".join(args.terms)}, 0, {})
            return 1
        target = hits[0]["path"]
    fp = ROOT / target
    if not fp.exists():
        print("文件不存在：" + str(fp))
        return 1
    text, status = extract(fp)
    pulled = False
    if not text:
        print("[" + status + "] 尝试从 iCloud 拉回本地…")
        pulled = _brctl_download(fp, 3.0)
        text, status = extract(fp)
    clean, counts = scrub(text[:args.chars])
    head = "文件：" + target + chr(10) + "状态：" + status + "  大小：" + human(fp.stat().st_size)
    if pulled:
        head += "  （已拉回本地）"
    print(head)
    print("-" * 60)
    if clean:
        print(clean)
        if text and len(text) > args.chars:
            print("\n…（正文共 %d 字，已截断到 %d）" % (len(text), args.chars))
        if counts:
            print("\n〔审核〕已脱敏 " + str(counts) + "；原始正文未外流")
    else:
        print("（无文本层：可能是扫描件，或文件仍处于 dataless 离线状态）")
    audit("open", {"path": target}, 1, counts, {"chars": args.chars, "pulled": pulled})
    return 0


def cmd_stats(_args):
    conn = connect()
    total = conn.execute("SELECT COUNT(*) FROM docs").fetchone()[0]
    size = conn.execute("SELECT COALESCE(SUM(size),0) FROM docs").fetchone()[0]
    withtext = conn.execute(
        "SELECT COUNT(*) FROM docs WHERE text IS NOT NULL AND length(text)>0").fetchone()[0]
    built = conn.execute("SELECT v FROM meta WHERE k='built_at'").fetchone()
    print("根目录 " + str(ROOT))
    print("索引库 " + str(DB) + "（" + (human(DB.stat().st_size) if DB.exists() else "未建") + "）")
    print("文件 %d 个，合计 %s；全文可用 %d 个（%d%%），其余仅文件名（离线/扫描件）"
          % (total, human(size), withtext, withtext * 100 // max(total, 1)))
    if built:
        print("上次构建 "
              + time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(float(built[0]))))
    print("\n按主题：")
    for t, n in conn.execute("SELECT COALESCE(topic,'(根)'), COUNT(*) FROM docs GROUP BY topic "
                             "ORDER BY COUNT(*) DESC"):
        print("  %4d  %s" % (n, t))
    print("\n按类型：" + "  ".join(e + ":" + str(n) for e, n in
                             conn.execute("SELECT ext,COUNT(*) FROM docs GROUP BY ext "
                                          "ORDER BY COUNT(*) DESC LIMIT 12")))
    off = conn.execute("SELECT COUNT(*) FROM docs WHERE status LIKE 'error%'").fetchone()[0]
    if off:
        print("\n离线（dataless，仅文件名可搜）%d 个 —— 按需 docidx.py open 会自动拉回" % off)
        try:
            o = conn.execute("SELECT count(*), sum(low_conf>0), avg(mean_conf) FROM ocr_docs WHERE status LIKE 'ocr%'").fetchone()
            if o and o[0]:
                print("OCR 补全：%s 份 PDF（其中低置信 %s 份，平均置信 %s）—— 详见 docidx_ocr.py --stats"
                      % (o[0], o[1] or 0, ("%.3f" % o[2]) if o[2] else "-"))
        except sqlite3.OperationalError:
            pass
    conn.close()
    return 0


def _audit_files():
    return [x for x in (AUDIT, AUDIT_FALLBACK) if x.exists()]


def cmd_audit(args):
    files = _audit_files()
    if not files:
        print("暂无审核记录（" + str(AUDIT) + "）")
        return 0
    lines = []
    for f in files:
        lines.extend(f.read_text(encoding="utf-8").strip().splitlines())
    lines = sorted(lines)[-args.n:]
    for ln in lines:
        try:
            r = json.loads(ln)
        except Exception:
            continue
        red = r.get("redactions") or {}
        print("%s  %-7s hits=%s  args=%s%s" % (r.get("ts", ""), r.get("cmd", ""),
                                               r.get("hits"), r.get("args"),
                                               ("  redactions=" + str(red)) if red else ""))
    print("\n共 %d 条；日志 %s" % (len(lines), " / ".join(str(f) for f in files)))
    return 0


def hydrate(limit=50, max_mb=300.0, topic=None, wait=2.0):
    conn = connect()
    rows = conn.execute("SELECT path, size FROM docs WHERE status LIKE 'error%' "
                        "OR status='empty'").fetchall()
    if topic:
        rows = [r for r in rows if r[0].split("/")[0].startswith(topic)]
    rows.sort(key=lambda r: r[1] or 0)
    budget, picked, used = max_mb * 1048576, [], 0
    for path, size in rows:
        if len(picked) >= limit or used + (size or 0) > budget:
            break
        picked.append((path, size or 0))
        used += (size or 0)
    fixed = 0
    for path, _ in picked:
        fp = ROOT / path
        if not _brctl_download(fp, wait):
            continue
        text, status = extract(fp)
        if text:
            conn.execute("UPDATE docs SET text=?, status=? WHERE path=?", (text, status, path))
            fixed += 1
    conn.commit()
    conn.close()
    audit("hydrate", {"topic": topic, "limit": limit},
          extra={"tried": len(picked), "fixed": fixed})
    return {"tried": len(picked), "fixed": fixed, "mb": round(used / 1048576, 1)}


def cmd_hydrate(args):
    r = hydrate(args.limit, args.max_mb, args.topic, args.wait)
    print("尝试下载 %d 个（约 %s MB），补全 %d 个全文"
          % (r["tried"], r["mb"], r["fixed"]))
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(prog="docidx", description="~/Documents 全文索引（含脱敏审核）")
    sub = ap.add_subparsers(dest="cmd")
    b = sub.add_parser("build")
    b.add_argument("--full", action="store_true")
    sub.add_parser("update")
    f = sub.add_parser("find")
    f.add_argument("terms", nargs="+")
    f.add_argument("--topic")
    f.add_argument("--ext")
    f.add_argument("--since", type=float)
    f.add_argument("--limit", type=int, default=20)
    f.add_argument("--json", action="store_true")
    dg = sub.add_parser("digest", help="全局归纳素材（仅本地可读文件，输出脱敏）")
    dg.add_argument("terms", nargs="+")
    dg.add_argument("--topic")
    dg.add_argument("--ext")
    dg.add_argument("--since", type=float)
    dg.add_argument("--limit", type=int, default=10)
    dg.add_argument("--json", action="store_true")
    o = sub.add_parser("open")
    o.add_argument("terms", nargs="*")
    o.add_argument("--path")
    o.add_argument("--topic")
    o.add_argument("--chars", type=int, default=4000)
    sub.add_parser("stats")
    a = sub.add_parser("audit")
    a.add_argument("n", nargs="?", type=int, default=20)
    h = sub.add_parser("hydrate")
    h.add_argument("--limit", type=int, default=50)
    h.add_argument("--max-mb", type=float, default=300.0)
    h.add_argument("--topic")
    h.add_argument("--wait", type=float, default=2.0)
    args = ap.parse_args(argv)
    cmd = args.cmd or "update"
    if cmd in ("build", "update"):
        r = build(full=getattr(args, "full", False))
        print("索引完成：%d 个文件（新增 %d、更新 %d、移除 %d），耗时 %ss"
              % (r["total"], r["added"], r["changed"], r["removed"], r["seconds"]))
        for line in r["failed"]:
            print("  ! " + line)
        return 0
    if cmd == "find":
        return cmd_find(args)
    if cmd == "digest":
        return cmd_digest(args)
    if cmd == "open":
        return cmd_open(args)
    if cmd == "stats":
        return cmd_stats(args)
    if cmd == "audit":
        return cmd_audit(args)
    if cmd == "hydrate":
        return cmd_hydrate(args)
    ap.print_help()
    return 1


if __name__ == "__main__":
    sys.exit(main())
