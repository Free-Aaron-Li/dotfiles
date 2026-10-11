#!/bin/bash
# ============================================================
# dsh-v4-source-guard.sh —— 防「Session v4 源字段」本地补丁被插件升级覆盖
# 建立：2026-09-25（背景见技能 ~/.agents/skills/dsh-v4-plugin-source/SKILL.md）
#
# 机制：DSH 0.1.7-rc.2 起写 v4 会话时，消息 source 必须是「生产者自有 kind」
#       （如 system-prompt / runtime-context / plugin:<name>）；
#       裸 {kind:'plugin',plugin:X} 会在写盘编码时抛
#       SessionFormatError: format v4 message requires a producer-owned source kind
#       → 该写入批次作废，会话停在上一次成功批次（表现为「本轮运行失败」且无 turn/end）
# 作用：扫描已安装插件是否又出现裸 kind:'plugin' 构造（注释行不计）
# 输出：首行 OK / BAD，供 daily-routine-check.sh 判定
# ============================================================
set -uo pipefail
PATCH="$HOME/.files/dsh/bin/patch_v4_plugin_sources.py"
PATTERN="kind:[[:space:]]*['\"]plugin['\"]"
hits=(); seen=$'\n'

# 命中行（排除注释行：以 * 或 // 开头）
hit_lines() { grep -nE "$PATTERN" "$1" 2>/dev/null | grep -vE "^[0-9]+:[[:space:]]*(\*|//)"; }

add_hit() { # $1=path $2=行号串
  case "$seen" in *$'\n'"$1"$'\n'*) return 0 ;; esac
  seen="${seen}$1"$'\n'; hits+=("$1:$2")
}

# 1) 已知生产者（快速路径）
while IFS= read -r f; do
  ln=$(hit_lines "$f" | head -3 | cut -d: -f1 | paste -sd, -)
  [[ -n "$ln" ]] && add_hit "$f" "$ln"
done < <(ls -1 "$HOME"/.dsh/profiles/*/node_modules/@zilliz/memsearch-dsh/index.js \
              "$HOME"/.dsh/profiles/*/node_modules/@x1a0f3n9/hindsight-coding-agents/dist/dsh.js \
              "$HOME"/.dsh/profiles/*/node_modules/@vectorize-io/hindsight-coding-agents/dist/dsh.js \
              "$HOME"/.dsh/profiles/*/node_modules/upstream-radar/dist/src/dsh-plugin.js \
              "$HOME"/.dsh/profiles/*/node_modules/aegis/extensions/dsh/bootstrap.js 2>/dev/null)

# 2) 未知生产者（有界扫描：profiles 下插件入口级文件，跳过测试与套娃 node_modules）
while IFS= read -r f; do
  ln=$(hit_lines "$f" | head -3 | cut -d: -f1 | paste -sd, -)
  [[ -n "$ln" ]] && add_hit "$f" "$ln"
done < <(find "$HOME/.dsh/profiles" -maxdepth 6 -type f -size -2M \
           \( -name 'index.js' -o -name 'dsh.js' -o -name 'dsh-plugin.js' -o -name 'bootstrap.js' -o -name '*.mjs' \) \
           -not -path '*/test/*' -not -path '*/tests/*' -not -path '*/node_modules/*/node_modules/*' 2>/dev/null | head -20000)

# 1b) Hindsight 会话 retain 载荷上限补丁（2026-10-11 毒单修复；见 patches/README-retain-tail-cap.md）
#     插件升级会重写 dist/dsh.js ⇒ 补丁若丢失，超大会话的 retain 毒单循环会静默复发。只告警，不改首行 OK/BAD 语义。
RETAIN_MISS=""
while IFS= read -r f; do
  [ -f "$f" ] || continue
  grep -q 'RETAIN_MAX_SUBMIT_CHARS' "$f" || RETAIN_MISS="${RETAIN_MISS}${f}"$'\n'
done < <(ls -1 "$HOME"/.dsh/profiles/*/node_modules/@x1a0f3n9/hindsight-coding-agents/dist/dsh.js 2>/dev/null)

# 1c) 插件诊断落点补丁（§4：不写 /tmp）。该默认值在每个入口文件各有一份（dist/*.js 共 40+），
#     插件升级会整包重写 ⇒ 只要还有文件写 /tmp 就告警。同样只告警，不改首行 OK/BAD 语义。
DIAG_MISS=""
while IFS= read -r f; do
  [ -f "$f" ] || continue
  grep -q '"/tmp/hindsight-plugin.log"' "$f" && DIAG_MISS="${DIAG_MISS}${f}"$'\n'
done < <(ls -1 "$HOME"/.dsh/profiles/*/node_modules/@x1a0f3n9/hindsight-coding-agents/dist/*.js 2>/dev/null | grep -v '\.bak')

if [[ ${#hits[@]} -eq 0 ]]; then
  if [[ -n "$RETAIN_MISS" || -n "$DIAG_MISS" ]]; then
    WARNS=""
    [[ -n "$RETAIN_MISS" ]] && WARNS="retain 载荷上限补丁缺失：$(printf '%s' "$RETAIN_MISS" | tr '\n' ' ')"
    [[ -n "$DIAG_MISS" ]] && WARNS="${WARNS}$( [[ -n "$WARNS" ]] && echo '；')诊断落点补丁缺失（仍写 /tmp）：$(printf '%s' "$DIAG_MISS" | wc -l | tr -d ' ') 个 dist/*.js"
    echo "OK 无裸 plugin 源构造（$(date '+%F %T')）；WARN $WARNS"
    NOTIFY_SH="${NOTIFY_SH:-$HOME/.files/dsh/bin/lib/notify.sh}"
    if [ -x "$NOTIFY_SH" ]; then
      "$NOTIFY_SH" alert "Hindsight 本地补丁缺失" "插件 dist 已被升级覆盖 → retain 毒单循环/诊断写 /tmp 会复发" \
        --component v4-source-guard --persona kagemusha \
        --points "$WARNS" \
        --cause "插件升级整包重写 dist/*.js，本地补丁被覆盖" \
        --advice "python3 $PATCH --apply --profile all，然后 launchctl kickstart -k gui/$(id -u)/com.user.dsh-web" \
        --detail "守卫 ~/.files/dsh/bin/dsh-v4-source-guard.sh；说明 ~/.files/dsh/patches/README-retain-tail-cap.md" >/dev/null 2>&1
    fi
    exit 0
  fi
  echo "OK 无裸 plugin 源构造（$(date '+%F %T')）"
  exit 0
fi
echo "BAD ${#hits[@]} 处裸 plugin 源构造 → 重跑补丁：python3 $PATCH --apply --profile all"
printf '     %s\n' "${hits[@]}" | head -12
NOTIFY_SH="${NOTIFY_SH:-$HOME/.files/dsh/bin/lib/notify.sh}"
if [ -x "$NOTIFY_SH" ]; then
  "$NOTIFY_SH" alert "v4 源补丁被插件升级覆盖" "插件侧又出现裸 kind:'plugin' 构造（${#hits[@]} 处）→ 新会话写 v4 会整轮失败" \
    --component v4-source-guard --persona kagemusha \
    --points "$(printf '%s；' "${hits[@]}" | head -c 280)" \
    --cause "插件升级重写了本地补丁的构造点（memsearch / hindsight / upstream-radar 等）" \
    --advice "python3 $PATCH --apply --profile all，然后重启 DSH" \
    --detail "守卫 ~/.files/dsh/bin/dsh-v4-source-guard.sh" >/dev/null 2>&1
fi
exit 1
