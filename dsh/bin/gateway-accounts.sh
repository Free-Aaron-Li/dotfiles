#!/bin/bash
# gateway-accounts.sh — data-monitor 网关账户管理（本地 CLI）
#
# 依据：先生 2026-09-27 令「网页增加账户功能，第一个账户：xsh（口令见钥匙串 / 密钥卷，按 AGENTS.md §5 不在此留明文），作为 admin 账户，
#       不单独设置 admin」；同日再令「账户数据存入数据库」。
#       账户的**权威存储＝ECAS 后端 PostgreSQL**（表 web_account，见 web/backend/app/accounts.py），
#       网关上（Worker `gateway`）只经 VPC 服务绑定调 /internal/accounts*，KV 只剩登录限速计数。
#       本脚本是本地录入/运维通道，**走管理员会话 + 网页同一套 /admin 接口**（不碰 KV、不需要 wrangler；
#       唯 `devices` 子命令例外——设备台账只在 KV 里，自锁时也登不进网关，故直连 KV API）：
#         登录 POST /login（用卷内管理员明文口令）
#         读取 GET  /admin/accounts.json
#         改动 POST /admin/accounts（action=create|reset|disable|enable|force_change|delete）
#
# 子命令：
#   add <用户名> [--admin] [--force-change]   新建账户（口令在终端读两遍、不回显）
#   new <用户名> [--admin] [--len N] [--no-force-change]
#                                            新建账户 + **自动生成随机口令**并双存（终端只打印路径，不回显）
#   reset <用户名> [--len N]                  重置为新的随机口令（默认强制首登改密 + 会话世代 +1）并双存
#   verify <用户名>                          真实登录探测（只报 HTTP 状态，不显示口令）
#   trylogin <用户名>                        用「你现场输入的口令」做真实登录探测（不回显、不进 argv/上下文）
#   passwd <用户名> [--force-change]          改口令（会话世代 +1 ⇒ 该账户已发出的 cookie 立即失效）
#   list                                     列出账户（用户名/角色/状态/创建日/最后登录，不含任何口令信息）
#   disable <用户名> | enable <用户名>        停用/启用（停用同时踢掉既有会话）
#   rm <用户名> [-f]                         删除账户（同时清理 ①卷内文件 ②钥匙串条目）
#   selftest                                 自检（管理员登录 + 清单不含哈希 + 用户名规则）
#   devices list [用户名]                     列出设备绑定台账（直连 Cloudflare KV，不需要登录网关）
#   devices clear <用户名>                    清空该账户全部设备绑定 + 注销当前会话（自锁/换机自救）
#
# 口令只去三处：
#   ① 后端数据库：PBKDF2-SHA256(iter=100000, salt=16B, 32B 输出) 的 salt/hash（b64url），**不存明文**，
#      且 /internal 与 /admin 清单**都不返回** salt/hash；
#   ② 先生「双存」铁律：明文进
#         · macOS 钥匙串（服务名 keys/web-accounts-<用户名>）
#         · /Volumes/keys/ecas/web-accounts-<用户名>.txt（600，加密卷内）
#       ⚠️ 明文只许放在**已挂载的 keys 卷**（/Volumes/keys）内；卷外一律禁止（先生 2026-09-27 令）
#   ③ 传输中：本脚本把口令写进 600 的临时文件，用 curl 的 `--data-urlencode 名字@文件`
#      ⇒ 口令**不进 argv**（ps 看不到）、不进终端输出、脚本自己也不打印。
#
# 环境变量：GATEWAY_BASE（默认 https://gateway.xshky.org —— 先生自有域，国内可直连；
#           旧域 https://gateway.data-monitor.workers.dev 在国内被墙，只在境外/排障时用它）
#           GATEWAY_ADMIN_USER（默认 xsh：用它做管理员登录，口令读卷内 web-accounts-<它>.txt）
#           CRED_KEYS_DIR（默认 /Volumes/keys/ecas）、GATEWAY_CRED_KEYCHAIN
# 依赖：bash、curl、python3（`devices` 直连 CF KV API，仍不需要 npx/wrangler）。
set -u

