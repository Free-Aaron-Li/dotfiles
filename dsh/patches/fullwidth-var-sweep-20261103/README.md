# 全角邻近变量（fullwidth-adjacent $VAR）全库修复 — 2026-11-03

## 现象
先生执行 `dsh-web-restart.sh` 时脚本当场退出：
```
/Users/lijc/.files/dsh/bin/dsh-web-restart.sh: line 26: CODE\xef: unbound variable
```
（`\xef` 是全角逗号「，」的首字节）

## 根因
bash 在 UTF-8 locale 下按字节切分词法：`$CODE，` 中「，」的首字节 EF 属于
变量名允许的字节范围之外的扩展判定，被并入变量名 ⇒ 变量名变成 `CODE\xef` ⇒
`set -u` 视为未定义并 fatal。写成 `${CODE}，` 即可。

为什么长期没炸：launchd 拉起的脚本环境常是 C locale，此时不会粘连；只有交互终端 /
DSH 工具 shell（UTF-8）才触发 ⇒ 同类写法在作业里潜伏、在先生手上爆。

## 修复
`~/.files/dsh/bin/lib/lint-fullwidth-var.py`（新）：
- 正则 `\$([A-Za-z_][A-Za-z0-9_]*)(?=[^\x00-\x7f])`
- 默认扫 `~/.files/dsh/bin`、`~/.local/bin`、`~/.files/dsh/tests` 的活动脚本（跳过 `*.bak-*`/`*.orig`/`*.new`）
- `--fix` 就地改成 `${VAR}`（语义等价），每文件先备份 `.bak-<时间戳>`

本次执行：**31 个脚本 / 110 处**，清单见 `fixed-files.txt`，备份后缀 `.bak-20261103-101748`。

## 验证
- 复扫 0 处；31 个文件 `bash -n` / `zsh -n` 全过
- 原崩行单测：旧写法 `LANG=en_US.UTF-8 bash -c 'set -u; …$CODE，…'` → RC=127 且报
  `CODE\uFFFD: unbound variable`；新写法 RC=0
- 回归全绿：dp-offline 25/0、preflight 16/0、route-day-probe 24/0、fan-temp-watch 30/0、
  lint-fullwidth 9/0
- 审计：#7（2026-11.log）

## 常驻使用
```bash
python3 ~/.files/dsh/bin/lib/lint-fullwidth-var.py          # 体检（有命中 exit 1）
python3 ~/.files/dsh/bin/lib/lint-fullwidth-var.py --fix    # 修复
/bin/bash ~/.files/dsh/tests/lint-fullwidth-var-test.sh     # 回归
```
写新脚本时纪律：**中文标点紧邻变量一律加花括号**。

## 回滚
```bash
cd ~/.files/dsh
for b in $(find . -name '*.bak-20261103-101748'); do cp -p "$b" "${b%.bak-20261103-101748}"; done
```

## 常驻化（2026-11-03 先生令「按照建议修改」）
1. **接进每日巡检**：`daily-routine-check.sh` 新增第 7b 段 ——
   - 命中 ⇒ `~/.dsh/daily-routine.md` 写 ❌ 行 + 前 6 条明细 + `notify.sh warn`（persona kagemusha）
   - 干净 ⇒ 写 ✅ 行（不播报，避免噪音）
   - lint 未安装 ⇒ 写 ⏭️ 行
   实测：健康分支 `- ✅ 脚本体检：0 处全角邻近变量`；命中分支（stub 夹具）正确解析
   `合计：… 中 1 处` 并列出明细。
2. **写进全局规则**：`~/.dsh/AGENTS.md` §4 两条 ——
   - 「2026-11-03 启动链加固＝红线唯一例外（先生批准）」：允许改 `dsh-web.sh` / `lib/dsh-web-guard.sh` /
     `lib/dsh-web-preflight.sh`，前提＝留档 + 回归全绿 + 审计 + 播报，且起停语义仍不动。
   - 「2026-11-03 写脚本纪律（全角邻近变量）」：中文标点紧邻变量必须写 `${VAR}，`，并指明 lint 入口。
   - 顺带修正 `dp-offline-test.sh` 断言数 **18/0 → 25/0**（旧数字失真）。
   - 文件体积 25192 → 26457 B（注入上限 65229 B，余量充足）。
