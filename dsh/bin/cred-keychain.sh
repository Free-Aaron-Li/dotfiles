#!/bin/bash
# cred-keychain.sh — 凭据只进 macOS 钥匙串：不落盘、不进 argv、不进日志/会话
#
# 依据 ~/.dsh/AGENTS.md §5「凭据与密钥铁律」：
#   * 值只以「服务名」被引用；本脚本任何子命令都不回显值
#   * 写入路径不把值放进命令行参数（避免 `ps` 可见）；非交互时值经 stdin 传入 security
#   * 消费（run）时把值经环境变量交给子进程，并用 bash 参数展开（不是 sed argv）遮蔽输出
#
# 子命令：
#   add <服务名>            交互式存入/更新（终端里值敲两遍由 security 自己确认；管道输入只敲一遍）
#   has <服务名>            存在性检查（只打印 PRESENT/ABSENT，退出码 0/1）
#   info <服务名>           只看元数据（账户、创建/修改时间），绝不取值
#   shape <服务名>          只打印值的形状（len=/charset_ok=），不打印值
#   run <服务名> -- <命令…> 以 CRED_VALUE 环境变量把值交给命令，并遮蔽输出中的值
#   verify-cf <服务名>      调 Cloudflare GET /user/tokens/verify（token 只进 600 临时配置，不进 argv）
#   rm <服务名>             从钥匙串删除
#   selftest                自检（用假服务名 dsh-cred-selftest，跑完自删）
#
# 例：bash ~/.files/dsh/bin/cred-keychain.sh add cf-api-token
set -u

SEC_BIN="${CRED_SEC_BIN:-/usr/bin/security}"
ACCT="${CRED_ACCT:-$USER}"
TRUST="${CRED_TRUST:--T /usr/bin/security}"   # 只信任 security CLI 自身读取（避免 GUI 授权框卡住脚本）

