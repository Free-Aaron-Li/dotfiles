#!/bin/bash
# 密钥卷（/Volumes/keys）→ macOS 钥匙串：镜像 + 口令「键值对化」
# 服务名规则（统一）：
#   文件级条目（整块、逐字节可还原）： keys/<卷内相对路径>            ［长则 #1..#N 分片］
#   字段级条目（统一键值对，读口令用）： keys/<卷内相对路径>#<字段名>  ［长则 #字段名#1..#N］
# 例：keys/ecas/mqtt.toml（整块） ｜ keys/ecas/mqtt.toml#password（口令值，明文）
#
# 子命令：
#   list                   列出清单每一项的镜像状态（从不打印值）
#   check                  逐项、逐字段核对钥匙串与卷；有异常 ⇒ 退出码 1
#   sync                   按清单写入/更新钥匙串（含字段级键值对），清理多余分片与多余字段
#   get <R> <字段> [--len] 取一个字段的值（默认打印明文；--len 只打印长度/编码，安全）
#   restore <R> [目标]      用文件级条目逐字节还原（默认 stdout；目标为普通文件时 chmod 600）
#
# 清单 CRED_VOL_LIST 每行：<相对路径> [| policy=secrets|all|blob] [| key=<单值文件的字段名>]
#   policy 缺省 secrets：解析结构后只取「名字像秘密」的标量字段（password/secret/token/api_key/…）
#          all        ：取全部标量字段（如 ssh.toml：键名本身就是凭据名）
#          blob       ：不拆字段（无明文口令 / 二进制 / 脚本历史），只留文件级条目
# 状态清单 CRED_VOL_MANIFEST：只记服务名/编码/片数/字节数/字段名与跳过原因，**不记值、不记值摘要**。
# 字段拆解由 keys-volume-fields.py 负责（TOML / JSON / YAML(含退化解析) / KEY=VALUE / 单值文件）。
# 变量：CRED_VOL_DIR / CRED_VOL_LIST / CRED_VOL_MANIFEST / CRED_VOL_FIELDS_PY / CRED_VOL_CHUNK
set -u
umask 077
LC_ALL=C; export LC_ALL

VOL="${CRED_VOL_DIR:-/Volumes/keys}"
LIST="${CRED_VOL_LIST:-$HOME/.files/dsh/keys-volume-keychain.list}"
MANIFEST="${CRED_VOL_MANIFEST:-$HOME/.files/dsh/keys-volume-keychain.json}"
FIELDS_PY="${CRED_VOL_FIELDS_PY:-$HOME/.files/dsh/bin/keys-volume-fields.py}"

# ---- 解释器固定（2026-11-22）--------------------------------------------------
# launchd 作业的 PATH 只有 /usr/bin:/bin:/usr/sbin:/sbin ⇒ python3 落到 /usr/bin/python3(3.9)，
# 没有 tomllib，退化 TOML 解析会把嵌套键输出成点号名（network_identity.network_secret），
# 与钥匙串里存的扁平字段（network_secret）错位 ⇒ 每日巡检误报「5 项不一致」。
# 固定为带 tomllib 的解释器；可用 CRED_VOL_PYTHON 覆盖。
PY="${CRED_VOL_PYTHON:-}"
if [ -z "$PY" ]; then
  for _c in /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do
    if [ -x "$_c" ] && "$_c" -c 'import tomllib' >/dev/null 2>&1; then PY="$_c"; break; fi
  done
fi
if [ -z "$PY" ]; then
  if command -v python3 >/dev/null 2>&1 && python3 -c 'import tomllib' >/dev/null 2>&1; then PY="$(command -v python3)"; fi
fi
[ -n "$PY" ] || die "找不到带 tomllib 的 python3；可用 CRED_VOL_PYTHON=/path/to/python3 指定"
SEC="/usr/bin/security"
ACCT="$(id -un)"
PREFIX="keys"
TRUST="/usr/bin/security"
CHUNK="${CRED_VOL_CHUNK:-3600}"
TAB="$(printf '\t')"
KC_NAMES=""
WS_ST=""; WS_N=0; WS_REMOVED=0
PF_BAD=0; PF_N=0; CHK_BAD=0
PO_ENC=""; PO_PAYLOAD=""

