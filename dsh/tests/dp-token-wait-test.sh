#!/usr/bin/env bash
# dp-token-wait-test.sh — 回归：dp-open/dp-token 必须扛住「宿主刚起、token 还没落盘」的竞态
# 背景（2026-11-19 先生报「刚 dp-restart 过，dp-open 却说日志里没有它的 token」）：
#   dp-start 是「端口一应答就返回」，而 `dsh web: …?token=…` 那行是监听成功**之后**才写进
#   /tmp/dsh-web.log 的 ⇒ 紧接着取 token 读到的是上一进程的（401），脚本据此误判「没有可用 URL」
#   并建议再 dp-restart（换 token + 打断在跑会话）。
# 本测试用一个「假宿主」复现该时序：日志里先只有死 token，2 秒后才追加真 token。
#   ① 不传 --wait → 必须 fail-closed（exit 1，不打开浏览器）
#   ② 传 --wait N → 必须自己重扫到真 token（exit 0，选中的是 303 那条）
#   ③ --wait 非法 → 用法错误 exit 2；usage 里必须有 --wait（防行号区间腐化）
#   ④ dp-open.sh / .zshrc 的 dp-token 都必须把 --wait 透传下去（静态断言）
# 全部离线：假宿主只监听 127.0.0.1 的临时端口，绝不碰真实宿主与 token。
set -uo pipefail

LOGIN="${LOGIN:-$HOME/.files/dsh/bin/dsh-web-login-url.sh}"
DP_OPEN="${DP_OPEN:-$HOME/.files/dsh/bin/dp-open.sh}"
ZSHRC="${ZSHRC:-$HOME/.zshrc}"
BASH_BIN="${BASH_BIN:-/bin/bash}"          # macOS 自带 3.2.57：正是生产解释器
export LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8 # 全角变量名坑只在这个 locale 下现形