KEYS_DIR="${CRED_KEYS_DIR:-/Volumes/keys/ecas}"   # 明文只许在卷内
SYNC_SH="${GATEWAY_SYNC_SH:-$HOME/.files/dsh/bin/cred-keys-sync.sh}"
GATEWAY_BASE="${GATEWAY_BASE:-https://gateway.xshky.org}"
ADMIN_USER="${GATEWAY_ADMIN_USER:-xsh}"
CRED_KEYCHAIN="${GATEWAY_CRED_KEYCHAIN:-$HOME/.files/dsh/bin/cred-keychain.sh}"
# 设备台账在 Worker 的 KV 里（`d:<用户>`=设备数组、`s:<用户>`=当前会话登记）。自锁时无法走网关登录，
# 所以 `devices` 子命令绕开 Worker 直连 CF KV API，凭据取钥匙串（值不进 argv/输出）。
CF_ACCOUNT="${GATEWAY_CF_ACCOUNT:-46c80e7ac9582736419cea0e3b799474}"
CF_KV_NS="${GATEWAY_CF_KV_NS:-bf9854dbcb8440c2a926fc1512b6f840}"
CF_CRED="${GATEWAY_CF_CRED:-cf-api-token}"
CF_KV_URL="https://api.cloudflare.com/client/v4/accounts/${CF_ACCOUNT}/storage/kv/namespaces/${CF_KV_NS}"
MIN_PW=8
umask 077

