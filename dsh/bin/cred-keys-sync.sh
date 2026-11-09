#!/bin/bash
# cred-keys-sync.sh — 隐私条目「双存」同步：加密卷 /Volumes/keys ⇄ macOS 钥匙串
#
# 依据：先生 2026-09-27 令「这个密钥同时也在 keys/ 中存一个备份。keys/ 目前已经存储了很多
#       隐私信息了，同步存入钥匙串；注意后续说到的隐私信息都同步完成这两项操作。」
#       + 先生 2026-09-27 纠正「keys 说的是 /Volumes/keys，任何密码不允许存在非挂载卷 keys 以外的地方」
#       + ~/.dsh/AGENTS.md §5「凭据与密钥铁律」。
#
#   双存 = ① macOS 钥匙串（服务名见清单）② /Volumes/keys/<相对路径>（加固卷内，权限 600）
#   ⚠️ 明文只许存放在 **已挂载的 /Volumes/keys 卷内**；卷外（含 ~/doc、~/env、工作区、/tmp）一律禁止。
#   本脚本任何输出都不包含值；清单只记「名字 / 相对路径 / 服务名 / 编码 / 字节数 / 是否补尾换行」，
#   不记值、也不记值的摘要（低熵口令的摘要可被暴力反推）。
#
# 子命令：
#   sync                      按清单把卷内文件同步进钥匙串（缺失即写入、内容不同即更新）
#   check                     只报告双向状态（文件在不在 / 钥匙串在不在 / 是否一致）
#   export <服务名> <相对路径> 钥匙串 → 卷内文件（写 600；已登记的条目自动用其登记路径）
#   put <文件路径>             单个文件 → 钥匙串 + 登记进清单（新条目走它）
#   del <服务名> [--keep-file] 删除钥匙串条目 + 清单条目（默认连卷内文件一起删）
#   ls                        列出清单内容（不含值）
#   selftest                  自检（临时目录 + 假条目，跑完自删）
#
# 例：bash ~/.files/dsh/bin/cred-keys-sync.sh ls
#     bash ~/.files/dsh/bin/cred-keys-sync.sh put "/Volumes/keys/ecas/ecas-api-token.txt"
#     bash ~/.files/dsh/bin/cred-keys-sync.sh check
set -u

SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
# 路径在运行时解析（允许子命令/selftest 通过环境变量改向）
resolve_paths() {
  KEYS_DIR="${CRED_KEYS_DIR:-/Volumes/keys}"
  MANIFEST="${CRED_KEYS_MANIFEST:-$KEYS_DIR/.keychain-sync.json}"
}
resolve_paths
SEC_BIN="${CRED_SEC_BIN:-/usr/bin/security}"
ACCT="${CRED_ACCT:-$USER}"
TRUST="${CRED_TRUST:--T /usr/bin/security}"
umask 077
LC_ALL=C   # 字节语义：${#v} 计字节、[!-~] 逐字节判定（ASCII 判定必须逐字节，否则多字节字符漏判）

# 服务的写入实现（2026-09-27 实测）：`security add-generic-password -w` 的「输入两遍」协议
# **在 128 字符处静默截断**（128 完好、130 只剩 128）；`security -i` 从管道读命令行则无损
# （400/300 字符均验证通过），且值仍在管道里、不进 argv。故一律走 `security -i`。
# ⚠️ `security -i` 对**非 ASCII 值**会把它十六进制化（实测 e6b7b7… 被存成其 hex 串）⇒
# 值必须先 ASCII 化（见 stored_form：非 ASCII / 含 " \ 换行 ⇒ 存 base64）。服务名含中文可正常读写。
kc_write() { # $1=服务名 $2=已 ASCII 化的值
  local esc_n esc_v
  esc_n="${1//\\/\\\\}"; esc_n="${esc_n//\"/\\\"}"
  esc_v="${2//\\/\\\\}"; esc_v="${esc_v//\"/\\\"}"
  printf 'add-generic-password -a "%s" -s "%s" -U %s -w "%s"\n' "$ACCT" "$esc_n" "$TRUST" "$esc_v" \
    | "$SEC_BIN" -i >/dev/null 2>&1
}
byte_len() { printf '%s' "$1" | wc -c | tr -d ' '; }

die() { printf '错误：%s\n' "$*" >&2; exit 1; }
has_item() { "$SEC_BIN" find-generic-password -s "$1" >/dev/null 2>&1; }
get_val() { "$SEC_BIN" find-generic-password -s "$1" -w 2>/dev/null; }

