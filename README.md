# ~/.files — 这台 Mac 的脚本与配置大本营

> 索引文件。新建/改动脚本后请回来补一行。最后整理：2026-11-17。

## 一条规则

**除固定项目仓库（`~/env/harness`、ECAS、`~/source/**` 等）之外的一切脚本、配置、启动器，都放这里。**

判断标准：一段脚本服务的是「这台 Mac 或我这个人的日常」，而不是「某个代码仓库的构建」——就放 `~/.files`。
（2026-11-17 先生令）

## ⚠️ 动之前必读

**35 个 launchd 作业、几十个脚本用绝对路径引用这里**。移动或改名 = 某个作业半夜悄悄不再运行，而且不报错。

| 操作 | 风险 | 做法 |
|---|---|---|
| 新增脚本、改内容、加子目录 | 无 | 直接做 |
| **移动 / 改名已有脚本** | 高 | 先 `grep -r 旧路径 ~/Library/LaunchAgents ~/.files ~/.dsh` 改全部引用，再 `launchctl kickstart -k gui/501/com.user.<作业>` 验证 |
| 删除 | 高 | 先 `mv` 到 `.attic/`，观察一周再删 |
| 放备份文件 | 低但要命 | **不许散在目录里**，统一进 `.attic/`（见下） |

## 两条最容易踩的坑

**① 有些脚本真正生效的副本在仓库外。** `net-heal.sh` 的 root 部署副本是
`/usr/local/libexec/net-heal.sh`（sudoers 只放行它），改 `bin/net-heal.sh` **不重跑
`bash ~/.files/dsh/bin/net-heal-install.sh` 等于没改**。同理 `/etc/sudoers.d/net-heal` 由它生成。

**② 有 14 个脚本通过 `~/.local/bin` 软链对外暴露。** `dsh`、`dsh-web.sh`、`dsh-plugin-updater.sh`、
`hindsight-daemon.sh`、`mole-maintain`、`obsidian-ctl`、`obsidian-mcp-on/off/status`、`dsh-permission-audit`
等；`com.user.dsh-web` 与 `com.user.hindsight.daemon` 走的就是软链。**移动/改名时要连软链一起查**：

```bash
ls -l ~/.local/bin | grep -F '/.files/'
```

## 目录地图

| 目录 | 内容 | 备注 |
|---|---|---|
| **`dsh/`** | **本机自动化主体**（6.8M / 312 文件） | 见下一节，日常改动的 90% 在这里 |
| `script/` | 15 个通用工具（备份、传输、去噪、改名、PDF 合并、scrcpy…） | **Linux 时代遗留**（硬编码 `/home/aaron`、`/home/leorio`、`systemctl`），macOS 上只有 `copy_source.sh`、`git_remote_http_to_ssh.sh` 还被 `~/.zshrc` alias 调用，其余是死代码 |
| `system/` | 系统级小工具（alist、键盘、桌面启动器链接、Obsidian 图标轮换、Jupyter、YouTrack） | **Linux 遗留**（xinput / systemd / zenity），macOS 不适用，可整体归档 |
| `os/` | fish 配置、备份笔记、`kill-jupyter-not-root.sh` | |
| `nvim/` `vim/` `warp/` `superfile/` `kando/` `command/` | 各 TUI/编辑器/启动器配置 | `vim/` 是两个插件 submodule |
| `DESKTOP/` | 33 个 `.desktop` 启动器 + 图标 | 给 Linux 桌面/远程用 |
| `git/` | `hooks/git-pre-add.sh` | |
| `jupyter/` `aria2/` `typst/` `license/` `cpp/` `flushbonading/` | 单文件配置 / 笔记 / 许可证文本 / 单片机 | |
| `ssh/` | `config` | 主机别名，无密钥 |
| **`.attic/`** | **归档区**（git 忽略） | 备份与待删文件的唯一去处 |

## `dsh/` 子树

| 路径 | 作用 |
|---|---|
| `bin/` | **60 个日常作业脚本**（下面按域分组） |
| `bin/lib/` | 公共库：`notify.sh`（统一通知）、`job-run.sh`（launchd 外壳）、`docs-guard.sh`、`dsh-keywrap.sh`、`dsh-web-guard.sh`、`dsh-web-preflight.sh`、`log-maintain.sh`、`lint-fullwidth-var.py`、`startup-watch.sh`、`KagemushaNotify.swift` 等 |
| `patches/` | 9 个改动留档（另有 6 个单文件 `.patch/.diff`），目录型每个含 `README.md` + `ROLLBACK.md` + 安装器 |
| `tests/` | 11 个离线回归（`dp-offline-test.sh`、`route-*-test.sh`、`dsh-web-preflight-test.sh`…），改完 `bin/` 相关脚本应跑一遍 |
| `apps/` | `daily-deck`、`word-review` 两个小应用 |
| `bbm/` | epub 双语翻译工具链 |
| `ecas-gateway/` | Cloudflare Worker 源码（ECAS 网关） |
| `etc/` | `obsidian-mcp.block.yml`、`rea-mcp.block.yml`（MCP 开关片段） |
| `launchd-retired/` | 已退役的 plist |

### `dsh/bin/` 按域速查（61 个）