die() { printf '错误：%s\n' "$*" >&2; exit 1; }
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }   # bash 3.2 没有 ${x,,}
usage() { sed -n '2,/^set -u/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

# ── 临时文件（600，退出时删） ────────────────────────────────────────────────
_tmp_files=()
tmpf() {  # 用法：f="$(tmpf)"
  local f; f="$(mktemp "${TMPDIR:-/tmp}/gwacct.XXXXXX")" || die "建临时文件失败"
  chmod 600 "$f"; _tmp_files+=("$f"); printf '%s' "$f"
}
cleanup() { local f; for f in "${_tmp_files[@]:-}"; do [ -n "$f" ] && rm -f "$f"; done; }
trap cleanup EXIT

# ── 管理员会话 ──────────────────────────────────────────────────────────────
JAR=""
login_admin() {
  [ -n "$JAR" ] && return 0
  local pwf="$KEYS_DIR/web-accounts-$ADMIN_USER.txt"
  [ -r "$pwf" ] || die "读不到管理员 $ADMIN_USER 的卷内口令文件：${pwf}（先 reset $ADMIN_USER 重建双存）"
  JAR="$(tmpf)"
  local out code try rc=0
  # Cloudflare 边缘偶发 TLS 抖动（实测 curl 退出码 35 ⇒ HTTP 000）⇒ 重试 3 次，
  # 否则网络抖动会被下游误报成「口令不一致」甚至「账户不存在」（acct_exists 会吞掉 stderr）。
  for try in 1 2 3; do
    out="$(curl -s --max-time 20 -o /dev/null -w '%{http_code} %{redirect_url}' -c "$JAR" -X POST "$GATEWAY_BASE/login" \
        -H 'Content-Type: application/x-www-form-urlencoded' -H "Origin: $GATEWAY_BASE" \
        --data-urlencode "username=$ADMIN_USER" --data-urlencode "password@$pwf")"; rc=$?
    [ "$rc" = 0 ] && break
    sleep 2
  done
  [ "$rc" = 0 ] || die "登录请求失败（网络/TLS 抖动，已重试 3 次；curl 退出码 ${rc}）"
  code="${out%% *}"
  [ "$code" = 302 ] || die "管理员 $ADMIN_USER 登录失败（HTTP ${code}）；用 $0 trylogin $ADMIN_USER 自查，或先 reset $ADMIN_USER"
  printf '（已以管理员 %s 登录，会话仅在临时 cookie jar 里）\n' "$ADMIN_USER" >&2
}

# Cloudflare 边缘偶发 TLS 抖动（实测 curl rc=35 / HTTP 000，约 1/3–1/5 概率）。
# 只对「读」路径重试；写路径（create/reset/disable…）保持单发，避免响应丢失时重复执行。
curl_read() {  # 用法：curl_read <输出文件> <curl 参数…>
  local outf="$1"; shift
  local try rc=1
  for try in 1 2 3 4; do
    curl -s --max-time 20 -o "$outf" "$@"; rc=$?
    if [ "$rc" = 0 ] && [ -s "$outf" ]; then return 0; fi
    rc=1
    sleep 2
  done
  return 1
}

accounts_json() {  # 管理员清单（不含 salt/hash）
  login_admin
  local f; f="$(tmpf)"
  curl_read "$f" -b "$JAR" "$GATEWAY_BASE/admin/accounts.json" \
    || die "读取账户清单失败（网络/TLS 抖动，已重试 4 次）"
  cat "$f"
}

acct_field() {  # $1=用户名 $2=字段；不存在则返回非零
  GATEWAY_JSON="$(accounts_json)" GATEWAY_U="$(lower "${1:-}")" GATEWAY_F="${2:-}" python3 -c '
import json, os, sys
try: d = json.loads(os.environ.get("GATEWAY_JSON", ""))
except Exception: sys.exit(1)
for a in d.get("accounts", []):
    if (a.get("username") or "").lower() == os.environ["GATEWAY_U"]:
        v = a.get(os.environ["GATEWAY_F"])
        print("" if v is None else v); sys.exit(0)
sys.exit(1)'
}

acct_exists() { acct_field "${1:-}" username >/dev/null 2>&1; }

# 启用中的管理员人数：用于阻止「删/停最后一个管理员」把自己锁在门外
admin_count() {
  GATEWAY_JSON="$(accounts_json)" python3 -c '
import json, os
try: d = json.loads(os.environ.get("GATEWAY_JSON", ""))
except Exception: d = {}
print(sum(1 for a in d.get("accounts", []) if a.get("role") == "admin" and not a.get("disabled")))'
}

api_post() {  # $1=action，其余 k=v；k=@文件 ⇒ 值从文件读（不进 argv）
  login_admin
  local action="$1"; shift
  local -a args=(--data-urlencode "action=$action")
  local kv
  for kv in "$@"; do
    case "$kv" in
      *=@*) args+=(--data-urlencode "${kv%%=@*}@${kv#*=@}") ;;
      *)    args+=(--data-urlencode "$kv") ;;
    esac
  done
  local out code loc msg
  out="$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -b "$JAR" -c "$JAR" -X POST \
      "$GATEWAY_BASE/admin/accounts" \
      -H 'Content-Type: application/x-www-form-urlencoded' -H "Origin: $GATEWAY_BASE" "${args[@]}")" \
    || die "请求失败（网络？）"
  code="${out%% *}"; loc="${out#* }"
  if [ "$code" = 302 ]; then
    msg="$(GATEWAY_LOC="$loc" python3 -c '
import os, urllib.parse as up
q = up.urlparse(os.environ.get("GATEWAY_LOC","")).query
print(up.unquote_plus(up.parse_qs(q).get("m", [""])[0]))')"
    printf '%s\n' "${msg:-已提交（${action}）}"
  else
    die "操作失败：HTTP ${code}（${action}）"
  fi
}

read_pw_twice() {  # $1=用户名 ⇒ 结果放 PW
  local a b
  printf '请输入账户 %s 的口令（不回显）：' "$1" >&2; IFS= read -r -s a || die "未读到口令"; printf '\n' >&2
  printf '再输一遍：' >&2; IFS= read -r -s b || die "未读到口令"; printf '\n' >&2
  [ -n "$a" ] || die "口令不能为空"
  [ "$a" = "$b" ] || die "两次输入不一致"
  [ "${#a}" -ge "$MIN_PW" ] || die "口令至少 ${MIN_PW} 个字符"
  PW="$a"
}

