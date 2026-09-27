#!/usr/bin/env python3
# notify.py — notify.sh 的 Python 端口（薄壳：行为与命令行完全一致）
# 用法：sys.path.insert(0, ".../lib"); import notify; notify.notify("critical", "标题", "正文",
#        component="token-cap-guard", timeout=120, points="...", cause="...", advice="...")
import os
import subprocess

LIB = os.path.join(os.path.dirname(os.path.abspath(__file__)), "notify.sh")


def notify(level, title, message, component="dsh", persona=None, sticky=False,
           no_sound=False, timeout=None, points=None, cause=None, advice=None,
           detail=None, steps=None, **kw):
    """四级通知；返回 notify.sh 的退出码（0=已处理）。steps=「步骤1；步骤2」列出工作流。"""
    cmd = [LIB, level, title, message, "--component", component]
    for flag, val in (("--persona", persona), ("--points", points), ("--cause", cause),
                      ("--advice", advice), ("--detail", detail), ("--steps", steps)):
        if val:
            cmd += [flag, str(val)]
    if sticky:
        cmd.append("--sticky")
    if no_sound:
        cmd.append("--no-sound")
    if timeout is not None:
        cmd += ["--timeout", str(timeout)]
    try:
        return subprocess.run(cmd, capture_output=True, timeout=180).returncode
    except Exception:
        return 1


if __name__ == "__main__":
    import sys
    raise SystemExit(notify(*sys.argv[1:]))
