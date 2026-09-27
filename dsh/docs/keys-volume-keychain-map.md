# 密钥卷 ⇄ macOS 钥匙串 对应关系（先生 2026-09-27 令）

> 令一：「我发现 keys/ 下好多的 api、token 等都没被存入 mac 等钥匙串中，仔细思考并存储，记录下钥匙串与 keys 之间的对应关系。」
> 令二：「有些存储的密码值是按照键值对形式，有些又是仅有值，有些又更加复杂，合理分析，存储在钥匙串中密码的统一使用键值对存储。」

**结论：`/Volumes/keys` 里 19 个凭据类文件已全部存入 macOS 钥匙串；除「整份文件」（19 项 / 29 条目，逐字节可还原，演练 19/19 通过）外，另按统一键值对拆出 27 条字段级条目（`keys/<相对路径>#<字段名>`），独立取值交叉核验 27/27 通过。合计 56 个钥匙串条目（2026-09-27）。**

## 1. 对应规则

| 方向 | 规则 |
|---|---|
| 密钥卷 → 钥匙串（整份文件） | 卷内相对路径 `R` ⇒ 服务名 **`keys/R`**；一份文件超过 3600 字节分片时另加 **`#1..#N`**（纯数字后缀 = 分片号，与字段名区分） |
| 密钥卷 → 钥匙串（字段级键值对） | 同一份文件里的每个秘密字段 ⇒ 服务名 **`keys/R#<字段名>`**（字段本身超 3600 字节再分片 ⇒ `keys/R#<字段名>#1..#N`） |
| 个人 keys → 钥匙串 | 卷内 `personal/`、`cloudflare/`、`ecas/` 下的个人条目 ⇒ 服务名 **`keys/<文件名>`**（短服务名例外：`cf-api-token`、`web-gateway/session-secret`）；工具 `cred-keys-sync.sh`（清单驱动，卷内 `rel` 字段）。**2026-09-27 起明文只在卷内**：原 `~/doc/personal_files/keys/` 已迁入并删除（事故 #309） |
| 钥匙串读取 | `security find-generic-password -s <服务名> -w`（值不进 argv） |

为什么保留「整份文件」条目：它是逐字节还原（`restore`）的唯一通道，已演练通过；字段级条目只是让「取口令」变成统一键值对，不替代整份备份。

**不纳入镜像**：卷内历史备份（`*.bak`、`*.bak-*`）与 `.DS_Store` 不镜像 —— 前者是可再生的回滚副本、后者是系统垃圾（先生 2026-09-27 令「bak 不需要」）。每日漂移检查另排除 `finance/`、`proton/`、`backup/`、`MANIFEST.sha256`、`README.md`。

## 2. 整份文件对应表（19 项 / 29 个钥匙串条目）