die() { printf '错误：%s\n' "$*" >&2; exit 1; }
svc_of() { printf '%s/%s' "$PREFIX" "$1"; }
list_entries() { grep -v '^[[:space:]]*#' "$LIST" 2>/dev/null | grep -v '^[[:space:]]*$'; }
line_rel() { printf '%s' "${1%%|*}" | sed 's/[[:space:]]*$//'; }
line_opt() { printf '%s' "$1" | sed -n "s/.*|[[:space:]]*$2[[:space:]]*=[[:space:]]*\([^|]*\).*/\1/p" | sed 's/[[:space:]]*$//'; }
line_policy() { local v; v="$(line_opt "$1" policy)"; printf '%s' "${v:-secrets}"; }
line_key() { line_opt "$1" key; }
volume_mounted() { [ -d "$VOL" ]; }
printable_ascii_only() { [ -z "$(printf '%s' "$1" | tr -d '\040-\176' 2>/dev/null)" ]; }

kc_load_names() { [ -n "$KC_NAMES" ] && return 0; KC_NAMES="$("$SEC" dump-keychain 2>/dev/null | sed -n 's/.*"svce"<blob>="//; s/"$//p')"; }
has_item() { kc_load_names; printf '%s\n' "$KC_NAMES" | grep -qxF -e "$1"; }
get_val() { "$SEC" find-generic-password -s "$1" -w 2>/dev/null; }
kc_delete() { "$SEC" delete-generic-password -s "$1" >/dev/null 2>&1; kc_note_del "$1"; }
kc_note_add() { [ -n "$KC_NAMES" ] || return 0; KC_NAMES="$KC_NAMES
$1"; }
kc_note_del() { [ -n "$KC_NAMES" ] || return 0; KC_NAMES="$(printf '%s\n' "$KC_NAMES" | grep -vxF -e "$1")"; }
kc_write() { # $1=服务名 $2=单行 ASCII 值（值经 stdin，不带 -d，避免回显）
  "$SEC" -i >/dev/null 2>&1 <<EOF
add-generic-password -a "$ACCT" -s "$1" -U -w "$2" -T "$TRUST"
EOF
  kc_note_add "$1"
}

payload_of() { # $1=文件 → PO_ENC / PO_PAYLOAD（按原始字节，尾换行不丢）
  local f="$1" v b64 gz nl
  nl="$(wc -l <"$f" | tr -d ' ')"
  if [ "$nl" = 0 ]; then
    v="$(cat "$f")"
    if printable_ascii_only "$v" && [ "${v#*\"}" = "$v" ] && [ "${v#*\\}" = "$v" ]; then
      PO_ENC=literal; PO_PAYLOAD="$v"; return 0
    fi
  fi
  b64="$(base64 <"$f" | tr -d '\n')"
  if [ "${#b64}" -le "$CHUNK" ]; then PO_ENC=base64; PO_PAYLOAD="$b64"; return 0; fi
  gz="$(gzip -9nc "$f" | base64 | tr -d '\n')" # -n：不写时间戳/文件名 ⇒ 可复现
  PO_ENC=gzip64; PO_PAYLOAD="$gz"
}
parts_of_payload() { local n="${1:-0}"; printf '%s' "$(( (n + CHUNK - 1) / CHUNK ))"; }
item_name() { # $1=基准服务名 $2=序号 $3=总分片数(<=1 ⇒ 单片)
  if [ "${3:-0}" -le 1 ]; then printf '%s' "$1"; else printf '%s#%s' "$1" "$2"; fi
}
chunk_at() { local off=$(( ($2 - 1) * CHUNK )); printf '%s' "${1:$off:$CHUNK}"; }
byte_size() { wc -c <"$1" | tr -d ' '; }
file_mtime() { stat -f '%Sm' -t '%Y-%m-%d %H:%M' "$1" 2>/dev/null; }

mf_get() { # $1=相对路径 $2=字段
"$PY" - "$MANIFEST" "$1" "$2" <<'PY'
import json, sys
mp, rel, key = sys.argv[1], sys.argv[2], sys.argv[3]
try: mf = json.load(open(mp, encoding="utf-8"))
except Exception: mf = {}
v = (mf.get("items", {}).get(rel) or {}).get(key)
print("" if v is None else v)
PY
}
mf_put() { # $1=相对路径 $2=服务名 $3=编码 $4=分片数 $5=载荷字节 $6=文件字节 $7=mtime $8=分片大小
"$PY" - "$MANIFEST" "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" <<'PY'
import json, sys, datetime
mp, rel, svc, enc, parts, pbytes, fbytes, mtime, chunk = sys.argv[1:10]
try: mf = json.load(open(mp, encoding="utf-8"))
except Exception: mf = {}
it = mf.setdefault("items", {}).setdefault(rel, {})
_h = it.get("history")
hist = list(_h) if isinstance(_h, list) else []   # 兼容旧清单里的 bool 残留（list(False) 会 TypeError）
if _h is not None and not isinstance(_h, list): it.pop("history", None)  # 清掉旧版遗留的 bool 残留
if "bytes" in it and it["bytes"] != int(fbytes):
    hist.append({"bytes": it["bytes"], "mtime": it.get("mtime")})
it.update({"service": svc, "encoding": enc, "parts": int(parts), "payload_bytes": int(pbytes),
           "bytes": int(fbytes), "mtime": mtime,
           "updated": datetime.datetime.now().strftime("%Y-%m-%d %H:%M")})
if int(parts) > 1: it["chunk_size"] = int(chunk)
else: it.pop("chunk_size", None)
if hist: it["history"] = hist[-5:]
json.dump(mf, open(mp, "w", encoding="utf-8"), ensure_ascii=False, indent=2, sort_keys=True)
PY
chmod 600 "$MANIFEST" 2>/dev/null
}
mf_put_fields() { # $1=相对路径 $2=解析器的 meta JSON（只含名字/编码/片数/字节，绝无值）
# 注意：程序走 `python3 -`（脚本占用了 stdin），所以 meta 用 argv 传，不能从 stdin 读
"$PY" - "$MANIFEST" "$1" "$2" <<'PY'
import json, sys
mp, rel, raw = sys.argv[1], sys.argv[2], sys.argv[3]
try: mf = json.load(open(mp, encoding="utf-8"))
except Exception: mf = {}
it = mf.setdefault("items", {}).setdefault(rel, {})
meta = json.loads(raw)
it["policy"] = meta.get("policy"); it["parse"] = meta.get("source")
it["trailing_newline"] = meta.get("trailing_newline")
it["fields"] = meta.get("fields") or []; it["skipped"] = meta.get("skipped") or []
json.dump(mf, open(mp, "w", encoding="utf-8"), ensure_ascii=False, indent=2, sort_keys=True)
PY
chmod 600 "$MANIFEST" 2>/dev/null
}
mf_field_names() {
"$PY" - "$MANIFEST" "$1" <<'PY'
import json, sys
mp, rel = sys.argv[1], sys.argv[2]
try: mf = json.load(open(mp, encoding="utf-8"))
except Exception: mf = {}
for f in (mf.get("items", {}).get(rel) or {}).get("fields") or []:
    print(f.get("name", ""))
PY
}
mf_field_get() { # $1=rel $2=字段名 $3=属性
"$PY" - "$MANIFEST" "$1" "$2" "$3" <<'PY'
import json, sys
mp, rel, name, key = sys.argv[1:5]
try: mf = json.load(open(mp, encoding="utf-8"))
except Exception: mf = {}
for f in (mf.get("items", {}).get(rel) or {}).get("fields") or []:
    if f.get("name") == name:
        v = f.get(key); print("" if v is None else v); break
PY
}
prune_parts() { # $1=基准服务名 $2=应有分片数
  local svc="$1" want="$2" i=1 removed=0 nm
  while [ "$i" -le 40 ]; do
    nm="$(item_name "$svc" "$i" 2)"   # 2 ⇒ 强制 #i 形式
    if [ "$i" -gt "$want" ] && has_item "$nm"; then kc_delete "$nm"; removed=$((removed + 1)); fi
    i=$((i + 1))
  done
  printf '%s' "$removed"
}

write_service() { # $1=服务名 $2=载荷 → WS_ST / WS_N / WS_REMOVED（分片、写后回读校验）
  local svc="$1" payload="$2" n i nm ck changed=0 st
  n="$(parts_of_payload "${#payload}")"; [ "$n" -ge 1 ] || n=1
  if [ "$n" -eq 1 ]; then
    if has_item "$svc" && [ "$(get_val "$svc")" = "$payload" ]; then st=一致
    else
      if has_item "$svc"; then st=更新; else st=新增; fi
      kc_write "$svc" "$payload" || return 1
      [ "$(get_val "$svc")" = "$payload" ] || return 2
      changed=1
    fi
  else
    i=1
    while [ "$i" -le "$n" ]; do
      nm="$(item_name "$svc" "$i" "$n")"; ck="$(chunk_at "$payload" "$i")"
      if ! { has_item "$nm" && [ "$(get_val "$nm")" = "$ck" ]; }; then
        kc_write "$nm" "$ck" || return 1
        [ "$(get_val "$nm")" = "$ck" ] || return 2
        changed=1
      fi
      i=$((i + 1))
    done
    has_item "$svc" && kc_delete "$svc"
    if [ "$changed" -gt 0 ]; then st=分片写入; else st=分片一致; fi
  fi
  WS_ST="$st"; WS_N="$n"; WS_REMOVED="$(prune_parts "$svc" "$n")"
  return 0
}

put_one() { # $1=相对路径（文件级整块条目）
  local rel="$1" f="$VOL/$1" svc
  [ -f "$f" ] || { printf '  ✗卷内没有该文件：%s\n' "$rel"; PF_BAD=$((PF_BAD + 1)); return 1; }
  payload_of "$f"; svc="$(svc_of "$rel")"
  if write_service "$svc" "$PO_PAYLOAD"; then
    printf '  · 整块：%s ｜ 文件 %s 字节 ｜ 载荷 %s 字节 ｜ %s 片%s\n' \
      "$PO_ENC" "$(byte_size "$f")" "${#PO_PAYLOAD}" "$WS_N" \
      "$([ "$WS_REMOVED" != 0 ] && printf ' ｜清理旧分片 %s 个' "$WS_REMOVED")"
    mf_put "$rel" "$svc" "$PO_ENC" "$WS_N" "${#PO_PAYLOAD}" "$(byte_size "$f")" "$(file_mtime "$f")" "$CHUNK"
  else
    printf '  ✗整块写入失败：%s（%s）\n' "$rel" "$WS_ST"; PF_BAD=$((PF_BAD + 1)); return 1
  fi
}

put_fields() { # $1=相对路径 $2=policy $3=key覆盖 → 每个字段一条条目
  local rel="$1" policy="$2" kov="${3:-}" kind a b c d pl svc meta_json="" n=0
  [ -f "$VOL/$rel" ] || { PF_N=0; return 0; }
  [ -f "$FIELDS_PY" ] || die "缺少字段解析器：$FIELDS_PY"
  while IFS="$TAB" read -r kind a b c d; do
    case "$kind" in
      store)
        if [ "$b" = literal ]; then pl="$(printf '%s' "$d" | base64 -D 2>/dev/null)"; else pl="$d"; fi
        svc="$(svc_of "$rel")#$a"
        if write_service "$svc" "$pl"; then
          n=$((n + 1))
          printf '    · %s#%s ｜ %s ｜ %s 字节 ｜ %s 片%s\n' "$rel" "$a" "$b" "$c" "$WS_N" \
            "$([ "$WS_REMOVED" != 0 ] && printf ' ｜清理旧分片 %s 个' "$WS_REMOVED")"
        else
          PF_BAD=$((PF_BAD + 1)); printf '    ✗字段写入失败：%s#%s（%s）\n' "$rel" "$a" "$WS_ST"
        fi
        ;;
      skip) printf '    – 跳过 %s#%s：%s\n' "$rel" "$a" "$b" ;;
      meta) meta_json="$a" ;;
      info) printf '    · %s\n' "$a" ;;
    esac
  done < <("$PY" "$FIELDS_PY" "$VOL/$rel" "$rel" "$policy" "$kov" "$CHUNK" 2>/dev/null)
  [ -n "$meta_json" ] && mf_put_fields "$rel" "$meta_json"
  PF_N="$n"
  return 0
}

