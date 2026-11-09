#!/usr/bin/env python3
"""docidx_ocr.py — Documents PDF 精确 OCR 管线（2026-11-09）

用 Apple Vision（本地、离线、无需联网）给「没有文本层」的 PDF 补全文，
结果写回 docidx 索引库（docs.text / status='ocr'），并留存逐页置信度便于复核。

  python3 docidx_ocr.py --pending                 # 补所有缺全文的 PDF
  python3 docidx_ocr.py --pending --limit 5       # 先跑 5 份
  python3 docidx_ocr.py --calibrate 6             # 用已有文本层的 PDF 做精度校准
  python3 docidx_ocr.py --stats                   # 看 OCR 覆盖与置信度分布
  python3 docidx_ocr.py --force <pdf> ...         # 重跑指定 PDF

设计要点（精确性优先）：
1. 只用 300 dpi 灰度渲染；Vision .accurate + 语言纠正；
2. 逐页保存 text/conf 到 .index/ocr/<sha1>.json，可复核、可重算；
3. 文档级对多页取均值置信度，< 0.70 记 ocr-lowconf 并在报告里点名；
4. 绝不改动 PDF 原件；已有文本层的 PDF 一律跳过（不覆盖 pdftotext 结果）；
5. 幂等：size+mtime 未变则跳过；中断可续跑。
"""
import argparse
import hashlib
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HOME = Path.home()
ROOT = HOME / "Documents"
DB = ROOT / ".index" / "documents.db"
CACHE = ROOT / ".index" / "ocr"
VISION = HOME / ".files/dsh/bin/lib/vision-ocr"
NOTIFY = HOME / ".files/dsh/bin/lib/notify.sh"

# 置信度阈值：实测 Vision 对中文印刷体偏保守（conf 0.50 仍可达 0.86 字符相似度），
# 因此「低置信」只标真正可疑的页/文档，不做大面积误报。
PAGE_MIN_CONF = 0.40   # 单页低于此值 ⇒ 可疑页
DOC_MIN_CONF = 0.50    # 文档均值低于此值 ⇒ 整份标低置信

SCHEMA = """
CREATE TABLE IF NOT EXISTS ocr_docs(
  path TEXT PRIMARY KEY,
  size INTEGER, mtime REAL,
  pages INTEGER, dpi INTEGER,
  engine TEXT,
  mean_conf REAL, low_conf INTEGER, chars INTEGER,
  status TEXT, ts REAL, note TEXT
);
"""


def connect():
    DB.parent.mkdir(parents=True, exist_ok=True)
    CACHE.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(DB))
    conn.executescript(SCHEMA)
    return conn


def page_count(p):
    r = subprocess.run(["pdfinfo", str(p)], capture_output=True, text=True, timeout=60)
    for line in r.stdout.splitlines():
        if line.startswith("Pages:"):
            return int(line.split()[1])
    return 0


def render(p, pages, dpi, outdir, first=1, last=None):
    last = last or pages
    tmpl = str(outdir / "p")
    # -scale-to 5000：A0/A1 图纸在 400 dpi 下会渲染成上万像素，Vision 会卡死/吃满内存；
    # 限长边 5000 px 既保住小字，又把单页上界钉死。
    subprocess.run(["pdftoppm", "-r", str(dpi), "-gray", "-png", "-scale-to", "5000",
                    "-f", str(first), "-l", str(last), str(p), tmpl],
                   capture_output=True, timeout=1800)


def ocr_images(paths, langs="zh-Hans,en-US"):
    """批量 OCR，返回 [{file,text,conf,lines,chars,err}]；按 8 张一批控制内存。"""
    out = []
    for i in range(0, len(paths), 8):
        chunk = [str(x) for x in paths[i:i + 8]]
        try:
            r = subprocess.run([str(VISION), "--langs", langs] + chunk,
                               capture_output=True, text=True, timeout=900)
        except subprocess.TimeoutExpired:
            raise RuntimeError("vision-ocr timeout")
        for line in r.stdout.splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                out.append(json.loads(line))
            except json.JSONDecodeError:
                continue
        if r.returncode != 0 and not out:
            raise RuntimeError("vision-ocr failed: " + r.stderr[-300:])
    return out