| 域 | 脚本 |
|---|---|
| **网络** | `net-guard.sh`（分 10 项探测 + 分级自愈）、`net-heal.sh`（免重启恢复阶梯源码）、`net-heal-install.sh`（部署到 root）、`clash-watch.sh`、`laptop-link-watch.sh`、`sunshine-display-guard.sh`、`sunshine-sync-display.sh`、`easytier-autostart-install.sh`、`obsidian-mcp-proxy.mjs` |
| **DSH 宿主** | `dsh-web.sh`、`dsh-web-handover.sh`、`dsh-web-login-url.sh`、`dp-open.sh`、`dsh-web-migrate.sh`、`dsh-web-restart.sh`、`dsh-core-upgrade.sh`、`dsh-upgrade.sh`、`dsh-v4-source-guard.sh`、`dsh-host-compat.py`、`dsh-incident-snapshot.sh`、`dsh-plugin-updater.sh`、`dsh-llm-failure-watch.py`、`dsh-permission-audit.sh`、`dsh-remote-fwd.py`、`gateway-accounts.sh`、`argo-cli-guard.sh`（argo 工作台 CLI 守卫：`~/.local/lib/argo-cli` 副本 + `~/.local/bin/argo` 与 `<profile>/node_modules/bin/argo` 两处链接，每日巡检巡查） |
| **hindsight** | `hindsight-route.sh`、`hindsight-daemon.sh`、`hindsight-cost-sync.mjs`、`hindsight-token-cap-guard.py`、`hindsight-pipeline-watch.sh`、`hindsight-quarantine-recover.sh`、`hindsight-cloud-notice.sh`、`hindsight-consolidation-arity-guard.py` |
| **凭据** | `cred-keychain.sh`、`cred-keys-sync.sh`、`cred-keys-volume-sync.sh`、`keys-volume-fields.py` |
| **索引/记忆** | `docidx.py`、`docidx_ocr.py`、`memsearch-maintenance.sh` |
| **图谱** | `graphify-update.sh`（上游 PyPI 升级，launchd 03:20）、`graphify-kb-refresh.sh`（知识库语料→建图→中文域名→索引，launchd 03:40） |
| **ECAS** | `ecas-health-watch.sh`、`ecas-cloud-mode-watch.sh`、`ecas-weekly-note-remind.sh` |
| **日常/打卡** | `daily-deck-daily.sh`、`daily-routine-check.sh`、`english-daily.sh`、`guide-daily.sh`、`mole-maintain.sh`、`youtrack-issue-watch.sh`、`git-autocommit.sh` |
| **硬件** | `laptop-fan-temp-watch.sh`、`laptop-fan.sh`、`laptop-ollama-game-toggle.bat` |
| **开关** | `obsidian-ctl` / `obsidian-mcp-on|off|status`、`rea` / `rea-mcp-on|off|status` |

## 网络故障速查（最高频的应急）

| 症状 | 第一条命令 |
|---|---|
| App 全打不开、Wi-Fi 满格 | `bash ~/.files/dsh/bin/net-guard.sh --check` |
| 看 `app_net=DEAD` | `sudo /bin/bash /usr/local/libexec/net-heal.sh 3` |
| 还不行 | 依次 `… 4`、`… 5`（最重，别先上 5） |
| 代理通道死（`proxy=0`） | `bash ~/.files/dsh/bin/net-guard.sh --heal` |
| 要留证据 | `bash ~/.files/dsh/bin/net-guard.sh --capture`（**先取证再恢复**） |

完整说明、各级副作用、病灶判读：**`~/env/docs/dsh/network/网络掉线排查与恢复.md`**

## 常用动作

```bash
# 通知（分级：info/progress/warn 只入事件流；alert/critical 弹横幅）
~/.files/dsh/bin/lib/notify.sh info "标题" "正文"

# 看过去 8 条通知、未确认告警
~/.files/dsh/bin/lib/notify.sh events 8
~/.files/dsh/bin/lib/notify.sh pending

# 跑离线回归（改了 bin/ 里被 launchd 调用的脚本之后）
bash ~/.files/dsh/tests/dp-offline-test.sh
```

## 维护约定

- **git**：本目录是仓库，`git-autocommit.sh` 每日自动提交（`chore(auto): …`）；`.gitignore` 忽略 `*.log`、`*.bak*`、`dist/`、`node_modules/`、`.DS_Store`。
- **备份**：`*.bak*` 一律进 `.attic/`，不再散落。2026-11-17 已归集 91 个（含 MANIFEST + RESTORE 脚本在 `.attic/20261117-bak-sweep/`）。
- **新脚本三件套**：可执行位 + 头注释（作用 / 调用者 / 日志位置）+ 若被 launchd 调用则 plist 走 `lib/job-run.sh`。
- **写脚本纪律**：中文标点紧邻变量必须写 `${VAR}，`（全角字符会吞变量名，`set -u` 当场 fatal）；体检 `python3 ~/.files/dsh/bin/lib/lint-fullwidth-var.py`。
- **文档不放这里**：说明性文档进 `~/env/docs/`（本文件除外，属仓库根 README）。

## 变更记录

- **2026-11-17**：新增 `bin/net-heal.sh` + `bin/net-heal-install.sh`（免重启网络恢复阶梯）；`net-guard.sh` 升 v4（App/NECP 视角探针 + root 阶梯）；91 个 `.bak` 归集到 `.attic/`；建立本索引。
