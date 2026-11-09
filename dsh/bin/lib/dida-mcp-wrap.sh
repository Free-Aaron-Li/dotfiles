#!/bin/bash
# dida-mcp-wrap.sh — 滴答清单（TickTick/Dida365）MCP 起动包装器
#
# 为什么存在：MCP 客户端配置里原本把 DIDA_CLIENT_SECRET 明文写在 cordis.patch.yml 的 env 中，
# 违反 ~/.dsh/AGENTS.md §5「凭据与密钥铁律」（明文只许双存：macOS 钥匙串 + /Volumes/keys）。
# 本包装器让配置只出现「程序路径」，凭据在运行时从钥匙串取值后经环境变量交给 dida-mcp。
#
# 双存落点（2026-09-29 建立，审计 #367 后续）：
#   ① 钥匙串服务名：keys/dida-client-id.txt、keys/dida-client-secret.txt
#   ② /Volumes/keys/dsh/dida-client-{id,secret}.txt（600，登记在 /Volumes/keys/.keychain-sync.json）
#
# 值的安全约定（与 cred-keychain.sh 一致）：值不进 argv、不回显、不写日志/会话；
# 本脚本对外的输出只有「存在性 / 长度 / 一致性布尔」。
#
# 子命令：
#   （无参）   以钥匙串凭据启动 dida-mcp run（供 DSH MCP 客户端调用）
#   --check    只报告凭据状态（存在性、长度、双存一致性）＋ 探测本地 access token 是否还有效
#   --auth     重新走一次 OAuth 授权（自动开浏览器，点「授权」即可；凭据仍从钥匙串取，值不进 argv）
#   --put      交互式更新凭据：终端输入（不回显）→ /Volumes/keys 双写 → 同步钥匙串与清单 → 校验
#   --patch    打印 cordis.patch.yml 里 mcp-ticktick 块「切换成包装器」后的样子（只预览，零写入；不含任何值）
#
# 例：bash ~/.files/dsh/bin/lib/dida-mcp-wrap.sh --check
#     bash ~/.files/dsh/bin/lib/dida-mcp-wrap.sh --put        # 轮换新 secret 时用它
set -uo pipefail

SEC_BIN="${CRED_SEC_BIN:-/usr/bin/security}"
ACCT="${CRED_ACCT:-$USER}"
KC_ID="${DIDA_KC_ID:-keys/dida-client-id.txt}"
KC_SEC="${DIDA_KC_SECRET:-keys/dida-client-secret.txt}"
BIN="${DIDA_MCP_BIN:-/Users/lijc/.dida-mcp-venv/bin/dida-mcp}"
KEYS_DIR="${CRED_KEYS_DIR:-/Volumes/keys}"
KEYS_SUB="dsh"
REDIRECT_URI="${DIDA_REDIRECT_URI:-http://localhost:18090/callback}"
SYNC="${DIDA_CRED_SYNC:-$HOME/.files/dsh/bin/cred-keys-sync.sh}"
PATCH_YML="${DIDA_PATCH_YML:-$HOME/.dsh/profiles/web/cordis.patch.yml}"
TOKEN_FILE="${DIDA_TOKEN_FILE:-$HOME/.dida-mcp/token.json}"
AUTH_WAIT="${DIDA_AUTH_WAIT:-180}"

die() { printf 'dida-mcp-wrap: %s\n' "$*" >&2; exit "${2:-78}"; }

# 从钥匙串取值（失败返回空串；值只经管道，不进 argv）
kc_get() { "$SEC_BIN" find-generic-password -s "$1" -w 2>/dev/null | tr -d '\n' || true; }

usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; }

token_probe() {
  # 用本地缓存的 access token 探一次滴答 API，只回 HTTP 码（token 只写进 600 临时配置，不进 argv）
  local d cfg code
  [ -f "$TOKEN_FILE" ] || { printf '无 token.json'; return; }
  d="$(mktemp -d)" || { printf '无临时目录'; return; }
  chmod 700 "$d"; cfg="$d/curl.cfg"
  if ! python3 - "$TOKEN_FILE" "$cfg" <<'PY'
import json, pathlib, sys
t = json.loads(pathlib.Path(sys.argv[1]).read_text())
p = pathlib.Path(sys.argv[2])
p.write_text('header = "Authorization: Bearer %s"\n' % t["access_token"])
p.chmod(0o600)
PY
  then rm -rf "$d"; printf 'token 读取失败'; return; fi
  code="$(curl -s -o /dev/null -m 10 -w '%{http_code}' -K "$cfg" https://api.dida365.com/open/v1/project)"
  rm -rf "$d"; printf '%s' "$code"
}