expected_field_names() { # $1=rel $2=policy $3=key
  if [ -f "$VOL/$1" ]; then
    "$PY" "$FIELDS_PY" "$VOL/$1" "$1" "$2" "${3:-}" "$CHUNK" 2>/dev/null | awk -F'\t' '$1=="store"{print $2}' | sort -u
  else
    mf_field_names "$1" | sort -u
  fi
}
kc_field_names() { # $1=rel → 钥匙串里该文件已存在的字段名（去掉 #序号）
  local pfx; pfx="$(svc_of "$1")#"
  kc_load_names
  printf '%s\n' "$KC_NAMES" | while IFS= read -r nm; do
    case "$nm" in "$pfx"*) printf '%s\n' "${nm#$pfx}" | sed 's/#[0-9][0-9]*$//' ;; esac
  done | sed '/^$/d' | grep -v '^[0-9][0-9]*$' | sort -u
}
extra_field_names() { # $1=rel $2=policy $3=key → 钥匙串里多出来的字段名
  comm -13 <(expected_field_names "$1" "$2" "${3:-}") <(kc_field_names "$1") 2>/dev/null
}
prune_extra_fields() {
  local rel="$1" nm
  while IFS= read -r nm; do
    [ -n "$nm" ] || continue
    kc_delete "$(svc_of "$rel")#$nm"
    printf '    · 清理多余字段条目：%s#%s\n' "$rel" "$nm"
  done < <(extra_field_names "$rel" "$2" "${3:-}")
}