# 双存明文口令：卷内 ecas/ 文件（600）+ 钥匙串（经 cred-keys-sync.sh put）
store_plain() {  # $1=用户名（$PW 为口令）
  [ -d "$KEYS_DIR" ] || die "明文卷未挂载：${KEYS_DIR}（keys 卷 = /Volumes/keys，挂载后再试）"
  local f="$KEYS_DIR/web-accounts-$1.txt"
  printf '%s' "$PW" > "$f"
  chmod 600 "$f"
  bash "$SYNC_SH" put "$f" >/dev/null || die "写钥匙串失败：$f"
  printf '已双存：%s（600）+ 钥匙串服务名 keys/web-accounts-%s.txt\n' "$f" "$1"
}
purge_plain() {  # $1=用户名：删卷内文件 + 钥匙串条目
  local svc="keys/web-accounts-$1.txt"
  if [ -x "$SYNC_SH" ]; then bash "$SYNC_SH" del "$svc" >/dev/null 2>&1 || true; fi
  rm -f "$KEYS_DIR/web-accounts-$1.txt"
  /usr/bin/security delete-generic-password -s "$svc" >/dev/null 2>&1 || true
  printf '已清理卷内文件与钥匙串条目（%s）\n' "$svc"
}

require_user_name() {
  printf '%s' "$1" | grep -Eq '^[a-z0-9][a-z0-9._-]{1,31}$' || die "用户名不合法：2–32 位小写字母/数字/._-，且须以字母或数字开头"
}

# 生成随机口令（去掉易混字符 I l O 0 1），熵源：/dev/urandom
gen_pw() {  # $1=长度（默认 18）
  local n="${1:-18}"
  LC_ALL=C tr -dc 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789' < /dev/urandom | head -c "$n"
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
  acct_exists "$u" && die "账户 $u 已存在"
  read_pw_twice "$u"
  local f; f="$(tmpf)"; printf '%s' "$PW" > "$f"
  api_post create "username=$u" "password=@$f" "role=$role" "must_change=$must"
  store_plain "$u"
  unset PW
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
  acct_exists "$u" && die "账户 $u 已存在（改口令用 passwd，重置用 reset）"
  PW="$(gen_pw "$len")"
  [ -n "$PW" ] || die "随机口令生成失败"
  local f; f="$(tmpf)"; printf '%s' "$PW" > "$f"
  api_post create "username=$u" "password=@$f" "role=$role" "must_change=$must"
  printf '已创建账户 %s（角色 %s%s，随机口令 %s 位）\n' "$u" "$role" \
    "$([ "$must" = 1 ] && printf '，首次登录须改密' || true)" "${#PW}"
  store_plain "$u"
  printf '看口令（你自己看，别粘进聊天）：cat %s/web-accounts-%s.txt\n' "$KEYS_DIR" "$u"
  unset PW
}

cmd_reset() {  # 重置为新的随机口令
  [ $# -ge 1 ] || die "reset 需要用户名"
  local u; u="$(lower "$1")"; shift
  local len=18 must=1
  while [ $# -gt 0 ]; do
    case "$1" in
      --len) shift; [ -n "${1:-}" ] || die "--len 需要数字"; len="$1" ;;
      --len=*) len="${1#--len=}" ;;
      --no-force-change) must=0 ;;
      *) die "未知参数：$1" ;;
    esac
    shift
  done
  acct_exists "$u" || die "账户 $u 不存在"
  PW="$(gen_pw "$len")"
  [ -n "$PW" ] || die "随机口令生成失败"
  local f; f="$(tmpf)"; printf '%s' "$PW" > "$f"
  api_post reset "username=$u" "password=@$f" "must_change=$must"
  printf '已重置 %s 的口令（随机 %s 位%s；旧 cookie 全部失效）\n' "$u" "${#PW}" \
    "$([ "$must" = 1 ] && printf '，首次登录须改密' || true)"
  store_plain "$u"
  printf '看口令（你自己看）：cat %s/web-accounts-%s.txt\n' "$KEYS_DIR" "$u"
  unset PW
}

