#!/bin/bash
# gateway-accounts.sh — data-monitor 网关账户管理（本地 CLI）
#
# 依据：先生 2026-09-27 令「网页增加账户功能，第一个账户：xsh｜cwky8888，作为 admin 账户，
#       不单独设置 admin。」账户层在 Worker `gateway`（KV binding ACCOUNTS），
#       本脚本是本地录入/运维通道；日常增删改也可在网页 /admin 里做（仅管理员）。
#
# 子命令：
#   add <用户名> [--admin] [--force-change]   新建账户（口令在终端读两遍、不回显）
#   new <用户名> [--admin] [--len N]         新建账户 + **自动生成随机口令**并双存（终端只打印读取路径，不回显）
#   reset <用户名> [--len N]                 重置为新的随机口令（强制首登改密 + 会话世代 +1）并双存
#   verify <用户名>                          真实登录探测（只报 HTTP 状态，不显示口令）
#   trylogin <用户名>                        用「你现场输入的口令」做真实登录探测（不回显、不进 argv/上下文；会报告长度与非 ASCII 字符数）
#   passwd <用户名> [--force-change]          改口令（会话世代 +1 ⇒ 该账户已发出的 cookie 立即失效）
#   list                                     列出账户（用户名/角色/状态/创建日，不含任何口令信息）
#   disable <用户名> | enable <用户名>        停用/启用（停用同时踢掉既有会话）
#   rm <用户名> [-f]                         删除账户（同时清理 ①卷内文件 ②钥匙串条目 ③双存清单条目）
#   selftest                                 自检（PBKDF2 记录往返 + 编码口径）
#
# 口令只去两处：
#   ① Worker KV：PBKDF2-SHA256(iter=100000, salt=16B, 32B 输出) 的 salt/hash（b64url），**不存明文**；
#   ② 先生「双存」铁律：明文进
#         · macOS 钥匙串（服务名 keys/web-accounts-<用户名>）
#         · /Volumes/keys/ecas/web-accounts-<用户名>.txt（600，加密卷内）
#       ⚠️ 明文只许放在**已挂载的 keys 卷**（/Volumes/keys）内；卷外一律禁止（先生 2026-09-27 令）
# 本脚本任何输出都不含口令值；口令不进 argv（经环境变量交给 python3）。
# 依赖：python3、npx wrangler。wrangler 需 npm_config_cache 指向可写目录（本机 ~/.npm 属主是 root）。
set -u

WORKER_DIR="${GATEWAY_WORKER_DIR:-$HOME/.files/dsh/ecas-gateway}"
SYNC_SH="${GATEWAY_SYNC_SH:-$HOME/.files/dsh/bin/cred-keys-sync.sh}"
KEYS_DIR="${CRED_KEYS_DIR:-/Volumes/keys/ecas}"   # 明文只许在卷内
BINDING="${GATEWAY_KV_BINDING:-ACCOUNTS}"
ITER=100000
MIN_PW=8
NPM_CACHE="${GATEWAY_NPM_CACHE:-/tmp/npm-cache}"
umask 077
GATEWAY_BASE="${GATEWAY_BASE:-https://gateway.data-monitor.workers.dev}"
CRED_KEYCHAIN="${GATEWAY_CRED_KEYCHAIN:-$HOME/.files/dsh/bin/cred-keychain.sh}"