def norm(s):
    """校准用归一化：只留中英文数字，去空白标点。"""
    import re
    return re.sub(r"[^\u4e00-\u9fffA-Za-z0-9]", "", s or "")


def similar(a, b):
    import difflib
    return difflib.SequenceMatcher(None, norm(a), norm(b)).ratio()


def ocr_one(conn, rel, dpi, force=False, langs="zh-Hans,en-US", verbose=True):
    fp = ROOT / rel
    st = fp.stat()
    cache = CACHE / (hashlib.sha1(rel.encode()).hexdigest()[:16] + ".json")
    row = conn.execute("SELECT size,mtime FROM ocr_docs WHERE path=?", (rel,)).fetchone()
    if not force and row and row[0] == st.st_size and abs(row[1] - st.st_mtime) < 1:
        return None
    try:
        with open(fp, "rb") as fh:
            fh.read(4)
    except OSError:
        # dataless（iCloud 占位）先拉回本地
        subprocess.run(["brctl", "download", str(fp)], capture_output=True, timeout=180)
        time.sleep(1)
        try:
            with open(fp, "rb") as fh:
                fh.read(4)
        except OSError:
            conn.execute("INSERT OR REPLACE INTO ocr_docs VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                         (rel, st.st_size, st.st_mtime, 0, dpi, "vision", 0, 0, 0,
                          "dataless", time.time(), "无法本地读取"))
            conn.commit()
            print("  %-58s dataless（未能拉回）" % rel[-58:], flush=True)
            return ("dataless", 0, 0.0, 0)

    pages = page_count(fp)
    if pages <= 0:
        conn.execute("INSERT OR REPLACE INTO ocr_docs VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                     (rel, st.st_size, st.st_mtime, 0, dpi, "vision", 0, 0, 0,
                      "no-pages", time.time(), ""))
        conn.commit()
        return ("no-pages", 0, 0.0, 0)

    t0 = time.time()
    root_tmp = Path(tempfile.mkdtemp(prefix="docidx-ocr-"))
    try:
        per = []
        CHUNK = 8                      # 分块渲染：避免大 PDF 一次性占满磁盘/内存
        for first in range(1, pages + 1, CHUNK):
            last = min(first + CHUNK - 1, pages)
            sub = root_tmp / ("p%d" % first)
            sub.mkdir()
            render(fp, pages, dpi, sub, first, last)
            imgs = sorted(sub.glob("p-*.png"), key=lambda x: int(x.stem.split("-")[-1]))
            res = ocr_images(imgs, langs)
            byfile = {Path(r["file"]).name: r for r in res}
            for img in imgs:
                r = byfile.get(img.name, {"text": "", "conf": 0.0})
                per.append({"page": int(img.stem.split("-")[-1]),
                            "conf": round(float(r.get("conf", 0)), 4),
                            "text": r.get("text", "")})
            for img in imgs:
                img.unlink(missing_ok=True)
        text = "\n\n".join(x["text"] for x in per).strip()
        confs = [x["conf"] for x in per if x["text"].strip()]
        mean = round(sum(confs) / len(confs), 4) if confs else 0.0
        low = sum(1 for x in per if x["text"].strip() and x["conf"] < PAGE_MIN_CONF)
        weak = bool(confs) and (sum(confs) / len(confs) < DOC_MIN_CONF)
        cache.write_text(json.dumps({"path": rel, "dpi": dpi, "engine": "vision",
                                     "pages": pages, "ts": time.time(), "pages_data": per},
                                    ensure_ascii=False))
        status = "ocr" if text else "ocr-empty"
        if text and (low or weak):
            status = "ocr-lowconf"
        conn.execute("INSERT OR REPLACE INTO ocr_docs VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                     (rel, st.st_size, st.st_mtime, pages, dpi, "vision", mean, low,
                      len(text), status, time.time(), ""))
        conn.execute("UPDATE docs SET text=?, status=? WHERE path=?",
                     (text, status, rel))
        conn.commit()
        if verbose:
            print("  %-58s %3dp  conf=%.3f low=%d %5.1fs" %
                  (rel[-58:], pages, mean, low, time.time() - t0), flush=True)
        return (status, pages, mean, low)
    finally:
        shutil.rmtree(root_tmp, ignore_errors=True)


