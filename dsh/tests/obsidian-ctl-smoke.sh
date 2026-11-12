#!/bin/bash
# obsidian-ctl 冒烟测试：只读写一个临时笔记，结束即删。
set -uo pipefail
CTL="$HOME/.files/dsh/bin/obsidian-ctl"
VAULT="${OBSIDIAN_VAULT:-$HOME/doc/obsidian}"
P="_dsh-test/smoke-$(date +%H%M%S).md"
fail=0
ok()   { printf '  ok   %s\n' "$*"; }
bad()  { printf '  FAIL %s\n' "$*"; fail=$((fail+1)); }
run()  { local label="$1"; shift; local out; if out="$("$@" 2>&1)"; then ok "$label"; printf '%s\n' "$out" | sed 's/^/       /' | head -6; else bad "$label"; printf '%s\n' "$out" | sed 's/^/       /' | head -8; fi; }

printf '== 读路径 ==\n'
run status  "$CTL" status
run ls      "$CTL" ls
run tags    "$CTL" tags
run search  "$CTL" search "ECAS" --max 2 --context 40

printf '== 写路径 ==\n'
if printf '# smoke\n\nhello from dsh — 第一行\n' | "$CTL" write "$P" 2>&1; then ok "write"; else bad "write"; fi
body="$("$CTL" read "$P" 2>&1)"
case "$body" in *"hello from dsh"*) ok "read 回读命中" ;; *) bad "read 回读丢失: $body" ;; esac
meta="$("$CTL" read "$P" --meta 2>&1 | head -c 200)"
printf '       meta: %s\n' "$meta"

if printf '\n追加行\n' | "$CTL" append "$P" 2>&1; then ok "append"; else bad "append"; fi
if "$CTL" patch "$P" --heading "smoke" --op append < /dev/null >/dev/null 2>&1; then bad "空 content 应被拒但通过了"; else ok "空 content 被拒"; fi
if printf '正文段落\n' | "$CTL" patch "$P" --heading "smoke" --op append 2>&1; then ok "patch append 到标题"; else bad "patch append"; fi
after="$("$CTL" read "$P" 2>&1)"
case "$after" in *"追加行"*) ok "append 回读命中" ;; *) bad "append 未落盘" ;; esac
case "$after" in *"正文段落"*) ok "patch 回读命中" ;; *) bad "patch 未落盘" ;; esac


printf '== 结构写 ==\n'
if "$CTL" patch "$P" --frontmatter status --value '"draft"' --op replace --create 2>&1; then ok "frontmatter replace"; else bad "frontmatter replace"; fi
if "$CTL" patch "$P" --json '{"targetType":"frontmatter","target":"origin","operation":"replace","value":"dsh-smoke","createTargetIfMissing":true}' 2>&1; then ok "patch --json"; else bad "patch --json"; fi
fm="$("$CTL" read "$P" --meta 2>&1 | head -c 300)"
printf '       meta: %s\n' "$fm"
case "$fm" in *draft*) ok "frontmatter 回读命中" ;; *) bad "frontmatter 未落盘" ;; esac

printf '== UI/命令 ==\n'
run cmds   "$CTL" cmds "toggle"
run mcp    "$CTL" mcp

printf '== 清理 ==\n'
if "$CTL" delete "$P" 2>&1; then ok "delete"; else bad "delete"; fi
if "$CTL" read "$P" >/dev/null 2>&1; then bad "删除后仍可读"; else ok "删除后确认不存在"; fi

printf '\n结果: %s\n' "$([ "$fail" -eq 0 ] && echo 全绿 || echo "$fail 项失败")"
exit "$fail"
