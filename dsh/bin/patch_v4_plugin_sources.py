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


def pkg(plugin_dir: str, name: str, sites: list[Site]) -> None:
    PACKAGES[plugin_dir] = sites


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
        )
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

    print(f"\n汇总：改动 {total_changes} 处，失败 {failed} 处，模式 {mode}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