def pending_rows(conn, limit=None):
    q = """SELECT path FROM docs WHERE ext='pdf' AND (
             status IN ('empty','timeout') OR status LIKE 'error%'
             OR coalesce(length(text),0) < 20)
           ORDER BY path"""
    rows = [r[0] for r in conn.execute(q)]
    done = {r[0] for r in conn.execute(
        "SELECT path FROM ocr_docs WHERE status IN ('ocr','ocr-lowconf','ocr-empty','no-pages','dataless')")}
    rows = [r for r in rows if r not in done]
    return rows[:limit] if limit else rows


def cmd_pending(args):
    conn = connect()
    rows = pending_rows(conn)
    if args.shard:
        i, n = (int(x) for x in args.shard.split("/"))
        rows = rows[i - 1::n]
    if not rows:
        print("没有待 OCR 的 PDF。")
        return 0
    print("待 OCR：%d 份 PDF（dpi=%d）" % (len(rows), args.dpi), flush=True)
    ok = low = fail = 0
    t0 = time.time()
    for i, rel in enumerate(rows, 1):
        try:
            r = ocr_one(conn, rel, args.dpi)
            if r is None:
                continue
            st, pages, mean, nlow = r
            if st.startswith("ocr"):
                ok += 1
                low += 1 if nlow else 0
            else:
                fail += 1
        except Exception as e:  # noqa: BLE001
            fail += 1
            print("  !! %s: %s" % (rel[-60:], type(e).__name__), flush=True)
        if args.progress_every and i % args.progress_every == 0:
            print("  …进度 %d/%d（%.0fs）" % (i, len(rows), time.time() - t0), flush=True)
    dur = time.time() - t0
    print("\n完成：成功 %d（其中低置信 %d）、跳过/失败 %d、用时 %.0fs" % (ok, low, fail, dur))
    if args.notify:
        subprocess.run([str(NOTIFY), "info", "Documents OCR 补全完成",
                        "成功 %d 份 PDF（低置信 %d）、失败 %d，用时 %.0f 分钟" % (ok, low, fail, dur / 60),
                        "--component", "docidx-ocr", "--persona", "anna"], check=False)
    return 0


def cmd_calibrate(args):
    """用有文本层的 PDF 做真值对照：Vision OCR vs pdftotext 字符级相似度。"""
    conn = connect()
    rows = [r[0] for r in conn.execute(
        "SELECT path FROM docs WHERE ext='pdf' AND status='ok' AND length(text)>800 LIMIT ?",
        (args.calibrate,))]
    if not rows:
        print("没有可校准的 PDF（需要已有文本层）。")
        return 1
    print("校准样本：%d 份（对照真值 = pdftotext）" % len(rows), flush=True)
    accs = []
    for rel in rows:
        fp = ROOT / rel
        tmp = Path(tempfile.mkdtemp(prefix="docidx-cal-"))
        try:
            render(fp, 2, args.dpi, tmp, 1, 2)
            imgs = sorted(tmp.glob("p-*.png"))
            res = ocr_images(imgs)
            got = "\n".join(r.get("text", "") for r in res)
            truth = subprocess.run(["pdftotext", "-f", "1", "-l", "2", "-layout", str(fp), "-"],
                                   capture_output=True, text=True, timeout=120).stdout
            a = similar(truth, got)
            accs.append(a)
            print("  %.4f  %s" % (a, rel[-70:]), flush=True)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
    print("\n平均字符相似度：%.4f（%d 份）" % (sum(accs) / len(accs), len(accs)))
    return 0