cmd_check() {
  local rc=0 pair svc label v n code
  printf '凭据源：macOS 钥匙串（服务名）\n'
  for pair in "$KC_ID|client_id" "$KC_SEC|client_secret"; do
    svc="${pair%%|*}"; label="${pair##*|}"
    v="$(kc_get "$svc")"; n=${#v}
    if [ "$n" -gt 0 ]; then
      printf '  ✓ %-13s %-28s 长度 %d\n' "$label" "$svc" "$n"
    else
      printf '  ✗ %-13s %-28s 钥匙串中不存在\n' "$label" "$svc"; rc=1
    fi
  done
  local f="$KEYS_DIR/$KEYS_SUB/dida-client-secret.txt"
  if [ -f "$f" ]; then
    if diff -q <(kc_get "$KC_SEC") "$f" >/dev/null 2>&1; then
      printf '  ✓ 双存一致：钥匙串 == %s\n' "$f"
    else
      printf '  ✗ 双存不一致：%s（用 --put 重写）\n' "$f"; rc=1
    fi
  else
    printf '  ! 卷内备份缺失：%s（/Volumes/keys 未挂载？）\n' "$f"
  fi
  code="$(token_probe)"
  case "$code" in
    200) printf '  ✓ access token 有效（GET /open/v1/project → 200）\n' ;;
    401) printf '  ✗ access token 已失效（401）→ 需重新授权：bash %s --auth\n' "$0"; rc=1 ;;
    *)   printf '  ! access token 探测异常（%s，非 200/401：网络或平台侧故障）\n' "$code" ;;
  esac
  if [ -x "$BIN" ]; then printf '  ✓ MCP 程序 %s\n' "$BIN"
  else printf '  ✗ MCP 程序不可执行：%s\n' "$BIN"; rc=1; fi
  return $rc
}

cmd_put() {
  [ -d "$KEYS_DIR" ] || die "$KEYS_DIR 未挂载；明文只许写进已挂载的 keys 卷，拒绝落盘"
  [ -c /dev/tty ] || die "需要交互终端（值经 /dev/tty 输入，不回显）"
  python3 - <<'PY'
import os, re, sys, getpass
keys_dir = os.environ.get('CRED_KEYS_DIR', '/Volumes/keys') + '/dsh'
pat = re.compile(r'[A-Za-z0-9._\-]+\Z')

def ask(label):
    while True:
        v = getpass.getpass('%s（不回显；留空=跳过）: ' % label).strip()
        if not v:
            return ''
        if pat.match(v):
            return v
        print('  ! 只允许 A-Z a-z 0-9 . _ -，请重输', file=sys.stderr)

cid, sec = ask('DIDA_CLIENT_ID'), ask('DIDA_CLIENT_SECRET')
if not (cid or sec):
    print('未输入任何值，退出（零写入）')
    sys.exit(0)

os.umask(0o077)
for fname, val in (('dida-client-id.txt', cid), ('dida-client-secret.txt', sec)):
    if not val:
        print('  - 跳过 %s（本次未输入）' % fname)
        continue
    path = os.path.join(keys_dir, fname)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
        f.write(val)                      # 不写尾换行
    print('  ✓ 卷内备份 %s（600，%d 字节）' % (path, len(val)))
PY
  # 卷 → 钥匙串（cred-keys-sync 负责写钥匙串并刷新清单）
  bash "$SYNC" sync >/dev/null 2>&1 || die "凭据同步失败（cred-keys-sync.sh sync 非零退出）"
  echo "  ✓ 已同步钥匙串 + 清单"
  cmd_check
}