| # | 卷内文件 | 钥匙串服务名 | 编码 | 分片 | 分片命名 | 明文字节 |
|---|---|---|---|---|---|---|
| 1 | `aegis/aegis-export-20260905-212005.json` | `keys/aegis/aegis-export-20260905-212005.json` | gzip64（gzip -9n→base64，分片） | 5 | `keys/aegis/aegis-export-20260905-212005.json#1 … #5` | 15618 |
| 2 | `amap/keys.toml` | `keys/amap/keys.toml` | literal（单行纯 ASCII 原样） | 1 | `keys/amap/keys.toml` | 38 |
| 3 | `bugzilla/api_key.txt` | `keys/bugzilla/api_key.txt` | base64（原始字节） | 1 | `keys/bugzilla/api_key.txt` | 41 |
| 4 | `dsh/dida-mcp-token.json` | `keys/dsh/dida-mcp-token.json` | base64（原始字节） | 1 | `keys/dsh/dida-mcp-token.json` | 178 |
| 5 | `dsh/dsh-credentials.yaml` | `keys/dsh/dsh-credentials.yaml` | base64（原始字节） | 1 | `keys/dsh/dsh-credentials.yaml` | 331 |
| 6 | `dsh/dsh-settings.yaml` | `keys/dsh/dsh-settings.yaml` | base64（原始字节） | 1 | `keys/dsh/dsh-settings.yaml` | 942 |
| 7 | `dsh/easytier-mac-config.toml` | `keys/dsh/easytier-mac-config.toml` | base64（原始字节） | 1 | `keys/dsh/easytier-mac-config.toml` | 636 |
| 8 | `dsh/hindsight-coding-agent.env` | `keys/dsh/hindsight-coding-agent.env` | gzip64（gzip -9n→base64，分片） | 5 | `keys/dsh/hindsight-coding-agent.env#1 … #5` | 33371 |
| 9 | `dsh/ollama-id_ed25519` | `keys/dsh/ollama-id_ed25519` | base64（原始字节） | 1 | `keys/dsh/ollama-id_ed25519` | 387 |
| 10 | `dsh/remote-web-ui-devices.json` | `keys/dsh/remote-web-ui-devices.json` | base64（原始字节） | 1 | `keys/dsh/remote-web-ui-devices.json` | 708 |
| 11 | `dsh/shell-secrets.env` | `keys/dsh/shell-secrets.env` | base64（原始字节） | 1 | `keys/dsh/shell-secrets.env` | 285 |
| 12 | `dsh/zshrc-pre-keys-migration.bak` | `keys/dsh/zshrc-pre-keys-migration.bak` | gzip64（gzip -9n→base64，分片） | 3 | `keys/dsh/zshrc-pre-keys-migration.bak#1 … #3` | 15307 |
| 13 | `easytier/easytier.toml` | `keys/easytier/easytier.toml` | base64（原始字节） | 1 | `keys/easytier/easytier.toml` | 127 |
| 14 | `ecas/mqtt.toml` | `keys/ecas/mqtt.toml` | base64（原始字节） | 1 | `keys/ecas/mqtt.toml` | 1843 |
| 15 | `ecas/postgres.toml` | `keys/ecas/postgres.toml` | base64（原始字节） | 1 | `keys/ecas/postgres.toml` | 560 |
| 16 | `ecas/ubuntu-test.toml` | `keys/ecas/ubuntu-test.toml` | base64（原始字节） | 1 | `keys/ecas/ubuntu-test.toml` | 1160 |
| 17 | `ecas/web.toml` | `keys/ecas/web.toml` | base64（原始字节） | 1 | `keys/ecas/web.toml` | 926 |
| 18 | `ssh/ssh.toml` | `keys/ssh/ssh.toml` | base64（原始字节） | 1 | `keys/ssh/ssh.toml` | 185 |
| 19 | `stripe/stripe_backup_code.txt` | `keys/stripe/stripe_backup_code.txt` | base64（原始字节） | 1 | `keys/stripe/stripe_backup_code.txt` | 219 |

历史副本（`ecas/mqtt.toml.bak`、`.bak-20260926-150805`、`.bak-20260926-173810`、`.bak-20260926-173811`、`easytier/easytier.toml.bak`）**默认不镜像**（在清单里注释掉，取消注释后 `sync` 即可补上）。

## 3. 字段级键值对（27 条，先生 2026-09-27 二次令）

### 3.1 策略（写在收录清单的行里）

| 策略 | 含义 | 用在哪 |
|---|---|---|
| `secrets`（缺省） | 只取「名字像秘密」（`password`/`token`/`secret`/`key`/`api`/`credential`…）的标量；长度 < 6 或命中占位符（`ollama`/`none`/`null`/`true`/`false`/`bearer`/`changeme`/`xxx`/`test`）则跳过 | 大多数配置文件 |
| `all` | 取全部标量（只跳布尔与数字）——用于「键名即凭据名、值太短会被长度规则误杀」的文件 | `ssh/ssh.toml`、`amap/keys.toml` |
| `blob` | 不拆字段（整块加密/历史归档，拆开没有可用的键值对） | `aegis/*.json`、`dsh/remote-web-ui-devices.json`、`dsh/zshrc-pre-keys-migration.bak` |

