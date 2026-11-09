#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""防止 bash 把全角字符首字节并进变量名（本机实测坑：`$rc（` ⇒ `rc\xef: unbound variable`）。

AGENTS/技能 shell-remote-ops-pitfalls 记录的就是这一类。规则：任何 $VAR 紧邻非 ASCII 字符
（不论前后）一律写成 ${VAR}。本脚本对 *.new 与 preflight/preflight-test 做幂等加固，
并输出仍然违规的位置（应为 0）。
"""
import re
import sys

HERE = "/Users/lijc/env/harness/.dshfix"
FILES = [
    "dsh-web-preflight.sh",
    "dsh-web.sh.new",
    "dsh-web-guard.sh.new",
    "zshrc.new",
    "dp-offline-test.sh.new",
    "dsh-web-preflight-test.sh",
    "install.sh",
    "build.sh",
]
VAR_BEFORE_NONASCII = re.compile(r"\$([A-Za-z_][A-Za-z0-9_]*)(?=[^\x00-\x7f])")
LOOKS_BRACED = re.compile(r"\$\{[A-Za-z_][A-Za-z0-9_]*\}")

bad = 0
for name in FILES:
    path = f"{HERE}/{name}"
    text = open(path, encoding="utf-8").read()
    new, n = VAR_BEFORE_NONASCII.subn(lambda m: "${%s}" % m.group(1), text)
    if n:
        open(path, "w", encoding="utf-8").write(new)
    left = VAR_BEFORE_NONASCII.findall(new)
    print(f"{name}: 加固 {n} 处" + (f" ⚠️ 仍有未加固：{left}" if left else ""))
    bad += len(left)
sys.exit(1 if bad else 0)