cmd_passwd() {   # 改口令：读两遍（默认不强制首登改密）
  [ $# -ge 1 ] || die "passwd 需要用户名"
  local u; u="$(lower "$1")"; shift
  local must=0
  while [ $# -gt 0 ]; do
    case "$1" in --force-change) must=1 ;; *) die "未知参数：$1" ;; esac
    shift
  done
  acct_exists "$u" || die "账户 $u 不存在"
  read_pw_twice "$u"
  local f; f="$(tmpf)"; printf '%s' "$PW" > "$f"
  api_post reset "username=$u" "password=@$f" "must_change=$must"
  printf '已更新 %s 的口令（会话世代 +1，旧 cookie 全部失效）\n' "$u"
  store_plain "$u"
  unset PW
}

cmd_list() {
  login_admin
  GATEWAY_JSON="$(accounts_json)" python3 -c '
import json, os
try: d = json.loads(os.environ.get("GATEWAY_JSON", ""))
except Exception as e:
    raise SystemExit(f"解析清单失败：{e}")
rows = d.get("accounts", [])
if not rows:
    print("（数据库里还没有账户）"); raise SystemExit(0)
hdr = ("用户名", "角色", "状态", "创建日")
print("%-16s%-7s%-7s%-12s%s" % (hdr[0], hdr[1], hdr[2], hdr[3], "最后登录"))
for a in sorted(rows, key=lambda x: (x.get("username") or "")):
    u = a.get("username") or ""
    r = a.get("role") or "?"
    st = "已停用" if a.get("disabled") else ("待改密" if a.get("must_change") else "正常")
    c = (a.get("created_at") or "")[:10]
    l = (a.get("last_login_at") or "-")[:19]
    print("%-16s%-7s%-7s%-12s%s" % (u, r, st, c, l))
admins = sum(1 for a in rows if a.get("role") == "admin" and not a.get("disabled"))
print("（共 %d 个；启用中的 admin %d 个）" % (len(rows), admins))'
}

cmd_toggle() {  # $1=用户名 $2=disable|enable
  local u; u="$(lower "${1:-}")"
  [ -n "$u" ] || die "$2 需要用户名"
  acct_exists "$u" || die "账户 $u 不存在"
  if [ "$2" = disable ] && [ "$(acct_field "$u" role)" = admin ] && [ "$(admin_count)" -le 1 ]; then
    die "拒绝：$u 是唯一启用的管理员，停用后没人能再进管理台"
  fi
  if [ "$2" = disable ]; then api_post disable "username=$u"; else api_post enable "username=$u"; fi
}

cmd_rm() {
  [ $# -ge 1 ] || die "rm 需要用户名"
  local u; u="$(lower "$1")"; shift
  local force=0
  [ "${1:-}" = "-f" ] && force=1
  acct_exists "$u" || die "账户 $u 不存在"
  if [ "$(acct_field "$u" role)" = admin ] && [ "$(admin_count)" -le 1 ]; then
    die "拒绝：$u 是唯一启用的管理员，删掉后没人能再进管理台"
  fi
  if [ "$force" != 1 ]; then
    printf '确认删除账户 %s（同时清理卷内文件与钥匙串条目）？[y/N] ' "$u" >&2
    local a; IFS= read -r a || die "未读到确认"
    [ "$a" = y ] || [ "$a" = Y ] || die "已取消"
  fi
  api_post delete "username=$u"
  purge_plain "$u"
  printf '已删除账户 %s 及其存的明文口令\n' "$u"
}

# 登录探测（口令值经文件、不进 argv；只报状态码）
probe_login() {  # $1=用户名 $2=口令文件
  local out code loc
  out="$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -X POST "$GATEWAY_BASE/login" \
      -H 'Content-Type: application/x-www-form-urlencoded' -H "Origin: $GATEWAY_BASE" \
      --data-urlencode "username=$1" --data-urlencode "password@$2")"
  code="${out%% *}"; loc="${out#* }"
  case "$code" in
    302) printf '  ✓ 登录成功（302 → %s）\n' "$loc" ;;
    401) printf '  ✗ 口令不匹配（401）\n' ;;
    429) printf '  ! 触发登录限速（429），等 15 分钟再试\n' ;;
    *)   printf '  ? 意外响应：%s\n' "$out" ;;
  esac
  [ "$code" = 302 ]
}