TMP=$(mktemp -d /tmp/dp-token-wait.XXXXXX)
PASS=0; FAIL=0
cleanup() { [ -f "$TMP/srv.pid" ] && kill "$(cat "$TMP/srv.pid")" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

ok()   { echo "  ✅ $1"; PASS=$((PASS + 1)); }
bad()  { echo "  ❌ $1"; FAIL=$((FAIL + 1)); }
chk()  { if [[ "$3" == *"$2"* ]]; then ok "$1"; else bad "$1（期望含：$2）"; echo "----- 实际 -----"; echo "$3"; echo "---------------"; fi; }
chk_not() { if [[ "$3" != *"$2"* ]]; then ok "$1"; else bad "$1（不应含：$2）"; fi; }

# ── 假宿主：token=validTOKEN123 返回 303，其余一律 401 ────────────────────────
cat > "$TMP/host.py" <<'PY'
import http.server, socketserver, sys
VALID = "validTOKEN123"
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_GET(self):
        if ("token=" + VALID) in self.path:
            self.send_response(303); self.send_header("Location", "/"); self.send_header("Content-Length", "0"); self.end_headers()
        else:
            self.send_response(401); self.send_header("Content-Length", "0"); self.end_headers()
    def log_message(self, *a): pass
class S(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
srv = S(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
srv.serve_forever()
PY
python3 "$TMP/host.py" > "$TMP/srv.port" 2>"$TMP/srv.err" &
echo $! > "$TMP/srv.pid"
disown 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$TMP/srv.port" ] && break; sleep 0.2; done
PORT=$(cat "$TMP/srv.port" 2>/dev/null)
if [ -z "$PORT" ]; then echo "❌ 假宿主没起来"; cat "$TMP/srv.err"; exit 1; fi

DEAD="http://127.0.0.1:${PORT}/?token=deadTOKEN456"
GOOD="http://127.0.0.1:${PORT}/?token=validTOKEN123"
LOG="$TMP/dsh-web.log"

# ── 0. 前提断言：被测脚本确实有 --wait 机制（防测试对着旧脚本自嗨）────────────
echo "── 0. 前提 ──"
chk "login-url 含 scan_until_verified（--wait 机制存在）" "scan_until_verified()" "$(cat "$LOGIN")"
chk "login-url usage 里有 --wait 行" "--wait 15" "$("$BASH_BIN" "$LOGIN" --help 2>&1)"
chk "dp-open 透传 --wait 给 login-url" '--wait "${WAIT}"' "$(cat "$DP_OPEN")"
chk "dp-open usage 里有 --wait 行" "--wait N" "$("$BASH_BIN" "$DP_OPEN" --help 2>&1)"
chk "zshrc dp-token 传 --wait" '--wait "${DP_TOKEN_WAIT:-15}"' "$(cat "$ZSHRC")"
chk_not "zshrc 不再建议『dp-restart 重启一次即可』" "dp-restart 重启一次即可" "$(cat "$ZSHRC")"

# ── 1. 竞态复现：不传 --wait ⇒ 只见死 token，必须 fail-closed ─────────────────
echo "── 1. 不传 --wait（旧行为）──"
printf 'dsh web: %s\n' "$DEAD" > "$LOG"
out=$("$BASH_BIN" "$LOGIN" --log "$LOG" --open 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok "未验证 URL 时 --open 退出码 1（fail-closed）" || bad "退出码应为 1，实得 $rc"
chk "明确说『没能实测出可用 URL』" "没能实测出可用 URL" "$out"
chk "提示可以用 --wait 重取" "--wait 15" "$out"
chk_not "没有真的打开浏览器" "已用默认浏览器打开" "$out"
chk_not "不再把 dp-restart 当成解药" "dp-restart 一次" "$out"

# ── 2. 竞态闭环：传 --wait 8，2 秒后真 token 才落盘 ⇒ 必须等到并选中它 ────────
echo "── 2. 传 --wait 8（新行为）──"
printf 'dsh web: %s\n' "$DEAD" > "$LOG"
( sleep 2; printf 'dsh web: %s\n' "$GOOD" >> "$LOG" ) &
_t0=$(date +%s)
out=$("$BASH_BIN" "$LOGIN" --log "$LOG" --wait 8 2>&1); rc=$?
_t1=$(date +%s)
[ "$rc" -eq 0 ] && ok "重扫后成功（exit 0）" || bad "应 exit 0，实得 $rc"
chk "认的是 303 那条（已实测）" "HTTP 303 已实测" "$out"
chk "输出里是活 token 的 URL" "$GOOD" "$out"
chk "等待期间打了『等 … 落盘』的提示" "还没落盘" "$out"
_dt=$((_t1 - _t0))
[ "$_dt" -ge 1 ] && [ "$_dt" -le 10 ] && ok "等到了（约 ${_dt}s，2s 落盘 + 轮询）" || bad "时长异常：${_dt}s"

# ── 3. --wait 0 等价于不等待；非法值必须 exit 2 ───────────────────────────────
echo "── 3. 参数边界 ──"
printf 'dsh web: %s\n' "$DEAD" > "$LOG"
out=$("$BASH_BIN" "$LOGIN" --log "$LOG" --wait 0 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "--wait 0 立刻返回（退出码 0，只报未验证）" || bad "exit 应为 0，实得 $rc"
out=$("$BASH_BIN" "$LOGIN" --wait abc 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok "--wait abc → exit 2" || bad "--wait abc 应 exit 2，实得 $rc"
out=$("$BASH_BIN" "$DP_OPEN" --wait abc 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok "dp-open --wait abc → exit 2" || bad "dp-open --wait abc 应 exit 2，实得 $rc"

# ── 4. 语法与 3.2 兼容（生产解释器是 /bin/bash 3.2.57）──────────────────────────
echo "── 4. 语法自检 ──"
for f in "$LOGIN" "$DP_OPEN"; do
    if "$BASH_BIN" -n "$f" 2>"$TMP/err"; then ok "bash -n $(basename "$f")"; else bad "bash -n 失败 $(basename "$f")：$(cat "$TMP/err")"; fi
done

echo ""
echo "结果：PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