cmd_patch() {
  python3 - "$PATCH_YML" "$0" <<'PY'
import io, re, sys, os
path, wrap = sys.argv[1], os.path.abspath(sys.argv[2])
src = io.open(path, encoding='utf-8').read().split('\n')
start = end = None
for i, l in enumerate(src):
    if re.match(r'^-\s*insert:\s*$', l):
        j = i + 1
        while j < len(src) and not re.match(r'^-\s', src[j]):
            j += 1
        if any('mcp-ticktick' in x for x in src[i:j]):
            start, end = i, j
            break
if start is None:
    print('未在 %s 找到含 mcp-ticktick 的 insert 块' % path); sys.exit(1)
keep = []
drop = re.compile(r'^\s+(command|args|env):|^\s+-\s+(?!id:|name:)\S|^\s+DIDA_[A-Z_]+:')
for l in src[start:end]:
    if not drop.match(l):
        keep.append(l)
out = []
for l in keep:
    out.append(l)
    m = re.match(r'^(\s+)transport:', l)
    if m:
        ind = m.group(1)
        out.append('%scommand: %s' % (ind, wrap))
        out.append('%sargs: []' % ind)
        out.append('%senv: {}' % ind)
print('# 预览：切换成包装器后 mcp-ticktick 块的样子（只读，零写入；不含任何值）')
print('# 包装器运行时自行注入 DIDA_CLIENT_ID / DIDA_CLIENT_SECRET / DIDA_REDIRECT_URI')
print('\n'.join(out))
PY
}

cmd_auth() {
  # 走一次 OAuth 授权：凭据从钥匙串经环境变量交给 dida-mcp（值不进 argv），浏览器里点「授权」即可。
  # 授权窗口有硬上限（默认  秒），超时就结束等待，避免留下挂着占端口 18090 的进程。
  local CID CSEC rc=0 i before now
  CID="$(kc_get "$KC_ID")"; CSEC="$(kc_get "$KC_SEC")"
  [ -n "$CSEC" ] || die "钥匙串取不到 ${KC_SEC}（修复：bash $0 --put）" 78
  [ -x "$BIN" ] || die "MCP 程序不可执行：$BIN" 78
  before=""; [ -f "$TOKEN_FILE" ] && before="$(stat -f %m "$TOKEN_FILE")"
  export DIDA_CLIENT_ID="$CID" DIDA_CLIENT_SECRET="$CSEC" DIDA_REDIRECT_URI="$REDIRECT_URI"
  printf '打开浏览器完成授权（回调 %s，最长等 %s 秒）…\n' "$REDIRECT_URI" "$AUTH_WAIT"
  "$BIN" auth >/dev/null 2>&1 &   # 子进程输出含 client_id 的授权 URL ⇒ 一律丢弃，不进会话/日志
  local pid=$!
  for (( i=0; i<AUTH_WAIT; i++ )); do
    sleep 1
    kill -0 "$pid" 2>/dev/null || break
    now=""; [ -f "$TOKEN_FILE" ] && now="$(stat -f %m "$TOKEN_FILE")"
    if [ -n "$now" ] && [ "$now" != "$before" ]; then sleep 1; break; fi
  done
  if kill -0 "$pid" 2>/dev/null; then
    printf '  ! 等待超时（%s 秒）：结束本次授权（token 未变）\n' "$AUTH_WAIT"
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    return 3
  fi
  wait "$pid"; rc=$?
  chmod 600 "$TOKEN_FILE" 2>/dev/null || true
  if [ "$rc" -eq 0 ]; then cmd_check; else printf '  ✗ 授权失败（退出码 %s）\n' "$rc"; fi
  return $rc
}

case "${1:-}" in
  ""|--run)   # 默认：给 MCP 客户端用
    CID="$(kc_get "$KC_ID")"; CSEC="$(kc_get "$KC_SEC")"
    [ -n "$CSEC" ] || die "钥匙串取不到 ${KC_SEC}（修复：bash $0 --put）" 78
    [ -x "$BIN" ] || die "MCP 程序不可执行：$BIN" 78
    export DIDA_CLIENT_ID="$CID" DIDA_CLIENT_SECRET="$CSEC" DIDA_REDIRECT_URI="$REDIRECT_URI"
    exec "$BIN" run ;;
  --check)    cmd_check ;;
  --auth)     cmd_auth ;;
  --put)      cmd_put ;;
  --patch)    cmd_patch ;;
  -h|--help)  usage ;;
  *)          die "未知参数：$1（--help 看用法）" 64 ;;
esac