check_fields() { # $1=rel $2=policy $3=key
  local rel="$1" policy="$2" kov="${3:-}" f="$VOL/$1" kind a b c d pl svc nm
  if [ -f "$f" ]; then
    while IFS="$TAB" read -r kind a b c d; do
      [ "$kind" = store ] || continue
      if [ "$b" = literal ]; then pl="$(printf '%s' "$d" | base64 -D 2>/dev/null)"; else pl="$d"; fi
      svc="$(svc_of "$rel")#$a"
      if ! has_item "$svc"; then printf '✗缺钥匙串字段 %s#%s\n' "$rel" "$a"; CHK_BAD=$((CHK_BAD + 1))
      elif [ "$(get_val "$svc")" != "$pl" ]; then printf '≠字段内容不同 %s#%s\n' "$rel" "$a"; CHK_BAD=$((CHK_BAD + 1)); fi
    done < <("$PY" "$FIELDS_PY" "$f" "$rel" "$policy" "$kov" "$CHUNK" 2>/dev/null)
  else
    while IFS= read -r nm; do
      [ -n "$nm" ] || continue
      svc="$(svc_of "$rel")#$nm"
      has_item "$svc" || { printf '✗缺钥匙串字段 %s#%s\n' "$rel" "$nm"; CHK_BAD=$((CHK_BAD + 1)); }
    done < <(mf_field_names "$rel")
  fi
}