# ---- 清单读写（只放元数据） ----
mf_service() { # $1=文件名 -> 服务名（清单优先，否则 keys/<名>）
  python3 - "$MANIFEST" "$1" <<'PY'
import json, sys, pathlib
mf, name = sys.argv[1], sys.argv[2]
p = pathlib.Path(mf)
svc = ""
if p.exists():
    try:
        svc = ((json.loads(p.read_text()).get("items") or {}).get(name) or {}).get("service", "")
    except Exception:
        svc = ""
print(svc or ("keys/" + name))
PY
}
mf_list() { # 列出清单：name<TAB>service<TAB>encoding<TAB>bytes<TAB>had_nl<TAB>rel
  [ -f "$MANIFEST" ] || return 0
  python3 - "$MANIFEST" <<'PY'
import json, sys, pathlib
p = pathlib.Path(sys.argv[1])
try:
    items = (json.loads(p.read_text()).get("items") or {})
except Exception:
    items = {}
for k, v in sorted(items.items()):
    print("\t".join([k, v.get("service", ""), v.get("encoding", "literal"),
                     str(v.get("bytes", 0)), "true" if v.get("had_trailing_nl") else "false",
                     v.get("rel", "") or k]))
PY
}
mf_meta() { # $1=文件名 $2=字段
  python3 - "$MANIFEST" "$1" "$2" <<'PY'
import json, sys, pathlib
p = pathlib.Path(sys.argv[1]); name, field = sys.argv[2], sys.argv[3]
out = ""
if p.exists():
    try:
        out = ((json.loads(p.read_text()).get("items") or {}).get(name) or {}).get(field, "")
    except Exception:
        out = ""
print("true" if out is True else ("false" if out is False else out))
PY
}
mf_meta_by_service() { # $1=服务名 $2=字段（导出时按服务的「原始文件」属性还原尾换行）
  python3 - "$MANIFEST" "$1" "$2" <<'PY'
import json, sys, pathlib
p = pathlib.Path(sys.argv[1]); svc, field = sys.argv[2], sys.argv[3]
out = ""
if p.exists():
    try:
        for v in ((json.loads(p.read_text()).get("items") or {})).values():
            if v.get("service") == svc:
                out = v.get(field, ""); break
    except Exception:
        out = ""
print("true" if out is True else ("false" if out is False else out))
PY
}
mf_put() { # $1=名 $2=服务名 $3=编码 $4=字节 $5=尾换行true/false $6=卷内相对路径
  python3 - "$MANIFEST" "$1" "$2" "$3" "$4" "$5" "$6" <<'PY'
import json, sys, pathlib, datetime
mf, name, svc, enc, size, hadnl, rel = sys.argv[1:8]
p = pathlib.Path(mf); p.parent.mkdir(parents=True, exist_ok=True)
try:
    d = json.loads(p.read_text()) if p.exists() else {}
except Exception:
    d = {}
d.setdefault("items", {})[name] = {
    "service": svc, "rel": rel, "encoding": enc, "bytes": int(size),
    "had_trailing_nl": hadnl == "true",
    "updated": datetime.datetime.now().strftime("%Y-%m-%d %H:%M"),
}
d["note"] = ("双存清单（先生 2026-09-27 令）：/Volumes/keys 卷内文件 ⇄ macOS 钥匙串。"
             "本文件不含值，也不含值的摘要。明文只许存放在已挂载的 /Volumes/keys 卷内。")
d["volume"] = "/Volumes/keys"
p.write_text(json.dumps(d, ensure_ascii=False, indent=2) + "\n")
PY
}

mf_del_by_service() { # $1=服务名 → 删除清单里 service 匹配的条目（输出被删的名字）
  python3 - "$MANIFEST" "$1" <<'PYY'
import json, pathlib, sys
mf, svc = sys.argv[1], sys.argv[2]
p = pathlib.Path(mf)
if not p.exists():
    sys.exit(0)
try:
    d = json.loads(p.read_text())
except Exception:
    sys.exit(0)
items = d.setdefault("items", {})
gone = [k for k, v in items.items() if isinstance(v, dict) and v.get("service") == svc]
for k in gone:
    items.pop(k, None)
p.write_text(json.dumps(d, ensure_ascii=False, indent=2) + "\n")
print("、".join(gone) if gone else "")
PYY
}

