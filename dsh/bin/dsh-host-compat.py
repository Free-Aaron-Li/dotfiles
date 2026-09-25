#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""宿主 DSH 版本兼容闸门（2026-09-25 事故后新增）

背景事故：dsh-better-sidebar 0.21.1 把宿主下限只写在 peerDependencies
（@deepseek-ai/dsh-* ^0.1.7-rc.1），而当时的 HOLD 名单只筛
`dsh.engines.dsh` / `dsh.compatibility.dsh` 两个字段 → 整条漏筛 → 装到
0.1.5-rc.3 上，客户端原生侧栏注册冲突：
  sidebarRight: tab type id "dsh-better-sidebar:files" is already registered

覆盖三类声明：
  ① dsh.engines.dsh          （semver 范围）
  ② dsh.compatibility.dsh    （版本线；裸版本 → 要求同一 X.Y.Z）
  ③ peerDependencies 里所有 @deepseek-ai/dsh*  （semver 范围）

判定语义：
  解析出「宿主不满足」 → exit 1（拦截），原因写 stdout
  字段缺失 / 取不到元数据 / 范围无法解析 → exit 0（放行，stdout 记 UNPARSED）

用法： dsh-host-compat.py <pkg>@<version> <host-version>
"""
import json
import re
import sys
import urllib.request

REGISTRY = "https://registry.npmjs.org/%s/%s"


def local_manifest(pkg):
    """注册表查不到（git/本地源安装，如 argo-dsh / aegis / dsh-at-file）时的回退：
    读本机已装包自己的 package.json。2026-09-25 补：此前这类包一律 FETCH-FAIL → fail-open，
    正是 dsh-at-file 翻车的盲区。"""
    import os
    roots = [os.environ.get("DSH_PROFILE_DIR"),
             os.path.expanduser("~/.dsh/profiles/web"),
             os.path.expanduser("~/.dsh/profiles")]
    for r in roots:
        if not r:
            continue
        f = os.path.join(r, "node_modules", pkg, "package.json")
        if os.path.isfile(f):
            try:
                return json.load(open(f, encoding="utf-8"))
            except Exception:
                pass
    return None


def parse(v):
    m = re.match(r"^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.\-]+))?", str(v).strip().lstrip("v"))
    if not m:
        return None
    pre = m.group(4)
    return (int(m.group(1)), int(m.group(2)), int(m.group(3)),
            pre.split(".") if pre else None)


def cmp_pre(a, b):
    """semver 预发布段比较；None 表示正式版（大于任何预发布）"""
    if a is None and b is None:
        return 0
    if a is None:
        return 1
    if b is None:
        return -1
    for x, y in zip(a, b):
        if x == y:
            continue
        xn, yn = x.isdigit(), y.isdigit()
        if xn and yn:
            return -1 if int(x) < int(y) else 1
        if xn:
            return -1
        if yn:
            return 1
        return -1 if x < y else 1
    return (len(a) > len(b)) - (len(a) < len(b))


def cmpv(v1, v2):
    a, b = parse(v1), parse(v2)
    if a is None or b is None:
        return None
    if a[:3] != b[:3]:
        return -1 if a[:3] < b[:3] else 1
    return cmp_pre(a[3], b[3])


def in_range(host, rng):
    """True/False = 已判定；None = 无法解析（放行）"""
    r = str(rng).strip()
    if not r or any(c in r for c in "*xX") or " - " in r or " " in r:
        return None
    if r.startswith("^"):
        lo = parse(r[1:])
        if lo is None:
            return None
        # 0.x 线：^0.1.7 → >=0.1.7 <0.2.0（0.x 的破坏位是 minor）
        hi = (lo[0] + 1, 0, 0) if lo[0] > 0 else (0, lo[1] + 1, 0)
        return cmpv(host, r[1:]) >= 0 and cmpv(host, "%d.%d.%d" % hi) < 0
    if r.startswith("~"):
        lo = parse(r[1:])
        if lo is None:
            return None
        return cmpv(host, r[1:]) >= 0 and cmpv(host, "0.%d.0" % (lo[1] + 1)) < 0
    if r.startswith(">="):
        return cmpv(host, r[2:]) >= 0
    if r.startswith(">"):
        return cmpv(host, r[1:]) > 0
    if r.startswith("<="):
        return cmpv(host, r[2:]) <= 0
    if r.startswith("<"):
        return cmpv(host, r[1:]) < 0
    if parse(r):                      # 裸版本 = 版本线：要求同一 X.Y.Z（忽略预发布后缀）
        hp, rp = parse(host), parse(r)
        return hp[:3] == rp[:3]
    return None


def any_alt(host, rng):
    """|| 多分支：任一真 → True；否则有假 → False；全不明 → None"""
    verdict = None
    for alt in str(rng).split("||"):
        r = in_range(host, alt.strip())
        if r is True:
            return True
        if r is False:
            verdict = False
    return verdict


def main():
    if len(sys.argv) < 3:
        print("用法: dsh-host-compat.py <pkg>@<version> <host-version> [declare]", file=sys.stderr)
        return 0
    cand, host = sys.argv[1], sys.argv[2]
    mode = sys.argv[3] if len(sys.argv) > 3 else ""
    pkg, ver = cand.rsplit("@", 1)

    try:
        req = urllib.request.Request(
            REGISTRY % (pkg.replace("/", "%2F"), ver),
            headers={"User-Agent": "dsh-host-compat-gate"})
        m = json.load(urllib.request.urlopen(req, timeout=15))
    except Exception as e:           # 注册表取不到 → 回退本机已装 manifest（git/本地源包）
        m = local_manifest(pkg)
        if m is None:
            print("FETCH-FAIL %s" % e)
            return 0                 # 两处都拿不到 → 仍 fail-open，但会在日志留痕
        print("LOCAL-MANIFEST %s" % e)

    decls = []
    d = m.get("dsh") or {}
    if isinstance(d.get("engines"), dict) and "dsh" in d["engines"]:
        decls.append(("dsh.engines.dsh", str(d["engines"]["dsh"])))
    if isinstance(d.get("compatibility"), dict) and "dsh" in d["compatibility"]:
        decls.append(("dsh.compatibility.dsh", str(d["compatibility"]["dsh"])))
    for k, v in (m.get("peerDependencies") or {}).items():
        if str(k).startswith("@deepseek-ai/dsh"):
            decls.append(("peer:" + k, str(v)))

    if not decls:
        # declare 模式：把「未声明宿主下限」作为独立信号返回（exit 3），供更新管线拦成「只报告」
        # 依据：2026-09-25 dsh-at-file 翻车正是无声明包（升级后有 settings API 破坏但无人预警）
        return 3 if mode == "declare" else 0

    bad, unparsed = [], []
    for label, rng in decls:
        r = any_alt(host, rng)
        if r is False:
            bad.append("%s=%s" % (label, rng))
        elif r is None:
            unparsed.append("%s=%s" % (label, rng))

    if bad:
        print("宿主不满足：" + "；".join(bad))
        return 1
    if unparsed:
        print("UNPARSED " + "；".join(unparsed))
    return 0


if __name__ == "__main__":
    sys.exit(main())