die() { printf '错误：%s\n' "$*" >&2; exit 1; }
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }   # bash 3.2 没有 ${x,,}
usage() { sed -n '2,/^set -u/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

wr() { ( cd "$WORKER_DIR" && npm_config_cache="$NPM_CACHE" npx --yes wrangler@latest "$@" ); }

kv_put_file() {  # $1=key  $2=file(600，内容不含明文口令)
  wr kv key put "$1" --binding "$BINDING" --remote --path "$2" >/dev/null || die "KV 写入失败（key=$1）"
}
kv_get() { wr kv key get "$1" --binding "$BINDING" --remote 2>/dev/null; }
kv_del() { wr kv key delete "$1" --binding "$BINDING" --remote >/dev/null || die "KV 删除失败（key=$1）"; }
# 存在性判定必须解析 JSON：`wrangler kv key get` 对不存在的键会在输出里混入日志/报错文本
kv_exists() {   # $1=key
  local out; out="$(kv_get "$1")" || return 1
  GATEWAY_JSON="$out" python3 -c '
import json, os, sys
raw = os.environ.get("GATEWAY_JSON", "").strip()
if not raw: sys.exit(1)
try: d = json.loads(raw)
except Exception: sys.exit(1)
sys.exit(0 if isinstance(d, dict) and d.get("username") else 1)' 2>/dev/null
}
kv_keys() { wr kv key list --binding "$BINDING" --remote --prefix 'acct:' 2>/dev/null; }

read_pw_twice() {  # $1=用户名 ⇒ 结果放 PW
  local a b
  printf '请输入账户 %s 的口令（不回显）：' "$1" >&2; IFS= read -r -s a || die "未读到口令"; printf '\n' >&2
  printf '再输一遍：' >&2; IFS= read -r -s b || die "未读到口令"; printf '\n' >&2
  [ -n "$a" ] || die "口令不能为空"
  [ "$a" = "$b" ] || die "两次输入不一致"
  [ "${#a}" -ge "$MIN_PW" ] || die "口令至少 ${MIN_PW} 个字符"
  PW="$a"
}

# 生成账户记录 JSON（stdout）：口令经环境变量进入 python3，不进 argv
make_record() {  # $1=user $2=role $3=must_change $4=se
  GATEWAY_PW="$PW" GATEWAY_USER="$1" GATEWAY_ROLE="$2" GATEWAY_MUST="$3" GATEWAY_SE="$4" GATEWAY_ITER="$ITER" python3 - <<'PY'
import base64, hashlib, json, os, sys, datetime
def b64u(b): return base64.urlsafe_b64encode(b).decode().rstrip('=')
pw = os.environ['GATEWAY_PW'].encode()
it = int(os.environ['GATEWAY_ITER'])
salt = os.urandom(16)
h = hashlib.pbkdf2_hmac('sha256', pw, salt, it, 32)
sys.stdout.write(json.dumps({
    "username": os.environ['GATEWAY_USER'],
    "role": "admin" if os.environ['GATEWAY_ROLE'] == 'admin' else "user",
    "algo": "pbkdf2-sha256", "iter": it,
    "salt": b64u(salt), "hash": b64u(h),
    "created": datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    "must_change": os.environ['GATEWAY_MUST'] == '1',
    "disabled": False,
    "se": int(os.environ['GATEWAY_SE']),
}, ensure_ascii=False))
PY
}

# 取现记录的部分字段（避免把 hash 带进上下文/终端）
field_of() {  # $1=json  $2=字段名
  GATEWAY_JSON="$1" GATEWAY_FIELD="$2" python3 -c '
import json, os
d = json.loads(os.environ["GATEWAY_JSON"])
v = d.get(os.environ["GATEWAY_FIELD"])
print("" if v is None else v)' 2>/dev/null
}

bump_record() {  # $1=json  $2=要写回的字段=值（JSON 片段）
  GATEWAY_JSON="$1" GATEWAY_PATCH="$2" python3 -c '
import json, os
d = json.loads(os.environ["GATEWAY_JSON"]); d.update(json.loads(os.environ["GATEWAY_PATCH"]))
print(json.dumps(d, ensure_ascii=False))'
}

# 双存明文口令：卷内 ecas/ 文件（600）+ 钥匙串（经 cred-keys-sync.sh put）
store_plain() {  # $1=用户名（$PW 为口令）
  [ -d "$KEYS_DIR" ] || die "明文卷未挂载：$KEYS_DIR（keys 卷 = /Volumes/keys，挂载后再试）"
  local f="$KEYS_DIR/web-accounts-$1.txt"
  printf '%s' "$PW" > "$f"
  chmod 600 "$f"
  bash "$SYNC_SH" put "$f" >/dev/null || die "写钥匙串失败：$f"
  printf '已双存：%s（600）+ 钥匙串服务名 keys/web-accounts-%s.txt\n' "$f" "$1"
}
purge_plain() {  # $1=用户名：删卷内文件 + 钥匙串条目 + 双存清单条目
  local svc="keys/web-accounts-$1.txt"
  if [ -x "$SYNC_SH" ]; then bash "$SYNC_SH" del "$svc" >/dev/null 2>&1 || true; fi
  rm -f "$KEYS_DIR/web-accounts-$1.txt"
  /usr/bin/security delete-generic-password -s "$svc" >/dev/null 2>&1 || true
}

require_user_name() {
  printf '%s' "$1" | grep -Eq '^[a-z0-9][a-z0-9._-]{1,31}$' || die "用户名不合法：2–32 位小写字母/数字/._-，且须以字母或数字开头"
}

cmd_add() {
  [ $# -ge 1 ] || die "add 需要用户名"
  local u; u="$(lower "$1")"; shift
  local role=user must=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --admin) role=admin ;;
      --force-change) must=1 ;;
      *) die "未知参数：$1" ;;
    esac
    shift
  done
  require_user_name "$u"
  kv_exists "acct:$u" && die "账户 $u 已存在"
  read_pw_twice "$u"
  local rec f
  rec="$(make_record "$u" "$role" "$must" 1)" || die "生成记录失败"
  f="$(mktemp)"; printf '%s' "$rec" > "$f"; chmod 600 "$f"
  kv_put_file "acct:$u" "$f"; rm -f "$f"
  printf '已创建账户 %s（角色 %s%s）\n' "$u" "$role" "$([ "$must" = 1 ] && printf '，首次登录须改密' || true)"
  store_plain "$u"
}

