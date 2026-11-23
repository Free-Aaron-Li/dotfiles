#!/bin/bash
# skill-archive.sh — 低频全局技能的「移出 catalog / 按需恢复」工具
#
# 背景：DSH 每轮把 ~/.agents/skills/*/SKILL.md 的 description 全量注入系统提示
#      （catalog）。低频技能常驻 catalog 等于每轮白付 token，但删掉又丢知识。
#      本工具把技能目录在 @catalog 与 @archived 之间移动；归档区不在扫描根内，
#      因此不再注入；需要时 restore 回来（DSH watcher 会自动重载）。
#
# 用法：
#   skill-archive.sh status                # catalog / 归档 数量与描述字节
#   skill-archive.sh list                  # 归档清单
#   skill-archive.sh archive <name...>     # 移出 catalog（可多个）
#   skill-archive.sh restore <name...>     # 恢复回 catalog（可多个）
#
# 纪律：移动前校验 SKILL.md frontmatter 的 name 与目录名一致；只移动整目录，
#      绝不改技能内容；每次动作追加 $ATTIC/MANIFEST.tsv 一行。

set -euo pipefail
SKILLS="$HOME/.agents/skills"
ATTIC="$HOME/.agents/skills-archived"
MANIFEST="$ATTIC/MANIFEST.tsv"

mkdir -p "$ATTIC"
[ -f "$MANIFEST" ] || printf 'name\taction\tts\tdesc_bytes\n' > "$MANIFEST"

# 取某技能目录 SKILL.md 的 description 字节数
desc_bytes() {
  python3 - "$1" <<'PY'
import re,sys,os
p=os.path.join(sys.argv[1],'SKILL.md')
if not os.path.exists(p): print(0); sys.exit()
t=open(p,encoding='utf-8').read()
m=re.match(r'^---\n(.*?)\n---',t,re.S)
if not m: print(0); sys.exit()
d=re.search(r'^description:.*?(?=\n[A-Za-z_-]+:|\Z)',m.group(1),re.S|re.M)
print(len(d.group(0).encode()) if d else 0)
PY
}

fm_name() {
  python3 - "$1" <<'PY'
import re,sys,os
p=os.path.join(sys.argv[1],'SKILL.md')
t=open(p,encoding='utf-8').read()
m=re.match(r'^---\n(.*?)\n---',t,re.S)
n=re.search(r'^name:\s*(\S+)',m.group(1),re.M) if m else None
print(n.group(1) if n else '')
PY
}

cmd_status() {
  local n_cat=0 n_arc=0 b=0 d
  for d in "$SKILLS"/*/; do [ -f "$d/SKILL.md" ] || continue; n_cat=$((n_cat+1)); b=$((b+$(desc_bytes "${d%/}"))) ; done
  for d in "$ATTIC"/*/; do [ -f "$d/SKILL.md" ] || continue; n_arc=$((n_arc+1)); done
  echo "catalog: $n_cat 个技能，description 合计 $b 字节（每轮注入）"
  echo "archived: $n_arc 个技能（不注入；skill-archive.sh restore <name> 恢复）"
}

cmd_list() {
  local d n s
  for d in "$ATTIC"/*/; do
    [ -f "$d/SKILL.md" ] || continue
    n=$(basename "$d"); s=$(desc_bytes "${d%/}")
    printf '%-42s %5s B\n' "$n" "$s"
  done
}

cmd_archive() {
  [ $# -gt 0 ] || { echo "usage: skill-archive.sh archive <name...>" >&2; exit 2; }
  local n src dst
  for n in "$@"; do
    src="$SKILLS/$n"; dst="$ATTIC/$n"
    [ -f "$src/SKILL.md" ] || { echo "跳过 $n：catalog 中不存在" >&2; continue; }
    [ "$(fm_name "$src")" = "$n" ] || { echo "拒绝 $n：frontmatter name 与目录名不一致（$(fm_name "$src")）" >&2; continue; }
    [ -e "$dst" ] && { echo "拒绝 $n：归档区已存在同名目录" >&2; continue; }
    mv "$src" "$dst"
    printf '%s\tarchive\t%s\t%s\n' "$n" "$(date -Iseconds)" "$(desc_bytes "$dst")" >> "$MANIFEST"
    echo "已归档 $n"
  done
}

cmd_restore() {
  [ $# -gt 0 ] || { echo "usage: skill-archive.sh restore <name...>" >&2; exit 2; }
  local n src dst
  for n in "$@"; do
    src="$ATTIC/$n"; dst="$SKILLS/$n"
    [ -f "$src/SKILL.md" ] || { echo "跳过 $n：归档区中不存在" >&2; continue; }
    [ -e "$dst" ] && { echo "拒绝 $n：catalog 中已存在同名目录" >&2; continue; }
    mv "$src" "$dst"
    printf '%s\trestore\t%s\t%s\n' "$n" "$(date -Iseconds)" "$(desc_bytes "$dst")" >> "$MANIFEST"
    echo "已恢复 $n"
  done
}

case "${1:-status}" in
  status)  cmd_status ;;
  list)    cmd_list ;;
  archive) shift; cmd_archive "$@" ;;
  restore) shift; cmd_restore "$@" ;;
  *) echo "usage: skill-archive.sh {status|list|archive <name...>|restore <name...>}" >&2; exit 2 ;;
esac