单值文件（无键值结构）用清单里的 `key=<字段名>` 指定字段名，值 = 整份内容去掉结尾换行（逐字节还原仍由整份文件条目负责）。

### 3.2 逐字段对照表

| # | 卷内文件 | 字段名 | 键值对服务名 | 编码 | 字节 |
|---|---|---|---|---|---|
| 1 | `amap/keys.toml` | `Api` | `keys/amap/keys.toml#Api` | literal | 32 |
| 2 | `bugzilla/api_key.txt` | `api_key` | `keys/bugzilla/api_key.txt#api_key` | literal | 40 |
| 3 | `dsh/dida-mcp-token.json` | `access_token` | `keys/dsh/dida-mcp-token.json#access_token` | literal | 36 |
| 4 | `dsh/dsh-credentials.yaml` | `secret` | `keys/dsh/dsh-credentials.yaml#secret` | literal | 43 |
| 5 | `dsh/dsh-credentials.yaml` | `DEEPSEEK_API_KEY` | `keys/dsh/dsh-credentials.yaml#DEEPSEEK_API_KEY` | literal | 35 |
| 6 | `dsh/dsh-credentials.yaml` | `DSH_WEIXIN_BOT_TOKEN_B744C185BF78F3C8EE533733` | `keys/dsh/dsh-credentials.yaml#DSH_WEIXIN_BOT_TOKEN_B744C185BF78F3C8EE533733` | literal | 58 |
| 7 | `dsh/dsh-settings.yaml` | `credential` | `keys/dsh/dsh-settings.yaml#credential` | literal | 35 |
| 8 | `dsh/easytier-mac-config.toml` | `network_identity.network_secret` | `keys/dsh/easytier-mac-config.toml#network_identity.network_secret` | literal | 8 |
| 9 | `dsh/hindsight-coding-agent.env` | `HINDSIGHT_API_LLM_3_API_KEY` | `keys/dsh/hindsight-coding-agent.env#HINDSIGHT_API_LLM_3_API_KEY` | literal | 35 |
| 10 | `dsh/hindsight-coding-agent.env` | `HINDSIGHT_API_REFLECT_LLM_API_KEY` | `keys/dsh/hindsight-coding-agent.env#HINDSIGHT_API_REFLECT_LLM_API_KEY` | literal | 35 |
| 11 | `dsh/hindsight-coding-agent.env` | `HINDSIGHT_API_CONSOLIDATION_LLM_API_KEY` | `keys/dsh/hindsight-coding-agent.env#HINDSIGHT_API_CONSOLIDATION_LLM_API_KEY` | literal | 35 |
| 12 | `dsh/ollama-id_ed25519` | `private_key` | `keys/dsh/ollama-id_ed25519#private_key` | base64 | 386 |
| 13 | `dsh/shell-secrets.env` | `MINERU_API_KEY` | `keys/dsh/shell-secrets.env#MINERU_API_KEY` | literal | 51 |
| 14 | `dsh/shell-secrets.env` | `HINDSIGHT_API_LLM_API_KEY` | `keys/dsh/shell-secrets.env#HINDSIGHT_API_LLM_API_KEY` | literal | 35 |
| 15 | `easytier/easytier.toml` | `network_secret` | `keys/easytier/easytier.toml#network_secret` | literal | 7 |
| 16 | `ecas/mqtt.toml` | `password` | `keys/ecas/mqtt.toml#password` | literal | 32 |
| 17 | `ecas/mqtt.toml` | `password_back` | `keys/ecas/mqtt.toml#password_back` | literal | 17 |
| 18 | `ecas/mqtt.toml` | `monitor_password` | `keys/ecas/mqtt.toml#monitor_password` | literal | 32 |
| 19 | `ecas/mqtt.toml` | `admin_password` | `keys/ecas/mqtt.toml#admin_password` | literal | 32 |
| 20 | `ecas/postgres.toml` | `password` | `keys/ecas/postgres.toml#password` | literal | 24 |
| 21 | `ecas/ubuntu-test.toml` | `pg_password` | `keys/ecas/ubuntu-test.toml#pg_password` | literal | 32 |
| 22 | `ecas/ubuntu-test.toml` | `auth_token` | `keys/ecas/ubuntu-test.toml#auth_token` | literal | 43 |
| 23 | `ecas/web.toml` | `web.auth_token` | `keys/ecas/web.toml#web.auth_token` | literal | 43 |
| 24 | `ssh/ssh.toml` | `Windows_test_` | `keys/ssh/ssh.toml#Windows_test_` | literal | 8 |
| 25 | `ssh/ssh.toml` | `ubuntu_Super_Server` | `keys/ssh/ssh.toml#ubuntu_Super_Server` | literal | 8 |
| 26 | `ssh/ssh.toml` | `ubuntu_Super_Server_user` | `keys/ssh/ssh.toml#ubuntu_Super_Server_user` | literal | 6 |
| 27 | `stripe/stripe_backup_code.txt` | `stripe_backup_code` | `keys/stripe/stripe_backup_code.txt#stripe_backup_code` | base64 | 219 |