# ---- 路径：文件绝对路径 ⇄ 卷内相对路径 ----
rel_of() { # $1=文件绝对路径 -> 相对 KEYS_DIR 的路径（不在卷内则退回 basename）
  case "$1" in
    "$KEYS_DIR"/*) printf '%s' "${1#"$KEYS_DIR"/}" ;;
    *)             printf '%s' "$(basename "$1")" ;;
  esac
}
mf_rel() { # $1=文件名 -> 登记的相对路径（无则退回名字）
  local r; r="$(mf_meta "$1" rel)"; [ -n "$r" ] || r="$1"; printf '%s' "$r"
}

# ---- 文件内容 ⇄ 钥匙串存值 的统一换算（put 与 check 必须用同一套） ----
content_of() { cat "$1"; }                                   # 原样（尾换行由调用方判定）
# 纯可打印 ASCII 判定（bash 3.2 的 case 方括号类在含空格范围时解析失败 ⇒ 用 tr 逐字节判定）
printable_ascii_only() { [ -z "$(printf '%s' "$1" | tr -d '\040-\176' 2>/dev/null)" ]; }
# 钥匙串里实际存放的形式：单行且「纯可打印 ASCII、且不含 " 与 \」→ 原样；否则 base64。
# 输出 "<encoding>\t<存值>"（encoding ∈ literal|base64；存值恒为 ASCII）。
stored_form() {
  local v enc val
  v="$(content_of "$1")"
  if printable_ascii_only "$v" && [ "${v#*\"}" = "$v" ] && [ "${v#*\\}" = "$v" ] && [ "${v#*$'\n'}" = "$v" ]; then
    enc=literal; val="$v"
  else
    enc=base64; val="$(printf '%s' "$v" | base64 | tr -d '\n')"
  fi
  printf '%s\t%s' "$enc" "$val"
}
encoding_for_file() { stored_form "$1" | cut -f1; }
expected_for_file() { stored_form "$1" | cut -f2; }
# 钥匙串里的值 → 明文（按编码还原；单行 ASCII 原样、base64 解码）
plain_of_value() { # $1=值 $2=encoding
  case "$2" in
    base64) printf '%s' "$1" | base64 -d 2>/dev/null ;;
    *)      printf '%s' "$1" ;;
  esac
}

# ---- 核心：一个文件 → 钥匙串 ----
put_file() { # $1=文件路径  -> 打印 "<状态> <相对路径> <服务名>"
  local f="$1" name rel svc val enc had_nl last b64 cur line form
  [ -f "$f" ] || die "不是文件：$f"
  name="$(basename "$f")"
  rel="$(rel_of "$f")"
  [ "${name#.}" = "$name" ] || return 0        # 跳过清单等隐藏文件
  svc="$(mf_service "$name")"
  # 值：命令替换会去掉全部尾换行；先探测原本是否有尾换行
  last="$(tail -c 1 "$f" 2>/dev/null || true)"
  if [ -z "$last" ]; then had_nl=true; else had_nl=false; fi
  val="$(content_of "$f")"
  [ -n "$val" ] || { printf '跳过(空) %s %s\n' "$rel" "$svc"; return 0; }
  # 存值形式：多行 / 含 " 或 \ / 非 ASCII ⇒ base64（详见 stored_form 与 kc_write 注释）
  form="$(stored_form "$f")"
  enc="${form%%$'\t'*}"; b64="${form#*$'\t'}"
  if has_item "$svc"; then
    cur="$(get_val "$svc")"
    if [ "$cur" = "$b64" ]; then
      mf_put "$name" "$svc" "$enc" "$(wc -c <"$f" | tr -d ' ')" "$had_nl" "$rel"
      printf '一致 %s %s\n' "$rel" "$svc"; return 0
    fi
    line="更新"
  else
    line="新增"
  fi
  kc_write "$svc" "$b64" || { printf '失败(写入报错) %s %s\n' "$rel" "$svc"; return 1; }
  cur="$(get_val "$svc")"          # 写后校验：截断/编码错误必须当场暴露，不许静默
  [ "$cur" = "$b64" ] || { printf '失败(写后不一致，可能被截断) %s %s（应 %s 字节，实 %s 字节）\n' \
    "$rel" "$svc" "${#b64}" "${#cur}"; return 1; }
  mf_put "$name" "$svc" "$enc" "$(wc -c <"$f" | tr -d ' ')" "$had_nl" "$rel"
  printf '%s %s %s（%s）\n' "$line" "$rel" "$svc" "$enc"
}

keychain_has_file() { # $1=文件名 $2=相对路径 -> 单向核对打印
  local name="$1" rel="$2" svc enc val got
  svc="$(mf_service "$name")"
  enc="$(mf_meta "$name" encoding)"; [ -n "$enc" ] || enc="$(encoding_for_file "$KEYS_DIR/$rel")"
  val="$(expected_for_file "$KEYS_DIR/$rel")"
  if ! has_item "$svc"; then printf '✗缺钥匙串 %s（服务名 %s）\n' "$rel" "$svc"; return 1; fi
  got="$(get_val "$svc")"
  if [ "$got" = "$val" ]; then printf '✓ %s（服务名 %s，%s）\n' "$rel" "$svc" "$enc"; return 0; fi
  printf '≠内容不同 %s（服务名 %s，%s）\n' "$rel" "$svc" "$enc"; return 1
}

cmd_sync() {
  [ -d "$KEYS_DIR" ] || die "目录不存在（卷未挂载？）：$KEYS_DIR"
  local name svc enc size hadnl rel n=0 bad=0 miss=0
  printf '卷内文件 → 钥匙串：%s（按清单）\n' "$KEYS_DIR"
  while IFS="$(printf '\t')" read -r name svc enc size hadnl rel; do
    [ -n "$name" ] || continue
    if [ ! -f "$KEYS_DIR/$rel" ]; then
      printf '⚠ 卷内缺文件 %s（服务名 %s）→ bash %s export %s\n' "$rel" "$svc" "$0" "$svc"
      miss=$((miss + 1)); continue
    fi
    n=$((n + 1))
    put_file "$KEYS_DIR/$rel" || bad=$((bad + 1))
  done <<EOF
$(mf_list)
EOF
  printf '处理 %d 个文件，失败 %d 个，卷内缺文件 %d 个\n' "$n" "$bad" "$miss"
  [ "$bad" -eq 0 ] || return 1
  return 0
}

cmd_check() {
  [ -d "$KEYS_DIR" ] || die "目录不存在（卷未挂载？）：$KEYS_DIR"
  local name svc enc size hadnl rel bad=0
  printf '== 卷内文件 ⇄ 钥匙串 逐项核对 ==\n'
  while IFS="$(printf '\t')" read -r name svc enc size hadnl rel; do
    [ -n "$name" ] || continue
    if [ ! -f "$KEYS_DIR/$rel" ]; then
      printf '⚠ 缺文件 %s（服务名 %s）→ export %s\n' "$rel" "$svc" "$svc"
      bad=$((bad + 1)); continue
    fi
    keychain_has_file "$name" "$rel" || bad=$((bad + 1))
  done <<EOF
$(mf_list)
EOF
  [ "$bad" -eq 0 ] && printf '核对结果：%s 项全部一致\n' "$(mf_list | grep -c .)" || printf '核对结果：%d 项需要处理\n' "$bad"
  return 0
}

cmd_export() { # $1=服务名 $2=相对路径（已登记条目以登记路径为准）
  [ $# -ge 2 ] || die "export 需要：服务名 相对路径"
  local svc="$1" target="$2" val hadnl enc rel
  has_item "$svc" || die "钥匙串里没有服务名 $svc"
  # 已登记条目：若给出的文件名与登记路径同名，说明是「就地恢复」→ 用登记路径（自动落回原主题目录）
  rel="$(mf_meta_by_service "$svc" rel)"
  if [ -z "$rel" ] || [ "$(basename "$rel")" != "$(basename "$target")" ]; then rel="$target"; fi
  val="$(get_val "$svc")" || die "取值失败"
  [ -n "$val" ] || die "取到的值为空"
  hadnl="$(mf_meta_by_service "$svc" had_trailing_nl)"
  enc="$(mf_meta_by_service "$svc" encoding)"; [ -n "$enc" ] || enc=literal
  val="$(plain_of_value "$val" "$enc")"
  [ -n "$val" ] || die "解码失败（encoding=${enc}）"
  mkdir -p "$KEYS_DIR/$(dirname "$rel")"
  printf '%s' "$val" >"$KEYS_DIR/$rel"
  [ "$hadnl" = true ] && printf '\n' >>"$KEYS_DIR/$rel"
  chmod 600 "$KEYS_DIR/$rel"
  mf_put "$(basename "$rel")" "$svc" "$enc" "$(wc -c <"$KEYS_DIR/$rel" | tr -d ' ')" "${hadnl:-false}" "$rel"
  printf '已导出钥匙串 %s → %s（600，%s 字节，编码 %s）\n' "$svc" "$KEYS_DIR/$rel" "$(wc -c <"$KEYS_DIR/$rel" | tr -d ' ')" "$enc"
}

cmd_del() { # $1=服务名 [--keep-file]
  [ $# -ge 1 ] || die "del 需要服务名（如 keys/xxx.txt）"
  local svc="$1"; shift
  local keep=0; [ "${1:-}" = "--keep-file" ] && keep=1
  local name rel; name="$(mf_meta_by_service "$svc" name)"
  rel="$(mf_meta_by_service "$svc" rel)"; [ -n "$rel" ] || rel="$name"
  /usr/bin/security delete-generic-password -s "$svc" >/dev/null 2>&1 || true
  local removed; removed="$(mf_del_by_service "$svc")"
  local tail=""
  if [ "$keep" != 1 ] && [ -n "$rel" ]; then rm -f "$KEYS_DIR/$rel"; tail="；卷内文件 $rel"; fi
  printf '已删除：钥匙串条目 %s；清单条目 %s%s\n' "$svc" "${removed:-（无）}" "$tail"
}

cmd_ls() {
  printf '清单：%s\n' "$MANIFEST"
  printf '%-34s %-32s %-38s %-8s %6s %s\n' 名字 卷内相对路径 服务名 编码 字节 尾换行
  mf_list | while IFS="$(printf '\t')" read -r name svc enc size hadnl rel; do
    [ -n "$name" ] || continue
    printf '%-34s %-32s %-38s %-8s %6s %s\n' "$name" "$rel" "$svc" "$enc" "$size" "$hadnl"
  done
}

cmd_selftest() {
  local td fail=0 f
  td="$(mktemp -d)"; export CRED_KEYS_DIR="$td" CRED_KEYS_MANIFEST="$td/.keychain-sync.json"
  resolve_paths
  printf 'ONELINE-SELFTEST-abc123\n' >"$td/one.txt"
  printf 'line1-AAA\nline2-BBB\n' >"$td/multi.txt"
  python3 -c "import sys;open(sys.argv[1],'w').write('L'*300)" "$td/long.txt"
  printf '混合 "引号" \\反斜杠\\ 与中文\n第二行\n' >"$td/混合.txt"
  chmod 600 "$td"/*.txt
  printf '1) put（多行/超长/中文 混合）… '
  for f in "$td"/one.txt "$td"/multi.txt "$td"/long.txt "$td/混合.txt"; do put_file "$f" >/dev/null || fail=1; done
  [ "$fail" -eq 0 ] && echo OK || echo FAIL
  printf '2) check 全绿… '; cmd_check | grep -q '✗\|≠\|⚠' && { echo FAIL; fail=1; } || echo OK
  printf '3) 服务名 keys/one.txt 已写入… '; has_item "keys/one.txt" && echo OK || { echo FAIL; fail=1; }
  printf '4) 多行内容无损（base64 解码比对）… '
  if [ "$(get_val "keys/multi.txt" | base64 -d 2>/dev/null)" = "$(printf 'line1-AAA\nline2-BBB')" ]; then echo OK; else echo FAIL; fail=1; fi
  printf '5) 超长值 300 字符无损（提示协议此处会截到 128）… '
  if [ "$(get_val "keys/long.txt")" = "$(cat "$td/long.txt")" ]; then echo OK; else echo "FAIL（读回 $(get_val "keys/long.txt" | wc -c | tr -d ' ') 字节）"; fail=1; fi
  printf '6) 幂等（二次 sync 应为「一致」）… '; cmd_sync | grep -q '^一致 one.txt' && echo OK || { echo FAIL; fail=1; }
  printf '7) export 回写（含中文名/多行）… '
  cmd_export "keys/混合.txt" "roundtrip.txt" >/dev/null 2>&1 && cmp -s "$td/混合.txt" "$td/roundtrip.txt" && echo OK || { echo FAIL; fail=1; }
  printf '8) 清单登记了相对路径… '
  if [ "$(mf_meta multi.txt rel)" = "multi.txt" ]; then echo OK; else echo FAIL; fail=1; fi
  printf '9) 清理… '
  for s in keys/one.txt keys/multi.txt keys/long.txt "keys/混合.txt"; do "$SEC_BIN" delete-generic-password -a "$ACCT" -s "$s" >/dev/null 2>&1; done
  rm -rf "$td"; echo OK
  [ "$fail" -eq 0 ] && printf '自检全部通过\n' || printf '自检有失败项\n'
  return "$fail"
}

case "${1:-sync}" in
  sync)     shift 2>/dev/null || true; cmd_sync ;;
  check)    cmd_check ;;
  export)   shift; cmd_export "$@" ;;
  put)      shift; [ $# -ge 1 ] || die "put 需要文件路径"; put_file "$1" ;;
  del|rm)   shift; cmd_del "$@" ;;
  ls)       cmd_ls ;;
  selftest) cmd_selftest ;;
  -h|--help|help)
    sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//' ;;
  *) die "未知子命令：$1" ;;
esac
