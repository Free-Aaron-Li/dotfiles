#!/usr/bin/env python3
"""密钥卷里的凭据文件 → 「键值对」字段（供钥匙串按 keys/<相对路径>#<字段名> 存取）。

用法：keys-volume-fields.py <文件> <相对路径> <policy> [key覆盖] [chunk]
policy：secrets（缺省，只取名字像秘密的标量字段）| all（取全部标量字段）| blob（不拆）

输出（stdout，TAB 分隔；**值只进 stdout，不写日志、不进 argv**）：
  store<TAB><字段名><TAB><literal|base64><TAB><明文字节数><TAB><原始值的 base64>
  skip <TAB><字段名><TAB><原因>
  info <TAB><说明>
  meta <TAB><元数据 JSON（只有名字/编码/片数/字节，绝无值）>

约定：单值文件（没有键值结构）取 key 覆盖或 "value"，并去掉结尾换行（整块条目负责逐字节还原）。
值本身含换行/引号/反斜杠/非 ASCII ⇒ 按 base64 存（security -i 的限制）。
"""
import sys, re, json, base64
try:
    import tomllib
except Exception:
    tomllib = None
try:
    import yaml
except Exception:
    yaml = None

SECRET_NAME = re.compile(r"(?i)(password|passwd|secret|token|api[_-]?key|_key$|^key$|credential|auth|phrase|recovery|backup[_-]?code|private|cert)")
PLACEHOLDERS = {"ollama", "none", "null", "true", "false", "bearer", "changeme", "xxx", "test"}
MIN_LEN = 6


def leaves(o, p=""):
    if isinstance(o, dict):
        for k, v in o.items():
            yield from leaves(v, "%s.%s" % (p, k) if p else str(k))
    elif isinstance(o, list):
        for i, v in enumerate(o):
            yield from leaves(v, "%s[%d]" % (p, i))
    else:
        yield p, o


def unquote(v):
    v = v.strip()
    for q in ('"', "'"):
        if len(v) >= 2 and v.startswith(q) and v.endswith(q):
            return v[1:-1]
    return v


def parse(text, rel):
    if tomllib is not None:
        try:
            return [(n, str(v), type(v).__name__) for n, v in leaves(tomllib.loads(text))], "TOML"
        except Exception:
            pass
    s = text.lstrip()
    if rel.endswith(".json") or s[:1] in "[{":
        try:
            return [(n, str(v), type(v).__name__) for n, v in leaves(json.loads(text))], "JSON"
        except Exception:
            pass
    if yaml is not None and rel.endswith((".yaml", ".yml")):
        try:
            return [(n, str(v), type(v).__name__) for n, v in leaves(yaml.safe_load(text))], "YAML"
        except Exception:
            pass
    kv = re.findall(r"(?m)^[ \t]*([A-Za-z0-9_]+)[ \t]*:[ \t]*(\S.*)$", text)
    if len(kv) >= 2:
        return [(k, unquote(v), "str") for k, v in kv], "YAML(退化解析: 顶层 key: value)"
    asg = re.findall(r"(?m)^[ \t]*(?:export[ \t]+)?([A-Za-z_][A-Za-z0-9_]*)=(.+)$", text)
    if asg:
        return [(k, unquote(v), "str") for k, v in asg], "KEY=VALUE"
    kv1 = re.findall(r"(?m)^[ \t]*([A-Za-z_][A-Za-z0-9_.\-]*)[ \t]*=[ \t]*(.+)$", text)
    if kv1:
        return [(k, unquote(v), "str") for k, v in kv1], "单行键值(key = value)"
    if text.strip():
        return [("", text, "whole")], "单值(无键值结构)"
    return [], "空文件"


def payload(v):
    if ("\n" not in v) and all(32 <= ord(c) <= 126 for c in v) and '"' not in v and "\\" not in v:
        return "literal", v
    return "base64", base64.b64encode(v.encode("utf-8")).decode()


def main():
    f, rel = sys.argv[1], sys.argv[2]
    policy = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else "secrets"
    kov = sys.argv[4] if len(sys.argv) > 4 else ""
    chunk = int(sys.argv[5]) if len(sys.argv) > 5 and sys.argv[5].isdigit() else 3600
    text = open(f, "rb").read().decode("utf-8", "replace")
    fields, how = parse(text, rel)
    trailing_nl = text.endswith("\n")
    if len(fields) == 1 and fields[0][0] == "":          # 单值文件
        name = kov or "value"
        fields = [(name, re.sub(r"\n+$", "", fields[0][1]), "str")]
    meta = {"policy": policy, "source": how, "trailing_newline": trailing_nl, "fields": [], "skipped": []}
    print("info\t解析方式 %s ｜ 策略 %s ｜ 尾换行 %s" % (how, policy, "有" if trailing_nl else "无"))
    if policy == "blob":
        print("info\t策略 blob：不拆字段（该文件没有可独立使用的明文口令/值）")
    else:
        for name, v, kind in fields:
            if policy != "all" and not SECRET_NAME.search(name):
                continue
            if kind in ("bool", "int", "float"):
                # 布尔/数字一定不是口令：即便 policy=all 也跳过
                print("skip\t%s\t非文本(%s)" % (name, kind)); meta["skipped"].append({"name": name, "reason": "非文本(%s)" % kind}); continue
            if policy != "all" and len(v) < MIN_LEN:
                # 只对自动匹配的秘密字段做「过短/占位符」过滤；policy=all 是显式点名要存（如 ssh.toml 的用户名）
                print("skip\t%s\t过短(%d 字符)或疑似占位符" % (name, len(v))); meta["skipped"].append({"name": name, "reason": "过短(%d 字符)" % len(v)}); continue
            if policy != "all" and v.strip().lower() in PLACEHOLDERS:
                print("skip\t%s\t疑似占位符" % name); meta["skipped"].append({"name": name, "reason": "疑似占位符"}); continue
            enc, pl = payload(v)
            parts = max(1, (len(pl) + chunk - 1) // chunk)
            print("store\t%s\t%s\t%d\t%s" % (name, enc, len(v.encode("utf-8")), base64.b64encode(v.encode("utf-8")).decode()))
            meta["fields"].append({"name": name, "service_suffix": name, "encoding": enc, "parts": parts, "bytes": len(v.encode("utf-8")), "chunk_size": chunk})
    print("meta\t%s" % json.dumps(meta, ensure_ascii=False))


main()