`aegis/aegis-export-20260905-212005.json`、`dsh/remote-web-ui-devices.json`、`dsh/zshrc-pre-keys-migration.bak` 为 `blob` ⇒ **无字段级条目**（前两者的秘密是加密块/设备令牌哈希，后者是历史 zshrc）。

### 3.3 已知限制（下次改动前先看这里）

* **嵌套 YAML 的字段名取叶子键、不带路径**：`dsh/dsh-settings.yaml` 的 `credential` 实际在 `vision-toolkit.provider.credential` 下，存的名字就是 `credential`。同名叶子在不同分支会撞名（本卷暂无）。TOML 走 `tomllib`，名字自带节路径（如 `network_identity.network_secret`）。
* **非标准 TOML**：`amap/keys.toml` 是单行 `Api=<值>`（`tomllib` 会报 `TOMLDecodeError: Expected newline or end of document after a statement`）⇒ 解析器有「单行键值」退化分支。
* **长度阈值**：`MIN_LEN=6`。7 字符的 `easytier/easytier.toml#network_secret` 是真凭据（阈值曾设 8 把它漏掉）；6 字符的 `ollama` 占位由占位符表兜住，别把占位符表删了。
* **字段值会去引号**：`export MINERU_API_KEY="…"` 存的是去引号后的 51 字节（shell 语义），不是带引号的 53 字节。
* **会话级秘密不进钥匙串**：`dsh/remote-web-ui-devices.json` 只有设备令牌哈希与时间戳，没有可复用的秘密。

## 4. 工具与文件

| 用途 | 路径 |
|---|---|
| 镜像工具 | `~/.files/dsh/bin/cred-keys-volume-sync.sh`（`list` / `check` / `sync` / `get` / `restore`） |
| 字段解析器（TOML/JSON/YAML/ENV/单值；只输出名字与长度，值经 stdout） | `~/.files/dsh/bin/keys-volume-fields.py` |
| 收录清单（行格式 `<相对路径> [\| policy=secrets\|all\|blob] [\| key=<单值字段名>]`，可注释） | `~/.files/dsh/keys-volume-keychain.list`（600） |
| 状态清单（只记服务名/编码/分片/字节/mtime/字段名，**不记值、不记值的摘要**） | `~/.files/dsh/keys-volume-keychain.json`（600） |
| 卷内文件 ⇄ 钥匙串 的个人那套 | `~/.files/dsh/bin/cred-keys-sync.sh` + **`/Volumes/keys/.keychain-sync.json`**（卷根，600；只记元数据） |

