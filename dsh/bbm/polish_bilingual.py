#!/usr/bin/env python3
"""把 book_maker 生成的双语 epub 收成「不复制原文结构」的版本。

背景（先生 2026-10-12 m01092：尽量不要影响原文结构，否则看起来有点杂乱）
--------------------------------------------------------------------------
book_maker 的双语模式把译文当作**同级元素**插在原文元素之后
（`loader/epub_loader.py:_insert_trans_preserving_tags`：
 `new_p = copy(p); new_p.string = translated_text; p.insert_after(new_p)`），
于是标题（h1–h6）、图注、目录项、正文段都会在书里出现**两次**：
标题重复会污染目录/导航，短行重复尤其显得杂乱。

本脚本按 `--translation_style` 留在元素上的样式属性认出译文元素，把它**并回原元素内部**
（`<br/>` + 灰色斜体 `<span>`），使每章的元素个数与原书严格 1:1。

用法：
  polish_bilingual.py --in 双语.epub --out 成品.epub [--verify-original 原书.epub]
  polish_bilingual.py --in 双语.epub --check          # 只体检，不写文件

判定译文的依据：元素的 style 属性命中 `font-style: italic`（Markdown 里的 `--translation_style`
原样落在元素上）。若双语 epub 是用不带样式的参数生成的，本脚本会拒绝执行（无法可靠区分译文）。
"""

from __future__ import annotations

import argparse
import re
import shutil
import sys
import zipfile
from pathlib import Path

from bs4 import BeautifulSoup

MARKER = re.compile(r"font-style\s*:\s*italic", re.I)
SKIP_PARENTS = {"title", "meta", "link", "script", "style"}
XHTML_SUFFIXES = (".xhtml", ".html", ".htm")
CJK = re.compile(r"[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]")


def is_translation(el) -> bool:
    style = el.attrs.get("style") if el is not None else None
    if isinstance(style, list):
        style = " ".join(style)
    return bool(style) and bool(MARKER.search(style))


def previous_element(node):
    cur = node.previous_sibling
    while cur is not None and getattr(cur, "name", None) is None:
        cur = cur.previous_sibling
    return cur


def count_tags(text: str, tag: str) -> int:
    return len(re.findall(rf"<{tag}[ >/]", text))


def cjk_in_pre(text: str) -> int:
    total = 0
    for block in re.findall(r"<pre[^>]*>(.*?)</pre>", text, re.S):
        total += len(CJK.findall(block))
    return total


def polish_html(data: bytes) -> tuple[bytes, dict]:
    soup = BeautifulSoup(data, "lxml")
    stats = {"merged": 0, "skipped": 0, "inline": 0}
    for trans in list(soup.find_all(attrs={"style": MARKER})):
        src = previous_element(trans)
        if src is None or getattr(src, "name", None) is None:
            stats["skipped"] += 1
            continue
        if src.name in SKIP_PARENTS or is_translation(src):
            stats["skipped"] += 1
            continue
        # 译文若本来就是行内（受限内容模型走的是 _append_inline_translation），不重复处理
        if trans.parent is not src.parent:
            stats["skipped"] += 1
            continue
        style = trans.get("style")
        br = soup.new_tag("br")
        span = soup.new_tag("span")
        span["style"] = style
        for child in list(trans.contents):
            span.append(child.extract())
        if not span.contents:
            trans.decompose()
            stats["skipped"] += 1
            continue
        src.append(br)
        src.append(span)
        trans.decompose()
        stats["merged"] += 1
    return str(soup).encode("utf-8"), stats


def iter_xhtml(zf: zipfile.ZipFile):
    return [n for n in zf.namelist() if n.lower().endswith(XHTML_SUFFIXES)]