cmd_passwd() {
  [ $# -ge 1 ] || die "passwd 需要用户名"
  local u; u="$(lower "$1")"; shift
  local must=0
  while [ $# -gt 0 ]; do
    case "$1" in --force-change) must=1 ;; *) die "未知参数：$1" ;; esac
    shift
  done
  kv_exists "acct:$u" || die "账户 $u 不存在"
  local cur; cur="$(kv_get "acct:$u")"
  read_pw_twice "$u"
  local se; se="$(field_of "$cur" se)"; se=$(( ${se:-0} + 1 ))
  local role; role="$(field_of "$cur" role)"
  local rec f
  rec="$(make_record "$u" "$role" "$must" "$se")" || die "生成记录失败"
  f="$(mktemp)"; printf '%s' "$rec" > "$f"; chmod 600 "$f"
  kv_put_file "acct:$u" "$f"; rm -f "$f"
  printf '已更新 %s 的口令（会话世代 → %s，旧 cookie 全部失效）\n' "$u" "$se"
  store_plain "$u"
}

cmd_list() {
  local keys; keys="$(kv_keys)"
  [ -n "$keys" ] || { printf '（KV 里还没有账户）\n'; return 0; }
  GATEWAY_KEYS="$keys" python3 -c '
import json, os
for k in json.loads(os.environ["GATEWAY_KEYS"]):
    print(k.get("name",""))' | grep '^acct:' | while IFS= read -r k; do
      local u="${k#acct:}" j
      j="$(kv_get "$k")"
      GATEWAY_JSON="$j" GATEWAY_USER="$u" python3 -c '
import json, os
try: d = json.loads(os.environ["GATEWAY_JSON"])
except Exception: d = {}
st = "已停用" if d.get("disabled") else ("待改密" if d.get("must_change") else "正常")
print(f"""{os.environ["GATEWAY_USER"]:<16} {(d.get("role") or "?"):<7} {st:<6} {(d.get("created") or "")[:10]}""")'
    done
}

