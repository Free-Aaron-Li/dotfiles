#!/usr/bin/env python3
"""修复仍构造 DSH Session 格式 v4 已退役消息来源的插件。

背景
----
DSH Session 格式 v4 起，消息 source 的 kind 必须是「生产者自有 kind」。
裸写法 { kind: 'plugin', plugin: <name> } 已被退役，宿主在写盘编码阶段
(dsh-session-format-v3-to-v4 的 releasedV4SessionFormatCodec.encodeEvent
 -> assertV4RowAdmission -> assertV4SourceRowAdmission -> source()) 直接抛
`SessionFormatError: format v4 message requires a producer-owned source kind`。
运行时没有兼容层（唯一会做归一化的是 v3->v4 迁移包，只处理历史行）。

官方正确写法（dsh-im 4.28.0 已验证）：{ kind: `plugin:${plugin}` }，
即把生产者名并入 kind，不再使用 source.plugin 字段。

本脚本把下列仍在用退役写法的本地插件补丁为官方写法（幂等，可重复执行）：
  * @zilliz/memsearch-dsh        index.js  createMemoryMessage 两处
  * @x1a0f3n9/hindsight-coding-agents  dist/dsh.js  injectionMessage 一处
  * upstream-radar               dist/src/dsh-plugin.js  两处构造 + isRadarNotice 兼容新旧

用法
----
  python3 patch_v4_plugin_sources.py --dry-run           # 只报告
  python3 patch_v4_plugin_sources.py --apply             # 写入（先自动备份）
  python3 patch_v4_plugin_sources.py --apply --profile all
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field

DSH_PROFILES = os.path.expanduser("~/.dsh/profiles")


@dataclass
class Site:
    """一个包内的一处替换。"""

    relpath: str
    old: str
    new: str
    note: str
    optional: bool = False
    found: bool = field(default=False, init=False)


PACKAGES: dict[str, list[Site]] = {}

# ── 全包扫描式替换（2026-10-11）：诊断默认落点 /tmp → ~/.dsh/logs（§4 约定） ──
# 该默认值在每个入口文件里各有一份（hindsight 包实测 43 个 dist/*.js），
# 逐个 Site 列不现实 ⇒ 按目录扫描替换，逐文件语法校验、失败即回滚。
DIAG_OLD = '"/tmp/hindsight-plugin.log"'
DIAG_NEW = '(process.env.HOME || "/Users/lijc") + "/.dsh/logs/hindsight-plugin.log"'
SWEEP_DIRS: dict[str, str] = {"@x1a0f3n9/hindsight-coding-agents": "dist"}


def pkg(plugin_dir: str, name: str, sites: list[Site]) -> None:
    PACKAGES[plugin_dir] = sites


def sweep_diag_path(plugin_path: str, rel_dir: str, apply: bool) -> tuple[int, int]:
    """把目录下所有 .js（跳过 .bak）里的 /tmp 诊断默认值换成 ~/.dsh/logs。返回 (改动数, 失败数)。"""
    changed = failed = 0
    base = os.path.join(plugin_path, rel_dir)
    if not os.path.isdir(base):
        print(f"    ✗ 缺目录 {rel_dir}")
        return 0, 1
    for name in sorted(os.listdir(base)):
        if not name.endswith(".js") or ".bak" in name:
            continue
        target = os.path.join(base, name)
        with open(target, encoding="utf-8") as fh:
            content = fh.read()
        hits = content.count(DIAG_OLD)
        if hits == 0:
            continue
        if not apply:
            print(f"    → {rel_dir}/{name}: {hits} 处 诊断默认值 /tmp → ~/.dsh/logs")
            changed += hits
            continue
        backup = target + ".v4source.bak"
        if not os.path.exists(backup):
            shutil.copy2(target, backup)
        with open(target, "w", encoding="utf-8") as fh:
            fh.write(content.replace(DIAG_OLD, DIAG_NEW))
        ok, msg = check_syntax(target)
        if not ok:
            shutil.copy2(backup, target)
            print(f"    ✗ {rel_dir}/{name} 语法校验失败，已回滚：{msg}")
            failed += 1
            continue
        print(f"    ✓ {rel_dir}/{name}: {hits} 处 诊断默认值 /tmp → ~/.dsh/logs（{msg}）")
        changed += hits
    return changed, failed


pkg(
    "@zilliz/memsearch-dsh",
    "memsearch-dsh",
    [
        Site(
            relpath="index.js",
            old="        kind: 'plugin',\n        plugin: name,\n",
            new="        kind: `plugin:${name}`,\n",
            note="createMemoryMessage / dshLlm.createUserMessage 分支",
        ),
        Site(
            relpath="index.js",
            old="      kind: 'plugin',\n      plugin: name,\n",
            new="      kind: `plugin:${name}`,\n",
            note="createMemoryMessage / Object.freeze 兜底分支",
        ),
    ],
)

pkg(
    "@x1a0f3n9/hindsight-coding-agents",
    "hindsight (fork)",
    [
        Site(
            relpath="dist/dsh.js",
            old='source: { kind: "plugin", plugin: HINDSIGHT_PLUGIN, form: "recall" }',
            new='source: { kind: `plugin:${HINDSIGHT_PLUGIN}`, form: "recall" }',
            note="injectionMessage / preStep 钩子注入",
        ),
        # ── 2026-10-11 毒单修复（先生批准「1+2」）：会话说 retain 载荷上限 ──
        # 根因：writeSession 在 replace 模式下一次提交整篇会话；提交失败时 cursor.dirty 保持
        # true ⇒ 每轮又是整篇 replace，载荷只增不减 ⇒ 34MB 会话被反复重投（实测该文档 47 failed）。
        Site(
            relpath="dist/dsh.js",
            old="async function writeSession(client, sessionId, turns, startTs, harness, stamp, cursors, retryUntil = Date.now() + DEFAULT_RETRY_WINDOW_MS) {",
            new=(
                "var RETAIN_MAX_SUBMIT_CHARS = (() => { const v = Number(process.env.HINDSIGHT_RETAIN_MAX_CHARS); return Number.isFinite(v) && v > 0 ? v : 12e4; })();\n"
                "var RETAIN_SUBMIT_BUDGET = Math.floor(RETAIN_MAX_SUBMIT_CHARS * 0.9);\n"
                "function tailTurnsWithin(turns, maxChars) {\n"
                "  let size = 0, start = turns.length;\n"
                "  for (let i = turns.length - 1; i >= 0; i--) {\n"
                "    const len = JSON.stringify(turns[i]).length + 1;\n"
                "    if (size + len > maxChars && start < turns.length) break;\n"
                "    size += len;\n"
                "    start = i;\n"
                "  }\n"
                "  return start;\n"
                "}\n"
                "async function writeSession(client, sessionId, turns, startTs, harness, stamp, cursors, retryUntil = Date.now() + DEFAULT_RETRY_WINDOW_MS) {"
            ),
            note="retain 载荷上限：尾部窗口辅助函数（HINDSIGHT_RETAIN_MAX_CHARS，默认 12e4 字符）",
        ),
        Site(
            relpath="dist/dsh.js",
            old='  if (plan.mode === "replace") {\n    const content = renderSessionJsonl(refId, turns, startTs);\n',
            new=(
                '  if (plan.mode === "replace") {\n'
                "    const droppedFrom = tailTurnsWithin(turns, RETAIN_SUBMIT_BUDGET);\n"
                "    if (droppedFrom > 0) console.warn(`[hindsight] retain payload capped: session=${sessionId} turns=${turns.length} dropped=${droppedFrom} cap=${RETAIN_MAX_SUBMIT_CHARS} budget=${RETAIN_SUBMIT_BUDGET}`);\n"
                "    const content = renderSessionJsonl(refId, turns.slice(droppedFrom), startTs);\n"
            ),
            note="replace 模式只提交尾部窗口（90% 预算，留出 refId 前缀/JSONL 开销余量）",
        ),
        Site(
            relpath="dist/dsh.js",
            old=r'    const content = turns.slice(plan.fromTurn).map((t) => JSON.stringify(t)).join("\n");' + "\n",
            new=(
                "    const freshTurns = turns.slice(plan.fromTurn);\n"
                "    const cutFrom = tailTurnsWithin(freshTurns, RETAIN_SUBMIT_BUDGET);\n"
                "    if (cutFrom > 0) console.warn(`[hindsight] retain append capped: session=${sessionId} new=${freshTurns.length} dropped=${cutFrom} cap=${RETAIN_MAX_SUBMIT_CHARS} budget=${RETAIN_SUBMIT_BUDGET}`);\n"
                + r'    const content = freshTurns.slice(cutFrom).map((t) => JSON.stringify(t)).join("\n");' + "\n"
            ),
            note="append 模式同样只提交尾部窗口（积压过大时不再一次性追加；90% 预算）",
        ),
        # ── 2026-10-11（先生批准）：诊断文件不再写 /tmp（§4 约定） ──
        Site(
            relpath="dist/dsh.js",
            old='  return process.env.HINDSIGHT_DIAG_FILE || "/tmp/hindsight-plugin.log";',
            new='  return process.env.HINDSIGHT_DIAG_FILE || (process.env.HOME || "/Users/lijc") + "/.dsh/logs/hindsight-plugin.log";',
            note="diagFilePath 默认落点 /tmp → ~/.dsh/logs/（env HINDSIGHT_DIAG_FILE 仍优先）",
        ),
    ],
)

pkg(
    "upstream-radar",
    "upstream-radar",
    [
        Site(
            relpath="dist/src/dsh-plugin.js",
            old="            kind: 'plugin',\n            plugin: 'upstream-radar',\n",
            new="            kind: 'plugin:upstream-radar',\n",
            note="createDshRadarMessage 与 createDshRadarFamilyMessage（两处同形，全部替换）",
        ),
        Site(
            relpath="dist/src/dsh-plugin.js",
            old="        && source?.kind === 'plugin'\n        && source.plugin === 'upstream-radar'\n",
            new=(
                "        && (source?.kind === 'plugin:upstream-radar'\n"
                "            || (source?.kind === 'plugin' && source.plugin === 'upstream-radar'))\n"
            ),
            note="isRadarNotice：同时识别新写法与历史已落盘的旧写法",
        ),
    ],
)

RETIRED_PATTERNS = [
    "kind: 'plugin',",
    'kind: "plugin",',
]


def profiles_to_patch(which: str) -> list[str]:
    if which == "all":
        return sorted(
            d
            for d in os.listdir(DSH_PROFILES)
            if os.path.isdir(os.path.join(DSH_PROFILES, d, "node_modules"))
        )
    return [which]


def check_syntax(path: str) -> tuple[bool, str]:
    """把文件按 ESM 语法解析一遍（.js 在 package type=module 下也是 ESM）。"""
    with tempfile.NamedTemporaryFile("wb", suffix=".mjs", delete=False) as fh:
        tmp = fh.name
        with open(path, "rb") as src:
            shutil.copyfileobj(src, fh)
    try:
        proc = subprocess.run(
            ["node", "--check", tmp], capture_output=True, text=True, timeout=60
        )
        if proc.returncode == 0:
            return True, "syntax OK"
        return False, proc.stderr.strip().splitlines()[-1] if proc.stderr else "node --check failed"
    except Exception as exc:  # noqa: BLE001
        return False, f"syntax check error: {exc}"
    finally:
        os.unlink(tmp)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--profile", default="web", help="web / web-staging / desktop / all")
    ap.add_argument("--apply", action="store_true", help="真正写入（缺省仅报告）")
    ap.add_argument("--dry-run", action="store_true", help="显式只报告")
    args = ap.parse_args()

    apply = args.apply and not args.dry_run
    mode = "APPLY" if apply else "DRY-RUN"
    print(f"=== patch_v4_plugin_sources [{mode}] profiles={args.profile} ===")

    total_changes = 0
    failed = 0
    for profile in profiles_to_patch(args.profile):
        root = os.path.join(DSH_PROFILES, profile, "node_modules")
        print(f"\n--- profile: {profile} ---")
        for plugin_dir, sites in PACKAGES.items():
            plugin_path = os.path.join(root, plugin_dir)
            if not os.path.isdir(plugin_path):
                print(f"  [skip] {plugin_dir}: 未安装")
                continue
            version = "?"
            try:
                import json

                with open(os.path.join(plugin_path, "package.json")) as fh:
                    version = json.load(fh).get("version", "?")
            except Exception:  # noqa: BLE001
                pass
            print(f"  [{plugin_dir} v{version}]")
            for site in sites:
                target = os.path.join(plugin_path, site.relpath)
                if not os.path.isfile(target):
                    print(f"    ✗ 缺文件 {site.relpath}")
                    failed += 1
                    continue
                with open(target, encoding="utf-8") as fh:
                    content = fh.read()
                hits = content.count(site.old)
                if hits and site.new in content:
                    # 幂等：有些 Site 是「在锚点行之前插入」，补丁后锚点行仍在 ⇒ 再跑会重复插入。
                    print(f"    ✓ 已是补丁写法（幂等跳过）：{site.note}")
                    site.found = True
                    continue
                if hits == 0:
                    if not site.found and site.new in content:
                        print(f"    ✓ 已是补丁写法：{site.note}")
                    else:
                        print(f"    ? 未匹配（可能已改版）：{site.note}")
                    continue
                site.found = True
                print(f"    → {site.relpath}: {hits} 处  {site.note}")
                if not apply:
                    total_changes += hits
                    continue
                backup = target + ".v4source.bak"
                if not os.path.exists(backup):
                    shutil.copy2(target, backup)
                    print(f"      备份：{backup}")
                new_content = content.replace(site.old, site.new)
                with open(target, "w", encoding="utf-8") as fh:
                    fh.write(new_content)
                ok, msg = check_syntax(target)
                if not ok:
                    shutil.copy2(backup, target)
                    print(f"      ✗ 语法校验失败，已回滚：{msg}")
                    failed += 1
                    continue
                print(f"      ✓ 已写入（{msg}）")
                total_changes += hits
            if plugin_dir in SWEEP_DIRS:
                sc, sf = sweep_diag_path(plugin_path, SWEEP_DIRS[plugin_dir], apply)
                total_changes += sc
                failed += sf

    print("\n=== 残余退役写法扫描 ===")
    for profile in profiles_to_patch(args.profile):
        root = os.path.join(DSH_PROFILES, profile, "node_modules")
        for plugin_dir, sites in PACKAGES.items():
            plugin_path = os.path.join(root, plugin_dir)
            if not os.path.isdir(plugin_path):
                continue
            for site in sites:
                target = os.path.join(plugin_path, site.relpath)
                if not os.path.isfile(target):
                    continue
                with open(target, encoding="utf-8") as fh:
                    content = fh.read()
                left = sum(content.count(pat) for pat in RETIRED_PATTERNS)
                flag = "OK" if left == 0 else f"仍有 {left} 处裸写法"
                print(f"  {profile}/{plugin_dir}/{site.relpath}: {flag}")
            if plugin_dir in SWEEP_DIRS:
                base = os.path.join(plugin_path, SWEEP_DIRS[plugin_dir])
                stale = []
                if os.path.isdir(base):
                    for name in sorted(os.listdir(base)):
                        if not name.endswith(".js") or ".bak" in name:
                            continue
                        with open(os.path.join(base, name), encoding="utf-8") as fh:
                            if DIAG_OLD in fh.read():
                                stale.append(name)
                print(
                    f"  {profile}/{plugin_dir}/{SWEEP_DIRS[plugin_dir]}: "
                    + ("诊断落点 OK（无 /tmp 默认值）" if not stale else f"仍有 {len(stale)} 个文件写 /tmp：{','.join(stale[:5])}")
                )

    print(f"\n汇总：改动 {total_changes} 处，失败 {failed} 处，模式 {mode}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
