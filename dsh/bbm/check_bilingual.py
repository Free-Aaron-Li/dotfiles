#!/usr/bin/env python3
"""双语 epub 体检：结构是否与原书 1:1、译文覆盖率、代码块是否被污染。

配合 `polish_bilingual.py` 使用（收拢译文之后跑本脚本）。

用法：
  check_bilingual.py --bilingual 成品.epub --original 原书.epub [--min-en 40]

判据：
  1. `<pre>` 个数与原书一致，且**代码块内 0 个中文字符**（先生口径：代码/注释一律不译）；
  2. 每个可译元素（p/h1–h6/li/figcaption/dt/dd）在成品里与原书一一对应（同标签同序号）；
  3. 覆盖率＝「原文含 ≥min-en 个拉丁字符的元素中，成品同位置出现中文」的比例；
  4. `mimetype` 首项、zip 完整、OPF 可解析。
"""

from __future__ import annotations

import argparse
import re
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path

from bs4 import BeautifulSoup

LATIN = re.compile(r"[A-Za-z]")
CJK = re.compile(r"[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]")
TRANSLATABLE = ["p", "h1", "h2", "h3", "h4", "h5", "h6", "li", "figcaption", "dt", "dd"]
XHTML = (".xhtml", ".html", ".htm")


def load(path: Path) -> dict[str, bytes]:
    with zipfile.ZipFile(path) as zf:
        return {Path(n).name: zf.read(n) for n in zf.namelist() if n.lower().endswith(XHTML)}


def texts(blob: bytes, tag: str) -> list[str]:
    soup = BeautifulSoup(blob, "lxml")
    return [el.get_text(" ", strip=True) for el in soup.find_all(tag)]


def pre_cjk(blob: bytes) -> int:
    soup = BeautifulSoup(blob, "lxml")
    return sum(len(CJK.findall(el.get_text())) for el in soup.find_all("pre"))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--bilingual", required=True, type=Path)
    ap.add_argument("--original", required=True, type=Path)
    ap.add_argument("--min-en", type=int, default=40)
    args = ap.parse_args()

    new = load(args.bilingual)
    old = load(args.original)

    with zipfile.ZipFile(args.bilingual) as zf:
        info = zf.infolist()
        first_ok = info[0].filename == "mimetype" and info[0].compress_type == 0
        zip_ok = zf.testzip() is None
        opf = [n for n in zf.namelist() if n.endswith(".opf")][0]
        try:
            ET.fromstring(zf.read(opf))
            opf_ok = True
        except Exception:
            opf_ok = False
        metadata = any(n.endswith("bbm_translation_metadata.json") for n in zf.namelist())
    print(f"PACKAGE mimetype_first={first_ok} zip_ok={zip_ok} opf_ok={opf_ok} metadata_json={metadata}")

    pre_new = sum(len(BeautifulSoup(b, "lxml").find_all("pre")) for b in new.values())
    pre_old = sum(len(BeautifulSoup(b, "lxml").find_all("pre")) for b in old.values())
    cjk_pre = sum(pre_cjk(b) for b in new.values())
    print(f"CODE pre_new={pre_new} pre_old={pre_old} cjk_in_pre={cjk_pre}")

    total_en = 0
    total_hit = 0
    struct_bad = 0
    cjk_total = 0
    translations = 0
    for name in sorted(old):
        if name not in new:
            continue
        b_new, b_old = new[name], old[name]
        soup_new = BeautifulSoup(b_new, "lxml")
        cjk_total += len(CJK.findall(soup_new.get_text()))
        translations += len(soup_new.find_all(attrs={"style": re.compile(r"font-style\s*:\s*italic", re.I)}))
        for tag in TRANSLATABLE:
            a, b = texts(b_new, tag), texts(b_old, tag)
            if len(a) != len(b):
                # bbm 自己盖的出处段（bbm-translation-credit）是已知新增，豁免
                credit = len(re.findall(r'class="bbm-translation-credit"', b_new.decode('utf-8', 'ignore')))
                if tag == "p" and len(a) - credit == len(b):
                    a = a[: len(b)]
                else:
                    print(f"  STRUCT {name} <{tag}> new={len(a)} old={len(b)}")
                    struct_bad += 1
                    continue
            for x, y in zip(a, b):
                if len(LATIN.findall(y)) >= args.min_en and not CJK.search(y):
                    total_en += 1
                    if CJK.search(x):
                        total_hit += 1
    pct = (100.0 * total_hit / total_en) if total_en else 0.0
    print(
        f"COVERAGE prose_units={total_en} translated={total_hit} pct={pct:.1f} "
        f"struct_mismatch={struct_bad} cjk_chars={cjk_total} italic_marks={translations}"
    )
    return 1 if (struct_bad or cjk_pre) else 0


if __name__ == "__main__":
    raise SystemExit(main())