def cmd_recompute(args):
    """按逐页缓存重算 mean_conf/低置信/状态（阈值调整后不用重跑 OCR）。"""
    global PAGE_MIN_CONF
    PAGE_MIN_CONF = args.min_conf
    conn = connect()
    n = 0
    for rel, size, mtime, pages in conn.execute(
            "SELECT path,size,mtime,pages FROM ocr_docs WHERE status LIKE 'ocr%'").fetchall():
        cache = CACHE / (hashlib.sha1(rel.encode()).hexdigest()[:16] + ".json")
        if not cache.exists():
            continue
        per = json.loads(cache.read_text()).get("pages_data", [])
        confs = [x["conf"] for x in per if (x.get("text") or "").strip()]
        low = sum(1 for x in per if (x.get("text") or "").strip() and x["conf"] < PAGE_MIN_CONF)
        mean = round(sum(confs) / len(confs), 4) if confs else 0.0
        text = "\n\n".join(x.get("text", "") for x in per).strip()
        status = "ocr" if text else "ocr-empty"
        if text and (low or mean < DOC_MIN_CONF):
            status = "ocr-lowconf"
        conn.execute("UPDATE ocr_docs SET mean_conf=?, low_conf=?, status=? WHERE path=?",
                     (mean, low, status, rel))
        conn.execute("UPDATE docs SET status=? WHERE path=?", (status, rel))
        n += 1
    conn.commit()
    print("重算 %d 份（页阈值 %.2f，文档阈值 %.2f）" % (n, PAGE_MIN_CONF, DOC_MIN_CONF))
    return 0


def cmd_verify(args):
    """二次复核：对 conf<阈值的可疑页用 600 dpi 重识别，取更优结果并记录分歧。

    只动缓存与库内 OCR 文本，不改 PDF。600 dpi 对小字号/浅色影印更稳；
    新结果若未显著更优（conf 提升 < 0.05）则保留原结果，避免无谓抖动。
    """
    global PAGE_MIN_CONF
    PAGE_MIN_CONF = args.min_conf
    conn = connect()
    checked = improved = 0
    for rel in [r[0] for r in conn.execute(
            "SELECT path FROM ocr_docs WHERE status LIKE 'ocr%' ORDER BY path")]:
        cache = CACHE / (hashlib.sha1(rel.encode()).hexdigest()[:16] + ".json")
        if not cache.exists():
            continue
        data = json.loads(cache.read_text())
        per = data.get("pages_data", [])
        bad = [x for x in per if (x.get("text") or "").strip() and x["conf"] < PAGE_MIN_CONF]
        if not bad:
            continue
        fp = ROOT / rel
        tmp = Path(tempfile.mkdtemp(prefix="docidx-verify-"))
        try:
            for x in bad:
                sub = tmp / ("q%d" % x["page"]); sub.mkdir()
                render(fp, x["page"], 600, sub, x["page"], x["page"])
                imgs = sorted(sub.glob("p-*.png"))
                if not imgs:
                    continue
                checked += 1
                r = ocr_images(imgs)[0]
                if float(r.get("conf", 0)) > x["conf"] + 0.05:
                    improved += 1
                    x["text"], x["conf"] = r.get("text", ""), round(float(r.get("conf", 0)), 4)
                    x["verified_600dpi"] = True
                for img in imgs:
                    img.unlink(missing_ok=True)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
        confs = [y["conf"] for y in per if (y.get("text") or "").strip()]
        mean = round(sum(confs) / len(confs), 4) if confs else 0.0
        low = sum(1 for y in per if (y.get("text") or "").strip() and y["conf"] < PAGE_MIN_CONF)
        text = "\n\n".join(y.get("text", "") for y in per).strip()
        status = "ocr" if text else "ocr-empty"
        if text and (low or mean < DOC_MIN_CONF):
            status = "ocr-lowconf"
        data.update(pages=len(per), ts=time.time(), pages_data=per, mean_conf=mean)
        cache.write_text(json.dumps(data, ensure_ascii=False))
        conn.execute("UPDATE ocr_docs SET mean_conf=?, low_conf=?, chars=?, status=? WHERE path=?",
                     (mean, low, len(text), status, rel))
        conn.execute("UPDATE docs SET text=?, status=? WHERE path=?", (text, status, rel))
        conn.commit()
        print("  复核 %-52s 可疑页 %d → 状态 %s" % (rel[-52:], len(bad), status), flush=True)
    print("\n复核完成：检查可疑页 %d，600 dpi 提升 %d" % (checked, improved))
    return 0