die() { printf '错误：%s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; }

has_item() { "$SEC_BIN" find-generic-password -s "$1" >/dev/null 2>&1; }

cmd_add() {
  [ $# -ge 1 ] || die "add 需要服务名"
  local svc="$1" val=""
  if [ -t 0 ]; then
    # 交互终端：交给 security 自己提示两遍，值不经过本脚本
    "$SEC_BIN" add-generic-password -a "$ACCT" -s "$svc" -U $TRUST -w || die "写入失败"
  else
    printf '请输入 %s 的值（不回显）：' "$svc" >&2
    IFS= read -r -s val || die "未读到值"
    printf '\n' >&2
    [ -n "$val" ] || die "值为空"
    # 去掉粘贴常见的空白/换行
    val="$(printf '%s' "$val" | tr -d '[:space:]')"
    [ -n "$val" ] || die "值为空（去空白后）"
    printf '%s\n%s\n' "$val" "$val" | "$SEC_BIN" add-generic-password -a "$ACCT" -s "$svc" -U $TRUST -w >/dev/null 2>&1 \
      || die "写入失败"
    val=""  # shell 无法真正清零，尽早丢弃引用
  fi
  cmd_info "$svc"
  printf '✅ 已存入钥匙串：服务名 %s（值不回显、不进 argv）\n' "$svc"
  printf '   读取用：bash %s run %s -- <命令…>\n' "$0" "$svc"
}

cmd_has() {
  [ $# -ge 1 ] || die "has 需要服务名"
  if has_item "$1"; then printf 'PRESENT\n'; return 0; else printf 'ABSENT\n'; return 1; fi
}

cmd_info() {
  [ $# -ge 1 ] || die "info 需要服务名"
  local svc="$1"
  has_item "$svc" || { printf 'ABSENT %s\n' "$svc"; return 1; }
  printf 'PRESENT %s\n' "$svc"
  # 只取属性行（不含密钥数据；不加 -w 就不会取值）
  "$SEC_BIN" find-generic-password -s "$svc" 2>/dev/null \
    | grep -E '^[[:space:]]*"(acct|svce|cdat|mdat)"' \
    | sed 's/^[[:space:]]*//' | sed 's/<blob>=/=/'
  return 0
}

cmd_shape() {
  [ $# -ge 1 ] || die "shape 需要服务名"
  local svc="$1"
  has_item "$svc" || die "钥匙串里没有服务名 $svc"
  "$SEC_BIN" find-generic-password -s "$svc" -w 2>/dev/null | python3 -c '
import sys
v = sys.stdin.read().strip()
ok = bool(v) and all(c.isalnum() or c in "-_." for c in v)
print("len=%d charset_ok=%s" % (len(v), ok))
'
}

cmd_run() {
  [ $# -ge 2 ] || die "run 需要：服务名 -- 命令…"
  local svc="$1"; shift
  [ "${1:-}" = "--" ] && shift
  [ $# -ge 1 ] || die "run 需要命令"
  has_item "$svc" || die "钥匙串里没有服务名 $svc"
  # 值只在环境变量里（AGENTS.md §5 允许的传递方式），不进 argv
  CRED_VALUE="$("$SEC_BIN" find-generic-password -s "$svc" -w 2>/dev/null)" || die "取值失败"
  [ -n "$CRED_VALUE" ] || die "取到的值为空"
  # ⚠️ 必须 export：普通 shell 变量不会被子进程继承。曾因此让
  #    `sh -c 'curl -H "Authorization: Bearer $CRED_VALUE" ...'` 拿到空值，
  #    Cloudflare 返回 6003/6111「Invalid format for Authorization header」。
  export CRED_VALUE
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  # 用 bash 参数展开遮蔽，不用 `sed "s/$VAL/…/"`（那样值会进 sed 的 argv）
  printf '%s\n' "${out//$CRED_VALUE/***REDACTED***}"
  return $rc
}

cmd_verify_cf() {
  [ $# -ge 1 ] || die "verify-cf 需要服务名"
  local svc="$1"
  has_item "$svc" || die "钥匙串里没有服务名 $svc"
  local tok td out rc
  tok="$("$SEC_BIN" find-generic-password -s "$svc" -w 2>/dev/null)" || die "取值失败"
  [ -n "$tok" ] || die "取到的值为空"
  td="$(mktemp -d)"; chmod 700 "$td"
  printf 'header = "Authorization: Bearer %s"\nsilent\nshow-error\n' "$tok" >"$td/cf.conf"
  chmod 600 "$td/cf.conf"
  out="$(curl -m 20 -K "$td/cf.conf" -H 'Content-Type: application/json' \
        https://api.cloudflare.com/client/v4/user/tokens/verify 2>&1)"; rc=$?
  rm -f "$td/cf.conf"; rmdir "$td" 2>/dev/null
  printf '%s\n' "${out//$tok/***REDACTED***}"
  return $rc
}

cmd_rm() {
  [ $# -ge 1 ] || die "rm 需要服务名"
  "$SEC_BIN" delete-generic-password -a "$ACCT" -s "$1" >/dev/null 2>&1 || die "删除失败（可能不存在）"
  printf '已删除 %s\n' "$1"
}

cmd_selftest() {
  local svc="dsh-cred-selftest" dummy="DUMMY-SELFTEST-9f3a2b" got
  local fail=0
  printf '1) 写入（管道，不进 argv）… '
  printf '%s\n%s\n' "$dummy" "$dummy" | "$SEC_BIN" add-generic-password -a "$ACCT" -s "$svc" -U $TRUST -w >/dev/null 2>&1 \
    && echo OK || { echo FAIL; fail=1; }
  printf '2) 存在性… '
  has_item "$svc" && echo "PRESENT OK" || { echo "FAIL"; fail=1; }
  printf '3) 读回一致… '
  got="$("$SEC_BIN" find-generic-password -s "$svc" -w 2>/dev/null)"
  [ "$got" = "$dummy" ] && echo OK || { echo "FAIL"; fail=1; }
  printf '4) info 不含值… '
  if cmd_info "$svc" | grep -q "$dummy"; then echo "FAIL（泄漏）"; fail=1; else echo "OK"; fi
  printf '5) run 遮蔽输出… '
  if ( cmd_run "$svc" -- /bin/echo "$dummy" ) | grep -q '\*\*\*REDACTED\*\*\*'; then echo "OK"; else echo FAIL; fail=1; fi
  printf '5b) run 把值真正交给子进程… '
  got="$( cmd_run "$svc" -- /bin/sh -c 'printf "%s" "$CRED_VALUE"' )"
  if [ "$got" = "***REDACTED***" ]; then echo OK; else echo "FAIL（子进程拿到空值 ⇒ 未 export）"; fail=1; fi
  printf '6) 清理… '
  "$SEC_BIN" delete-generic-password -a "$ACCT" -s "$svc" >/dev/null 2>&1 && echo OK || { echo FAIL; fail=1; }
  has_item "$svc" && { echo "残留 FAIL"; fail=1; }
  [ "$fail" -eq 0 ] && printf '自检全部通过\n' || printf '自检有失败项\n'
  return $fail
}

case "${1:-}" in
  add)       shift; cmd_add "$@" ;;
  has)       shift; cmd_has "$@" ;;
  info)      shift; cmd_info "$@" ;;
  shape)     shift; cmd_shape "$@" ;;
  run)       shift; cmd_run "$@" ;;
  verify-cf) shift; cmd_verify_cf "$@" ;;
  rm)        shift; cmd_rm "$@" ;;
  selftest)  cmd_selftest ;;
  ""|-h|--help|help) usage ;;
  *) die "未知子命令：$1（用 --help 看用法）" ;;
esac
