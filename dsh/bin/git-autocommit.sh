#!/bin/bash
# git-autocommit.sh — 定期把白名单仓库的工作区改动提交到本仓库（不 push）
# 用法:
#   bash ~/.files/dsh/bin/git-autocommit.sh            # 预演（只打印将提交什么）
#   bash ~/.files/dsh/bin/git-autocommit.sh --apply    # 真提交
#   bash ~/.files/dsh/bin/git-autocommit.sh --apply --quiet
# 安全策略:
#   - 只处理白名单仓库；合并/变基/裸仓一律跳过
#   - 敏感文件名（凭据、私钥、证书）拒绝入库，整仓跳过并告警
#   - 单文件 >50MB 拒绝入库
#   - 不 push、不改远端
set -uo pipefail
APPLY=0; QUIET=0
for a in "$@"; do
  case "$a" in
    --apply) APPLY=1 ;;
    --quiet) QUIET=1 ;;
    --help|-h) sed -n '2,12p' "$0"; exit 0 ;;
  esac
done
LOG="$HOME/.dsh/logs/git-autocommit.log"
NOTIFY="$HOME/.files/dsh/bin/lib/notify.sh"
ts() { date "+%Y-%m-%d %H:%M:%S"; }
say() { echo "[$(ts)] $*" | tee -a "$LOG"; }

REPOS=(
  "$HOME/.files"
  "$HOME/env/harness"
  "$HOME/env/learning"
  "$HOME/env/life"
  "$HOME/env/docs"
  "$HOME/source/qt/ecas"
  "$HOME/source/cpp/modern_cpp"
)
SENSITIVE_RE='(^|/)(\.credentials[^/]*|id_(rsa|ed25519|ecdsa)[^/]*|[^/]*\.(pem|key|p12|pfx|jks))$'
JUNK_RE='(^|/)(node_modules|\.cache|__pycache__|\.work|\.pycache-tmp|\.tmpnpmcache|\.dshfix|\.dsh-ops|\.scratch-[^/]*|\.tmp[^/]*|tmp|logs|\.git)/|\.DS_Store$|\.[op]yc?$|/tmp/'
MAX_MB=50

commits=0; skips=0; failed=0
for repo in "${REPOS[@]}"; do
  [[ -d "$repo/.git" ]] || continue
  name=$(basename "$repo")
  cd "$repo" || { say "✗ $name 无法进入"; failed=$((failed+1)); continue; }
  # 合并/变基中不碰
  if [[ -d .git/rebase-merge || -d .git/rebase-apply || -f .git/MERGE_HEAD ]]; then
    say "⏭ $name 处于 merge/rebase，跳过"; skips=$((skips+1)); continue
  fi
  changed=(); junk=()
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    changed+=("$line")
    [[ "$line" =~ $JUNK_RE ]] && junk+=("$line")
  done < <(git status --porcelain -uall | sed -E 's/^...//' | sed -E 's/^"(.*)"$/\1/')
  [[ ${#changed[@]} -eq 0 ]] && { [[ $QUIET -eq 0 ]] && say "✓ $name 干净"; continue; }
  # 敏感文件 / 超大文件
  bad=""; big=""
  for f in "${changed[@]}"; do
    [[ "$f" =~ $SENSITIVE_RE ]] && bad+="$f "
    if [[ -f "$f" ]]; then
      sz=$(( $(stat -f%z "$f") / 1048576 ))
      (( sz > MAX_MB )) && big+="$f(${sz}MB) "
    fi
  done
  if [[ -n "$bad" ]]; then
    say "✗ $name 含敏感文件名，整仓跳过：$bad"; skips=$((skips+1)); continue
  fi
  if [[ -n "$big" ]]; then
    say "✗ $name 含超大文件，整仓跳过：$big"; skips=$((skips+1)); continue
  fi
  if [[ $APPLY -eq 0 ]]; then
    say "• $name 将提交 ${#changed[@]} 个文件（排除垃圾 ${#junk[@]}）"; continue
  fi
  git add -A || { say "✗ $name add 失败"; failed=$((failed+1)); continue; }
  if [[ ${#junk[@]} -gt 0 ]]; then
    git reset -q -- "${junk[@]}" 2>/dev/null || true
  fi
  if [[ -z "$(git diff --cached --name-only)" ]]; then
    say "⏭ $name 仅有垃圾/忽略项改动，跳过"; skips=$((skips+1)); git reset -q; continue
  fi
  # 再次确认暂存区无敏感文件
  if git diff --cached --name-only | grep -qE "$SENSITIVE_RE"; then
    git reset -q; say "✗ $name 暂存区出现敏感文件，已撤销"; skips=$((skips+1)); continue
  fi
  top=$(git diff --cached --name-only | awk -F/ '{print ($2=="" ? $1 : $1"/")}' | sort -u | head -6 | paste -sd' ' -)
  n=$(git diff --cached --name-only | wc -l | tr -d ' ')
  msg="chore(auto): $(date +%F) 自动提交（${n} 个文件）
主题：${top}"
  if git commit -q -m "$msg" >/dev/null 2>&1; then
    say "✓ $name ${n} 个文件 → $(git log --oneline -1 | cat)"
    commits=$((commits+1))
  else
    say "✗ $name commit 失败"; failed=$((failed+1))
  fi
done

summary="仓库 ${#REPOS[@]} 个：提交 ${commits}、跳过 ${skips}、失败 $failed"
say "$summary"
if [[ $APPLY -eq 1 ]]; then
  if (( failed > 0 )); then
    "$NOTIFY" alert "自动 git 提交有失败" "${summary}，详见 ~/.dsh/logs/git-autocommit.log" --component git-autocommit --persona kagemusha >/dev/null 2>&1 || true
    exit 1
  elif (( commits > 0 )); then
    "$NOTIFY" info "自动 git 提交完成" "$summary" --component git-autocommit --persona anna >/dev/null 2>&1 || true
  fi
fi
exit 0
