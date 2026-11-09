#!/usr/bin/env python3
"""扫描/修复「$VAR 紧跟全角字符」隐患（2026-11-03，DP 启动链事故后立）。

背景：bash 在 UTF-8 locale 下会把紧跟变量的多字节字符首字节并入变量名，
`set -u` 时直接致命：`CODE\\xef: unbound variable`。修法：改成 ${VAR}，语义完全等价。

用法：
    lint-fullwidth-var.py [--fix] [PATH ...]
    # 不给 PATH ⇒ 扫默认根（~/.files/dsh/bin、~/.local/bin、~/.files/dsh/tests）
    # 给 PATH ⇒ 只扫给定文件/目录（测试用）
退出码：有命中未修 ⇒ 1；干净或已修 ⇒ 0。
"""
import os
import pwd
import re
import shutil
import sys
import time

HOME = pwd.getpwuid(os.getuid()).pw_dir
DEFAULT_ROOTS = [f"{HOME}/.files/dsh/bin", f"{HOME}/.local/bin", f"{HOME}/.files/dsh/tests"]
SKIP = re.compile(r"\.bak-|\.orig$|\.new$|\.pyc$|\.tmp-lint$")
PAT = re.compile(r"\$([A-Za-z_][A-Za-z0-9_]*)(?=[^\x00-\x7f])")


def is_script(path: str) -> bool:
    try:
        with open(path, "rb") as fh:
            return fh.read(2) == b"#!"
    except OSError:
        return False


def collect(paths):
    seen, out = set(), []
    for given in paths:
        full = os.path.abspath(os.path.expanduser(given))
        if os.path.isfile(full):
            if is_script(full):
                out.append(os.path.realpath(full))
            continue
        for dirpath, dirnames, filenames in os.walk(full):
            dirnames[:] = [d for d in dirnames if d not in {".git", "node_modules"}]
            for name in filenames:
                if SKIP.search(name):
                    continue
                real = os.path.realpath(os.path.join(dirpath, name))
                if real in seen or not os.path.isfile(real) or not is_script(real):
                    continue
                seen.add(real)
                out.append(real)
    return sorted(set(out))


def main() -> int:
    argv = sys.argv[1:]
    fix = "--fix" in argv
    paths = [a for a in argv if not a.startswith("--")] or DEFAULT_ROOTS
    stamp = time.strftime("%Y%m%d-%H%M%S")
    files, total, touched = collect(paths), 0, []
    for path in files:
        with open(path, "r", encoding="utf-8", errors="surrogateescape") as fh:
            src = fh.read()
        hits = list(PAT.finditer(src))
        if not hits:
            continue
        total += len(hits)
        detail = ", ".join(f"L{src[: h.start()].count(chr(10)) + 1}:${h.group(1)}" for h in hits[:6])
        print(f"{path}  [{len(hits)}]  {detail}{'' if len(hits) <= 6 else f' …+{len(hits) - 6}'}")
        if not fix:
            continue
        shutil.copy2(path, f"{path}.bak-{stamp}")
        new = PAT.sub(lambda m: "${" + m.group(1) + "}", src)
        tmp = path + ".tmp-lint"
        with open(tmp, "w", encoding="utf-8", errors="surrogateescape") as fh:
            fh.write(new)
        shutil.copymode(path, tmp)
        os.replace(tmp, path)
        touched.append(path)
    print(f"合计：{len(files)} 个活动脚本中 {total} 处")
    if fix:
        print(f"已修复 {len(touched)} 个文件（备份后缀 .bak-{stamp}）")
    return 1 if total and not fix else 0


if __name__ == "__main__":
    sys.exit(main())
