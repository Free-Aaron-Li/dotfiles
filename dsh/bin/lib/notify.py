"""黑武士统一通知（python 侧薄壳；行为与 lib/notify.sh 完全一致，单一真相源）。"""
import pathlib
import subprocess

NOTIFY = pathlib.Path.home() / ".files/dsh/bin/lib/notify.sh"


def notify(level, title, message, component="dsh", sticky=False, no_sound=False, timeout=None):
    """level: info|progress|warn|alert|critical. critical 默认阻塞到用户点确认（或 timeout 秒后自动消失）。"""
    args = [str(NOTIFY), level, str(title), str(message), "--component", str(component)]
    if sticky:
        args.append("--sticky")
    if no_sound:
        args.append("--no-sound")
    if timeout is not None:
        args += ["--timeout", str(timeout)]
    try:
        return subprocess.run(args, capture_output=True, timeout=(timeout or 30) + 10).returncode == 0
    except Exception:
        return False