```bash
S=~/.files/dsh/bin/cred-keys-volume-sync.sh
bash $S list                       # 对应关系与两侧状态（19 项 + 每项字段名，不含值）
bash $S check                      # 只读核对：整块与字段级都比对（卷未挂载也能核对钥匙串侧）
bash $S sync                       # 新增/修改凭据后补写或更新（幂等）
bash $S get ecas/mqtt.toml password         # 统一键值对取值（打印值；值来自钥匙串）
bash $S get ecas/mqtt.toml password --len   # 只打印长度（不想让值出现在终端/日志时用）
bash $S restore ecas/mqtt.toml ~/mqtt.toml  # 卷丢失时逐字节还原（默认 /tmp/<名字>，600）
bash $S paths                      # 只打印清单里的相对路径（供脚本比对，不带 policy/key）
```

## 5. 落地细节（为什么这样存）

* **值一律不进 argv**：写入走 `security -i`（值经 stdin，`-w "$2"` 只出现 security 自己的命令行）读取走 `security find-generic-password -w` 并只放在 shell 变量里；输出只打状态与字节数。
* **`security -i` 单行上限 ≈4044 字符，超限会静默截断**（实测 2000/4000 无损，6000+ 只存 4044 且 rc≠0）⇒ 分片大小取 3600，且每次写入后立即回读比对，截断当场失败。
* **编码按原始字节**：`literal` 仅用于「单行 + 纯可打印 ASCII + 不含 `"` 与 `\` + 无尾换行」；其余 `base64`；载荷超 3600 ⇒ `gzip -9nc | base64` 并分片。字段值含空格或 `$` 仍可 `literal`（`security -i` 的 heredoc 展开不会被二次解析，已实测）。
* 2026-09-27 修掉两个「尾换行被吃」的同类 bug：① `payload_of` 原用 `$(cat file)` ⇒ 以换行结尾的文件镜像值少一个尾换行；② `restore` 原用 `$(...)` 承接解码结果 ⇒ 恢复出来少一个字节。现在两端都按原始字节流处理，实测 19/19 逐字节一致。
* **两个 python 交互坑**（都踩过，代码里已留注释）：① `python3 -` 的脚本本身占用 stdin ⇒ 需要读 stdin 的函数不能这样写（`json.load(sys.stdin)` 会报 `JSONDecodeError: Expecting value: line 1 column 1 (char 0)`），改成 argv 传；② 状态清单是 `items` 嵌套结构，读写必须走 `mf["items"]`。
* **清单行不是裸路径**：`<相对路径> | policy=… | key=…`。任何「拿清单原文当路径列表」的比对都会把带标注的行当成缺失 ⇒ 统一用 `cred-keys-volume-sync.sh paths`（2026-09-27 每日检查曾因此把 7 个已镜像文件误报成「未镜像」）。
* **纯数字后缀是分片号**：`keys/<R>#1` 是整份文件的第 1 片，字段名不会长成纯数字 ⇒ 统计字段时必须排除 `^[0-9]+$`。
* **权限**：清单文件 600；钥匙串条目的访问控制只授 `/usr/bin/security`；写入与读取都需完整磁盘访问（默认沙箱会报 `Operation not permitted`）。

## 6. 验证记录（2026-09-27）

* 整份文件还原演练：19 项全部 `restore <R> /dev/stdout | cmp - 原文件` 逐字节一致 ✅
* 字段级比对：`check` ⇒ `全部一致：19 项（含字段级键值对）` ✅
* **独立交叉核验 27/27**（刻意不用解析器：TOML 用 `awk -F'"'`、ENV 用 `sed`、JSON 用一行 python、单值文件用 `head -1`/`cmp`，只输出 ✓/✗，不打印任何值）✅
* 反向演练：删掉一条钥匙串条目 ⇒ `check` 报缺并退出码 1；`sync` 补回 ⇒ 0 ✅

---

生成时间：2026-09-27 12:20 ｜ 生成方式：读 `keys-volume-keychain.json` 与卷内文件（清单只含元数据，文档不含任何密钥值）