check_one() { # $1=清单行
  local line="$1" rel policy kov f enc payload svc n i nm got total=0 enc_exp parts_exp
  line="$1"; rel="$(line_rel "$line")"; policy="$(line_policy "$line")"; kov="$(line_key "$line")"
  f="$VOL/$rel"; svc="$(svc_of "$rel")"
  enc_exp="$(mf_get "$rel" encoding)"; parts_exp="$(mf_get "$rel" parts)"; [ -n "$parts_exp" ] || parts_exp=1
  if [ -f "$f" ]; then
    payload_of "$f"; enc="$PO_ENC"; payload="$PO_PAYLOAD"
    n="$(parts_of_payload "${#payload}")"; [ "$n" -ge 1 ] || n=1
    if [ "$n" -eq 1 ]; then
      if ! has_item "$svc"; then printf '✗缺钥匙串整块条目 %s\n' "$rel"; CHK_BAD=$((CHK_BAD + 1))
      else got="$(get_val "$svc")"; [ "$got" = "$payload" ] || { printf '≠整块内容不同 %s\n' "$rel"; CHK_BAD=$((CHK_BAD + 1)); }; fi
    else
      i=1
      while [ "$i" -le "$n" ]; do
        nm="$(item_name "$svc" "$i" "$n")"
        if ! has_item "$nm"; then printf '✗缺分片 %s#%s/%s\n' "$rel" "$i" "$n"; CHK_BAD=$((CHK_BAD + 1))
        else got="$(get_val "$nm")"; total=$((total + ${#got}))
          [ "$got" = "$(chunk_at "$payload" "$i")" ] || { printf '≠分片内容不同 %s#%s/%s\n' "$rel" "$i" "$n"; CHK_BAD=$((CHK_BAD + 1)); }
        fi
        i=$((i + 1))
      done
      has_item "$svc" && { printf '≠多余单片条目 %s（应为 %s 片）\n' "$rel" "$n"; CHK_BAD=$((CHK_BAD + 1)); }
    fi
  else
    if [ -z "$enc_exp" ]; then printf '✗清单无记录且卷内无文件 %s\n' "$rel"; CHK_BAD=$((CHK_BAD + 1))
    elif [ "${parts_exp:-1}" -le 1 ]; then
      if ! has_item "$svc"; then printf '✗缺钥匙串整块条目 %s\n' "$rel"; CHK_BAD=$((CHK_BAD + 1))
      else got="$(get_val "$svc")"; [ "${#got}" = "$(mf_get "$rel" payload_bytes)" ] || { printf '≠整块长度不符 %s\n' "$rel"; CHK_BAD=$((CHK_BAD + 1)); }; fi
    else
      i=1
      while [ "$i" -le "$parts_exp" ]; do
        nm="$(item_name "$svc" "$i" "$parts_exp")"
        has_item "$nm" || { printf '✗缺分片 %s#%s\n' "$rel" "$i"; CHK_BAD=$((CHK_BAD + 1)); }
        i=$((i + 1))
      done
    fi
  fi
  check_fields "$rel" "$policy" "$kov"
  local extra; extra="$(extra_field_names "$rel" "$policy" "$kov")"
  [ -n "$extra" ] && { printf '≠多余字段 %s：%s\n' "$rel" "$(printf '%s' "$extra" | tr '\n' ' ')"; CHK_BAD=$((CHK_BAD + 1)); }
}

cmd_list() {
  local line rel policy enc parts st nf i miss pfx
  while IFS= read -r line; do
    rel="$(line_rel "$line")"; policy="$(line_policy "$line")"
    enc="$(mf_get "$rel" encoding)"; parts="$(mf_get "$rel" parts)"; [ -n "$parts" ] || parts=1
    st="（清单无记录）"
    if [ -n "$enc" ]; then
      if [ "$parts" -le 1 ]; then
        if has_item "$(svc_of "$rel")"; then st="整块 1 片 ✓"; else st="整块缺 ✗"; fi
      else
        i=1; miss=0
        while [ "$i" -le "$parts" ]; do
          has_item "$(item_name "$(svc_of "$rel")" "$i" "$parts")" || miss=$((miss + 1))
          i=$((i + 1))
        done
        if [ "$miss" = 0 ]; then st="整块 $parts 片 ✓"; else st="整块 $parts 片，缺 $miss ✗"; fi
      fi
    fi
    nf="$(mf_field_names "$rel" | sed '/^$/d' | wc -l | tr -d ' ')"
    printf '%-46s %-8s %-16s 字段 %s 个' "$rel" "$policy" "$st" "$nf"
    [ "$nf" -gt 0 ] && printf '：%s' "$(mf_field_names "$rel" | tr '\n' ' ' | sed 's/ $//')"
    printf '\n'
  done < <(list_entries)
}

cmd_check() {
  local line n=0
  CHK_BAD=0
  if volume_mounted; then printf '密钥卷 %s 已挂载：逐项逐字段与钥匙串比对\n' "$VOL"
  else printf '密钥卷 %s 未挂载：只核对钥匙串侧完整性\n' "$VOL"; fi
  while IFS= read -r line; do
    check_one "$line"
    n=$((n + 1))
  done < <(list_entries)
  if [ "$CHK_BAD" = 0 ]; then printf '全部一致：%s 项（含字段级键值对）\n' "$n"; return 0
  else printf '发现 %s 处异常（共 %s 项）\n' "$CHK_BAD" "$n"; return 1; fi
}

cmd_sync() {
  volume_mounted || die "密钥卷未挂载：$VOL"
  local line rel policy kov n=0 bad=0
  PF_BAD=0
  while IFS= read -r line; do
    rel="$(line_rel "$line")"; policy="$(line_policy "$line")"; kov="$(line_key "$line")"
    printf '%s（策略 %s）\n' "$rel" "$policy"
    put_one "$rel"
    put_fields "$rel" "$policy" "$kov"
    prune_extra_fields "$rel" "$policy" "$kov"
    n=$((n + 1))
  done < <(list_entries)
  bad="$PF_BAD"
  printf '—— 完成：%s 项，失败 %s 个\n' "$n" "$bad"
  [ "$bad" = 0 ] || return 1
}

cmd_get() { # $1=rel $2=字段名 [--len]
  [ $# -ge 2 ] || die "get 需要：<相对路径> <字段名> [--len]"
  local rel="$1" name="$2" mode="${3:-}" enc parts i nm val="" pl=""
  enc="$(mf_field_get "$rel" "$name" encoding)"; parts="$(mf_field_get "$rel" "$name" parts)"
  [ -n "$enc" ] || die "状态清单里没有字段 $rel#${name}（先在清单里加一项再 sync）"
  [ -n "$parts" ] || parts=1
  i=1
  while [ "$i" -le "$parts" ]; do
    nm="$(svc_of "$rel")#$name"; [ "$parts" -gt 1 ] && nm="$nm#$i"
    has_item "$nm" || die "钥匙串里没有 $nm"
    val="$val$(get_val "$nm")"
    i=$((i + 1))
  done
  case "$enc" in
    literal) pl="$val" ;;
    base64) pl="$(printf '%s' "$val" | base64 -D 2>/dev/null)" ;;
    *) die "未知编码：$enc" ;;
  esac
  if [ "$mode" = "--len" ]; then printf '%s#%s：%s 字节 ｜ 编码 %s ｜ %s 片\n' "$rel" "$name" "${#pl}" "$enc" "$parts"
  else printf '%s' "$pl"; fi
}

cmd_restore() { # $1=相对路径 [$2=目标路径]
  local rel="$1" out="${2:--}" enc parts i nm payload="" f
  f="$VOL/$rel"
  enc="$(mf_get "$rel" encoding)"; parts="$(mf_get "$rel" parts)"; [ -n "$parts" ] || parts=1
  if [ -n "$enc" ] && ! has_item "$(svc_of "$rel")" && [ "$parts" -le 1 ] && [ ! -f "$f" ]; then
    die "状态清单里有 $rel 但钥匙串里没有对应条目"
  fi
  [ -n "$enc" ] || die "状态清单里没有 $rel 的记录"
  i=1
  while [ "$i" -le "$parts" ]; do
    nm="$(item_name "$(svc_of "$rel")" "$i" "$parts")"
    has_item "$nm" || die "钥匙串里没有 $nm"
    payload="$payload$(get_val "$nm")"
    i=$((i + 1))
  done
  case "$enc" in
    literal) if [ "$out" = "-" ]; then printf '%s' "$payload"; else printf '%s' "$payload" >"$out"; fi ;;
    base64)  if [ "$out" = "-" ]; then printf '%s' "$payload" | base64 -D
             else printf '%s' "$payload" | base64 -D >"$out"; fi ;;
    gzip64)  if [ "$out" = "-" ]; then printf '%s' "$payload" | base64 -D | gunzip -c
             else printf '%s' "$payload" | base64 -D | gunzip -c >"$out"; fi ;;
    *) die "未知编码：$enc" ;;
  esac
  if [ "$out" != "-" ] && [ -f "$out" ]; then
    chmod 600 "$out" 2>/dev/null
    local want; want="$(mf_get "$rel" bytes)"
    local got; got="$(byte_size "$out")"
    if [ -n "$want" ] && [ "$want" != "$got" ]; then
      printf '警告：还原的 %s 是 %s 字节，状态清单记的是 %s 字节\n' "$out" "$got" "$want" >&2
      return 1
    fi
  fi
}

usage() {
  sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

case "${1:-}" in
  list) shift; cmd_list "$@" ;;
  check) shift; cmd_check "$@" ;;
  sync) shift; cmd_sync "$@" ;;
  get) shift; cmd_get "$@" ;;
  paths) shift; list_entries | sed 's/[[:space:]]*|.*$//' | sed 's/[[:space:]]*$//' | grep -v '^$' ;;
  restore) shift; cmd_restore "$@" ;;
  *) usage 1 ;;
esac