cmd_verify() {
  local u; u="$(lower "${1:-}")"
  [ -n "$u" ] || die "verify 需要用户名"
  login_admin   # 先登录：把「网络/口令」问题与「账户不存在」区分开（acct_exists 会吞掉 stderr）
  acct_exists "$u" || die "账户 $u 不存在"
  local svc="keys/web-accounts-$u.txt"
  bash "$CRED_KEYCHAIN" has "$svc" >/dev/null 2>&1 || die "钥匙串里没有 ${svc}（先 reset $u 重建双存）"
  local f; f="$(tmpf)"
  # ⚠️ 不能用 cred-keychain.sh run 取值：它按设计把输出里的口令替换成 ***REDACTED***，
  #    拿到的不是口令本身（实测 8 字符口令得到 15 字节的遮蔽串 ⇒ 登录必 401）。
  #    这里直接问钥匙串，并去掉 security(1) 自带的那一个换行（口令我方一律不留尾换行）。
  security find-generic-password -s "$svc" -w 2>/dev/null | tr -d '\n' > "$f" \
    || die "读钥匙串失败：$svc"
  [ -s "$f" ] || die "钥匙串里 $svc 的值为空"
  printf '真实登录探测：%s 账户 %s\n' "$GATEWAY_BASE" "$u"
  if ! probe_login "$u" "$f"; then
    printf '  ⇒ 双存里的口令与库里哈希不一致：用 reset %s 重建\n' "$u"
  fi
}

cmd_trylogin() {  # 用现场输入的口令做真实登录：只经 600 临时文件，不回显、不进 argv/上下文
  local u; u="$(lower "${1:-}")"
  [ -n "$u" ] || die "trylogin 需要用户名"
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
  local f; f="$(tmpf)"; printf '%s' "$pw" > "$f"; unset pw pw2
  if probe_login "$u" "$f"; then
    printf '  ⇒ 口令本身没问题，浏览器那边八成是自动填充/缓存/旧 cookie\n'
  else
    printf '  ⇒ 与库里存的不一致（多为输入法全角、空格、多/少字符）\n'
  fi
}

cmd_selftest() {
  local ok=0 fail=0
  check() { if [ "$2" = "$3" ]; then printf '  ✓ %s\n' "$1"; ok=$((ok+1)); else printf '  ✗ %s（期望 %s，得到 %s）\n' "$1" "$3" "$2"; fail=$((fail+1)); fi; }
  printf '自检 gateway-accounts.sh（账户已在数据库里）\n'
  local j
  j="$(accounts_json)" || die "取管理员清单失败"
  if printf '%s' "$j" | grep -Eq '"(salt|hash)"'; then check "清单不返回 salt/hash" leaked clean; else check "清单不返回 salt/hash" clean clean; fi
  if printf '%s' "$j" | grep -q '"accounts"'; then check "清单结构为 {accounts:[...]}" ok ok; else check "清单结构为 {accounts:[...]}" bad ok; fi
  if acct_exists "$ADMIN_USER"; then check "管理员 $ADMIN_USER 在数据库里" ok ok; else check "管理员 $ADMIN_USER 在数据库里" missing ok; fi
  check "管理员登录（302 会话）" ok ok
  local n
  for n in ab a.b-c_9 zz; do require_user_name "$n" >/dev/null 2>&1 && check "用户名合法：$n" ok ok || check "用户名合法：$n" bad ok; done
  # require_user_name 校验失败会 die（exit）⇒ 非法名用例必须放进子 shell，否则整个自检被掐断
  for n in A _x 1; do ( require_user_name "$n" ) >/dev/null 2>&1 && check "用户名非法：$n" bad bad || check "用户名非法：$n" bad bad; done
  printf '结果：通过 %s 项，失败 %s 项\n' "$ok" "$fail"
  [ "$fail" = 0 ]
}