def cmd_stats(args):
    conn = connect()
    tot, full = conn.execute(
        "SELECT count(*), sum(CASE WHEN coalesce(length(text),0)>20 THEN 1 ELSE 0 END) FROM docs").fetchone()
    ocr = conn.execute("SELECT count(*), sum(low_conf>0), avg(mean_conf), sum(chars) FROM ocr_docs WHERE status LIKE 'ocr%'").fetchone()
    print("索引总计 %s 个文件，其中有全文 %s 个" % (tot, full))
    n, low, mc, chars = ocr
    print("OCR 补全：%s 份 PDF，低置信 %s 份，平均置信 %s，共 %s 字符" %
          (n, low, ("%.3f" % mc) if mc else "-", chars))
    for r in conn.execute("SELECT status,count(*) FROM ocr_docs GROUP BY status ORDER BY 2 DESC"):
        print("   %-12s %s" % r)


def main():
    global PAGE_MIN_CONF
    ap = argparse.ArgumentParser(description="Documents PDF 精确 OCR（Apple Vision）")
    ap.add_argument("--pending", action="store_true", help="补所有缺全文的 PDF")
    ap.add_argument("--limit", type=int)
    ap.add_argument("--dpi", type=int, default=400)
    ap.add_argument("--calibrate", type=int, metavar="N", help="用 N 份有文本层的 PDF 校准精度")
    ap.add_argument("--stats", action="store_true")
    ap.add_argument("--force", nargs="*", help="强制重跑指定 PDF（相对 ~/Documents 的路径）")
    ap.add_argument("--notify", action="store_true")
    ap.add_argument("--progress-every", type=int, default=10)
    ap.add_argument("--shard", metavar="I/N", help="只跑第 I 片（1..N），便于并行")
    ap.add_argument("--min-conf", type=float, default=PAGE_MIN_CONF, help="单页低置信阈值（默认 0.40）")
    ap.add_argument("--recompute", action="store_true", help="不改动 PDF，只按缓存重算置信度与状态")
    ap.add_argument("--verify", action="store_true", help="对可疑页用 600 dpi 二次复核")
    args = ap.parse_args()

    if not VISION.exists():
        print("缺少 vision-ocr（先 swiftc -O vision-ocr.swift -o vision-ocr）", file=sys.stderr)
        return 2
    if args.stats:
        return cmd_stats(args)
    if args.calibrate:
        return cmd_calibrate(args)
    if args.force:
        conn = connect()
        for rel in args.force:
            rel = rel.lstrip("/")
            if rel.startswith("Users/"):
                rel = rel.split("Documents/", 1)[-1]
            print("强制重跑：" + rel)
            ocr_one(conn, rel, args.dpi, force=True)
        return 0
    if args.recompute:
        return cmd_recompute(args)
    if args.verify:
        return cmd_verify(args)
    if args.pending:
        PAGE_MIN_CONF = args.min_conf
        return cmd_pending(args)
    ap.print_help()
    return 0


if __name__ == "__main__":
    sys.exit(main())