cmd_toggle() {  # $1=用户名 $2=disable|enable
  local u; u="$(lower "${1:-}")"
  kv_exists "acct:$u" || die "账户 $u 不存在"
  local j; j="$(kv_get "acct:$u")"
  local patch se
  if [ "$2" = disable ]; then
    se="$(field_of "$j" se)"; se=$(( ${se:-0} + 1 ))
    patch="{\"disabled\":true,\"se\":$se}"
  else
    patch='{"disabled":false}'
  fi
  local rec f; rec="$(bump_record "$j" "$patch")"
  f="$(mktemp)"; printf '%s' "$rec" > "$f"; chmod 600 "$f"
  kv_put_file "acct:$u" "$f"; rm -f "$f"
  printf '已%s账户 %s\n' "$([ "$2" = disable ] && printf '停用' || printf '启用')" "$u"
}

cmd_rm() {
  [ $# -ge 1 ] || die "rm 需要用户名"
  local u; u="$(lower "$1")"; shift
  local force=0
  [ "${1:-}" = "-f" ] && force=1
  kv_exists "acct:$u" || die "账户 $u 不存在"
  if [ "$force" != 1 ]; then
    printf '确认删除账户 %s（含 keys/ 备份与钥匙串条目）？[y/N] ' "$u" >&2
    local a; IFS= read -r a || die "未读到确认"
    [ "$a" = y ] || [ "$a" = Y ] || die "已取消"
  fi
  kv_del "acct:$u"
  purge_plain "$u"
  printf '已删除账户 %s 及其存的明文口令\n' "$u"
}

# 生成随机口令（去掉易混字符 I l O 0 1），指数级熵源：/dev/urandom
gen_pw() {  # $1=长度（默认 18）
  local n="${1:-18}"
  LC_ALL=C tr -dc 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789' < /dev/urandom | head -c "$n"
}

cmd_new() {   # 新建账户 + 随机口令 + 双存（口令只落 keys/ 与钥匙串，终端不显示）
  [ $# -ge 1 ] || die "new 需要用户名"
  local u; u="$(lower "$1")"; shift
  local role=user must=1 len=18
  while [ $# -gt 0 ]; do
    case "$1" in
      --admin) role=admin ;;
      --force-change) must=1 ;;
      --no-force-change) must=0 ;;
      --len) shift; [ -n "${1:-}" ] || die "--len 需要数字"; len="$1" ;;
      --len=*) len="${1#--len=}" ;;
      *) die "未知参数：$1" ;;
    esac
    shift
  done
  require_user_name "$u"
  kv_exists "acct:$u" && die "账户 $u 已存在（改口令用 passwd，重置用 reset）"
  PW="$(gen_pw "$len")"
  [ -n "$PW" ] || die "随机口令生成失败"
  local rec f
  rec="$(make_record "$u" "$role" "$must" 1)" || die "生成记录失败"
  f="$(mktemp)"; printf '%s' "$rec" > "$f"; chmod 600 "$f"
  kv_put_file "acct:$u" "$f"; rm -f "$f"
  printf '已创建账户 %s（角色 %s%s，随机口令 %s 位）\n' "$u" "$role" \
    "$([ "$must" = 1 ] && printf '，首次登录须改密' || true)" "${#PW}"
  store_plain "$u"
  printf '看口令（你自己看，别粘进聊天）：cat %s/web-accounts-%s.txt\n' "$KEYS_DIR" "$u"
  unset PW
}

cmd_reset() {  # 重置为新的随机口令（强制首登改密 + 会话世代 +1）
  [ $# -ge 1 ] || die "reset 需要用户名"
  local u; u="$(lower "$1")"; shift
  local len=18
  while [ $# -gt 0 ]; do
    case "$1" in
      --len) shift; [ -n "${1:-}" ] || die "--len 需要数字"; len="$1" ;;
      --len=*) len="${1#--len=}" ;;
      *) die "未知参数：$1" ;;
    esac
    shift
  done
  kv_exists "acct:$u" || die "账户 $u 不存在"
  local cur se role
  cur="$(kv_get "acct:$u")"
  se="$(field_of "$cur" se)"; se=$(( ${se:-0} + 1 ))
  role="$(field_of "$cur" role)"
  PW="$(gen_pw "$len")"
  [ -n "$PW" ] || die "随机口令生成失败"
  local rec f
  rec="$(make_record "$u" "$role" 1 "$se")" || die "生成记录失败"
  f="$(mktemp)"; printf '%s' "$rec" > "$f"; chmod 600 "$f"
  kv_put_file "acct:$u" "$f"; rm -f "$f"
  printf '已重置 %s 的口令（随机 %s 位，首次登录须改密；会话世代 → %s，旧 cookie 全部失效）\n' "$u" "${#PW}" "$se"
  store_plain "$u"
  printf '看口令（你自己看）：cat %s/web-accounts-%s.txt\n' "$KEYS_DIR" "$u"
  unset PW
}