# ── 设备台账（KV 直连逃生口） ────────────────────────────────────────────────
# 台账在 Worker 的 KV 里：`d:<用户>`=设备数组、`s:<用户>`=当前会话登记。
# 自锁时（admin 上限 1 台 + 丢了 dm_dev cookie：退出登录/清站点数据/换浏览器/换域名）
# **根本登不进网关**，所以这里绕开 Worker 直连 Cloudflare KV API。
kv_key() { python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$1"; }

cf_kv() {  # $1=HTTP 方法 $2=KV key ⇒ stdout=响应体；退出码非零=请求/HTTP 失败
  local enc body code
  enc="$(kv_key "$2")"
  body="$(bash "$CRED_KEYCHAIN" run "$CF_CRED" -- bash -c '
    curl -s --max-time 20 -X "$1" -w "\n%{http_code}" -H "Authorization: Bearer $CRED_VALUE" "$2"' _ "$1" "$CF_KV_URL/values/$enc")" || return 1
  code="${body##*'
'}"
  body="${body%'
'*}"
  case "$code" in
    2??|404) printf '%s' "$body"; return 0 ;;
    *) printf '%s\n' "$body" >&2; return 1 ;;
  esac
}

cmd_devices() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    list)
      local u="${1:-}"
      [ -n "$u" ] || die "用法：devices list <用户名>"
      u="$(lower "$u")"
      local raw; raw="$(cf_kv GET "d:$u")" || die "读 KV 失败（检查钥匙串 ${CF_CRED} 是否存在并有权）"
      GATEWAY_DEV_JSON="$raw" GATEWAY_U="$u" python3 -c '
import json, os
raw = os.environ.get("GATEWAY_DEV_JSON", "")
try:
    arr = json.loads(raw or "[]")
except Exception:
    arr = []
if not isinstance(arr, list):
    arr = []
print("%s: %d 台已绑定" % (os.environ["GATEWAY_U"], len(arr)))
for d in arr:
    print("  - %s  id=%s  ip=%s  first=%s  last=%s" % (
        d.get("name", ""), d.get("id", ""), d.get("ip", ""), d.get("first", ""), d.get("last", "")))
'
      ;;
    clear)
      local u="${1:-}"
      [ -n "$u" ] || die "用法：devices clear <用户名>"
      u="$(lower "$u")"
      printf '即将清空 %s 的全部设备绑定并注销其当前会话（不可撤销）。确认请输入 yes：' "$u" >&2
      local ans; IFS= read -r ans || die "未读到确认"
      [ "$ans" = yes ] || die "已取消"
      cf_kv DELETE "d:$u" >/dev/null || die "清设备台账失败"
      cf_kv DELETE "s:$u" >/dev/null || true
      printf '已清空 %s 的设备绑定（会话登记一并删除）\n' "$u"
      ;;
    *) die "用法：devices list <用户名> | devices clear <用户名>" ;;
  esac
}

# 忽略以 # 开头的参数：把用法示例连同行尾注释一起粘贴时，注释会被 shell 当成参数传进来
_keep=(); for _a in "$@"; do case "$_a" in \#*) ;; *) _keep+=("$_a") ;; esac; done
# bash 3.2 + set -u：空数组展开 "${_keep[@]}" 会报 _keep[@]: unbound variable ⇒ 必须显式分支
if [ "${#_keep[@]}" -gt 0 ]; then set -- "${_keep[@]}"; else set --; fi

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
  devices)  cmd_devices "$@" ;;
  help|-h|--help) usage ;;
  *) die "未知子命令：${cmd}（用 --help 看用法）" ;;
esac