def build(inp: Path, out: Path | None, check_only: bool, original: Path | None) -> int:
    with zipfile.ZipFile(inp) as zin:
        names = zin.namelist()
        blobs = {n: zin.read(n) for n in names}

    targets = [n for n in names if n.lower().endswith(XHTML_SUFFIXES)]
    total = {"merged": 0, "skipped": 0, "files": 0, "with_trans": 0}
    changed: dict[str, bytes] = {}
    for name in targets:
        before = blobs[name]
        if not MARKER.search(before.decode("utf-8", "ignore")):
            continue
        after, st = polish_html(before)
        total["files"] += 1
        total["with_trans"] += 1
        total["merged"] += st["merged"]
        total["skipped"] += st["skipped"]
        changed[name] = after

    print(
        f"POLISH files_with_translation={total['with_trans']} merged={total['merged']} "
        f"skipped={total['skipped']}"
    )

    if original is not None:
        with zipfile.ZipFile(original) as zorig:
            orig = {Path(n).name: n for n in zorig.namelist()}
            orig_blobs = {Path(n).name: zorig.read(n) for n in zorig.namelist()}
        mismatches = 0
        checked = 0
        for name in targets:
            base = Path(name).name
            if base not in orig_blobs:
                continue
            new_text = (changed.get(name, blobs[name])).decode("utf-8", "ignore")
            old_text = orig_blobs[base].decode("utf-8", "ignore")
            # bbm 自己会在封面/版权页盖一条出处（`bbm-translation-credit`），属已知新增
            credit = len(re.findall(r'class="bbm-translation-credit"', new_text))
            for tag in ("pre", "h1", "h2", "h3", "h4", "h5", "h6", "p", "li", "td", "div"):
                a, b = count_tags(new_text, tag), count_tags(old_text, tag)
                if tag == "p":
                    a -= credit
                if a != b:
                    print(f"  MISMATCH {base} <{tag}> polished={a} original={b}")
                    mismatches += 1
            if cjk_in_pre(new_text):
                print(f"  CODEFIX  {base} 代码块里仍有中文 {cjk_in_pre(new_text)} 字")
                mismatches += 1
            checked += 1
        print(f"VERIFY chapters={checked} mismatches={mismatches}")
        if mismatches:
            return 1

    if check_only:
        return 0
    if out is None:
        print("缺少 --out", file=sys.stderr)
        return 2

    # 重打包：mimetype 必须是第一项且不压缩
    with zipfile.ZipFile(out, "w") as zout:
        for name in names:
            data = changed.get(name, blobs[name])
            if name == "mimetype":
                zout.writestr(zipfile.ZipInfo("mimetype"), data, compress_type=zipfile.ZIP_STORED)
            else:
                zout.writestr(name, data, compress_type=zipfile.ZIP_DEFLATED)
    print(f"WROTE {out} size={out.stat().st_size}")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="收拢双语 epub 的译文位置，保住原文结构")
    ap.add_argument("--in", dest="inp", required=True, type=Path)
    ap.add_argument("--out", dest="out", type=Path)
    ap.add_argument("--verify-original", dest="original", type=Path)
    ap.add_argument("--check", action="store_true", help="只体检，不写文件")
    args = ap.parse_args()

    if not args.inp.exists():
        print(f"找不到 --in：{args.inp}", file=sys.stderr)
        return 2
    with zipfile.ZipFile(args.inp) as zf:
        hit = any(
            MARKER.search(zf.read(n).decode("utf-8", "ignore"))
            for n in zf.namelist()
            if n.lower().endswith(XHTML_SUFFIXES)
        )
    if not hit:
        print(
            "这份 epub 里找不到带 font-style: italic 的译文元素——"
            "请用带 --translation_style 的参数重新生成后再收拢。",
            file=sys.stderr,
        )
        return 3
    if args.out is not None and args.out.exists() and args.inp != args.out:
        backup = args.out.with_suffix(args.out.suffix + ".bak")
        shutil.copy2(args.out, backup)
        print(f"BACKUP {backup}")
    return build(args.inp, args.out, args.check, args.original)


if __name__ == "__main__":
    raise SystemExit(main())