cmd_verify() {  # 真实登录探测：值经 CRED_VALUE 环境变量、输出被遮蔽，只报 HTTP 状态
  local u; u="$(lower "${1:-}")"
  [ -n "$u" ] || die "verify 需要用户名"
  kv_exists "acct:$u" || die "账户 $u 不存在"
  local svc="keys/web-accounts-$u.txt"
  bash "$CRED_KEYCHAIN" has "$svc" >/dev/null 2>&1 || die "钥匙串里没有 $svc（先 reset $u 重建双存）"
  printf '真实登录探测：%s 账户 %s\n' "$GATEWAY_BASE" "$u"
  GATEWAY_USER="$u" GATEWAY_BASE="$GATEWAY_BASE" bash "$CRED_KEYCHAIN" run "$svc" -- bash -c '
    out="$(curl -s -o /dev/null -w "%{http_code} %{redirect_url}" -X POST "$GATEWAY_BASE/login" \
      -H "Content-Type: application/x-www-form-urlencoded" -H "Origin: $GATEWAY_BASE" \
      --data-urlencode "username=$GATEWAY_USER" --data-urlencode "password=$CRED_VALUE")"
    code="${out%% *}"; loc="${out#* }"
    case "$code" in
      302) printf "  ✓ 登录成功（302 → %s）\n" "$loc" ;;
      401) printf "  ✗ 口令不匹配（401）—— 双存里的口令与该账户的哈希不一致，用 reset 重建\n" ;;
      429) printf "  ! 触发登录限速（429），等 15 分钟再试\n" ;;
      *)   printf "  ? 意外响应：%s\n" "$out" ;;
    esac'
}

cmd_trylogin() {  # 用现场输入的口令做真实登录：口令只经环境变量给子进程，不回显、不进 argv/上下文
  local u; u="$(lower "${1:-}")"
  [ -n "$u" ] || die "trylogin 需要用户名"
  kv_exists "acct:$u" || die "账户 $u 不存在"
  local pw pw2
  printf '请输入 %s 的口令（输入时不回显）：' "$u" >&2
  read -r -s pw; printf '\n' >&2
  printf '再输一遍确认：' >&2
  read -r -s pw2; printf '\n' >&2
  [ -n "$pw" ] || die "口令为空"
  [ "$pw" = "$pw2" ] || die "两次输入不一致（输入法/大小写/空格）"
  local nonascii
  nonascii="$(printf '%s' "$pw" | LC_ALL=C tr -d '\000-\177' | wc -c | tr -d ' ')"
  printf '本次输入：%s 字符，其中非 ASCII %s 个%s\n' "${#pw}" "$nonascii" \
    "$([ "$nonascii" != 0 ] && printf ' ⚠️ 含全角/非 ASCII 字符（中文输入法没关？）' || true)"
  GATEWAY_USER="$u" GATEWAY_PW="$pw" GATEWAY_BASE="$GATEWAY_BASE" bash -c '
    out="$(curl -s -o /dev/null -w "%{http_code} %{redirect_url}" -X POST "$GATEWAY_BASE/login" \
      -H "Content-Type: application/x-www-form-urlencoded" -H "Origin: $GATEWAY_BASE" \
      --data-urlencode "username=$GATEWAY_USER" --data-urlencode "password=$GATEWAY_PW")"
    code="${out%% *}"; loc="${out#* }"
    case "$code" in
      302) printf "  ✓ 这次输入能被接受（302 → %s）⇒ 口令本身没问题，浏览器那边八成是自动填充/缓存\n" "$loc" ;;
      401) printf "  ✗ 这次输入被拒（401）⇒ 与账户里存的不一致（多为输入法全角、空格、多/少字符）\n" ;;
      429) printf "  ! 触发登录限速（429），等 15 分钟再试\n" ;;
      *)   printf "  ? 意外响应：%s\n" "$out" ;;
    esac'
  unset pw pw2
}

