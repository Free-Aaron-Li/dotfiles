# 回滚（2026-11-19 dp-open-reliable）

备份（改动前原件）：`~/.files/.attic/manual-backups/`
- `zshrc.bak-20261119-200947`
- `dsh-web-login-url.sh.bak-20261119-200947`

```bash
cp ~/.files/.attic/manual-backups/zshrc.bak-20261119-200947 ~/.zshrc
cp ~/.files/.attic/manual-backups/dsh-web-login-url.sh.bak-20261119-200947 \
   ~/.files/dsh/bin/dsh-web-login-url.sh
# 测试脚本里的 C10 段可 git 还原（~/.files 是 git 仓库）：
#   git -C ~/.files checkout -- dsh/tests/dp-offline-test.sh
zsh -n ~/.zshrc && bash ~/.files/dsh/tests/dp-offline-test.sh
```

注：`.zshrc` 改动对新开的 shell 生效（已开的 shell 需 `exec zsh` 或重开窗口）。