cmd_selftest() {
  local ok=0 fail=0
  check() { if [ "$2" = "$3" ]; then printf '  ✓ %s\n' "$1"; ok=$((ok+1)); else printf '  ✗ %s（期望 %s，得到 %s）\n' "$1" "$3" "$2"; fail=$((fail+1)); fi; }
  printf '自检 gateway-accounts.sh\n'
  # 1) PBKDF2 记录口径：同 salt + 同口令 ⇒ 同 hash；不同口令 ⇒ 不同 hash；长度为 43（b64url of 32B）
  local rec salt h1 h2
  PW='correct horse battery staple' rec="$(make_record zz-selftest user 1 1)"
  salt="$(field_of "$rec" salt)"; h1="$(field_of "$rec" hash)"
  check "salt 长度 22（16B 的 b64url）" "${#salt}" 22
  check "hash 长度 43（32B 的 b64url）" "${#h1}" 43
  h2="$(GATEWAY_SALT="$salt" GATEWAY_ITER="$ITER" GATEWAY_PW='correct horse battery staple' python3 -c '
import base64,hashlib,os
def ub(s): return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
h = hashlib.pbkdf2_hmac("sha256", os.environ["GATEWAY_PW"].encode(), ub(os.environ["GATEWAY_SALT"]), int(os.environ["GATEWAY_ITER"]), 32)
print(base64.urlsafe_b64encode(h).decode().rstrip("="))')"
  check "同口令同 salt 可复算" "$h2" "$h1"
  local h3
  h3="$(GATEWAY_SALT="$salt" GATEWAY_ITER="$ITER" GATEWAY_PW='wrong password' python3 -c '
import base64,hashlib,os
def ub(s): return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
h = hashlib.pbkdf2_hmac("sha256", os.environ["GATEWAY_PW"].encode(), ub(os.environ["GATEWAY_SALT"]), int(os.environ["GATEWAY_ITER"]), 32)
print(base64.urlsafe_b64encode(h).decode().rstrip("="))')"
  if [ "$h3" != "$h1" ]; then check "错口令不可通过" ok ok; else check "错口令不可通过" bad ok; fi
  # 2) 记录里不含明文
  case "$rec" in *'correct horse'*) check "记录不含明文口令" leaked clean ;; *) check "记录不含明文口令" clean clean ;; esac
  # 3) 字段改名不影响取值
  check "patch 追加 must_change" "$(field_of "$(bump_record "$rec" '{"must_change":false}')" must_change)" False
  printf '结果：通过 %s 项，失败 %s 项\n' "$ok" "$fail"
  [ "$fail" = 0 ]
}

# 忽略以 # 开头的参数：把用法示例连同行尾注释一起粘贴时，注释会被 shell 当成参数传进来
_keep=(); for _a in "$@"; do case "$_a" in \#*) ;; *) _keep+=("$_a") ;; esac; done; set -- "${_keep[@]}"

[ $# -ge 1 ] || { usage; exit 1; }
cmd="$1"; shift
case "$cmd" in
  add)      cmd_add "$@" ;;
  new)      cmd_new "$@" ;;
  reset)    cmd_reset "$@" ;;
  verify)   cmd_verify "$@" ;;
  trylogin) cmd_trylogin "$@" ;;
  passwd)   cmd_passwd "$@" ;;
  list)     cmd_list "$@" ;;
  disable)  cmd_toggle "${1:-}" disable ;;
  enable)   cmd_toggle "${1:-}" enable ;;
  rm)       cmd_rm "$@" ;;
  selftest) cmd_selftest ;;
  help|-h|--help) usage ;;
  *) die "未知子命令：$cmd（用 --help 看用法）" ;;
esac
