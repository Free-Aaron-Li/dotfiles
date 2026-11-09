# Daily Deck · 每日打卡（单词复习 + 高性价比指南）

一个无边框玻璃小窗的每日打卡 App，两面：

| 面 | 内容 | 数据来源 |
|---|---|---|
| 📚 单词复习 | Easydict 收藏的英文生词，三次接触法 D+1 / D+3 / D+10 | `~/env/learning/vocab/review-today.json` |
| 🧭 高性价比指南 | 《高性价比人生指南》条目（先学 → 标懂没懂 → 复习池按次回顾） | `~/env/life/guide/guide-today.json` |

首页两格选面；`Esc` 永远回上一层（在首页才退出）。

## 键位

| 键 | 首页 | 单词 | 指南 |
|---|---|---|---|
| `空格` | 进入选中的那格 | 翻面 / 看释义 | 翻页（题目 → 说人话/成本 → 收益 → 来源 → 备注 → 回到题目） |
| `↑` 或 `k` | 选上一格 | 不认识 | 没懂 |
| `↓` 或 `j` | 选下一格 | 认识 | 懂了 |
| `Esc` | 退出 | 返回首页 | 返回首页 |
| `→` | 选下一格 | 认识（兼容） | 懂了（兼容） |
| `←` | 选上一格 | 不认识（兼容） | 没懂（兼容） |

**方向口径（先生 2026-10-12 定）**：上/左 = 没懂（不前进），下/右 = 懂了（前进）；与 vim 的 `j` 向下、`k` 向上一致。

`k` / `j` 是 vim 习惯，默认**不上屏**（键帽只显示 ↑ ↓）；要显示设 `DAILY_DECK_SHOW_VIM=1`。

「没懂 / 不认识」不回炉到当天末尾，而是**顺延到次日**：单词侧 `nextDue=次日`；指南侧学习池条目次日再出、复习池条目停在原档。

## 构建与安装

```bash
mkdir -p /tmp/dd-build
swiftc -O -o /tmp/dd-build/DailyDeck ~/.files/dsh/apps/daily-deck/main.swift -framework AppKit
cp /tmp/dd-build/DailyDeck ~/Applications/"Daily Deck.app"/Contents/MacOS/DailyDeck
codesign --force --deep --sign - ~/Applications/"Daily Deck.app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f ~/Applications/"Daily Deck.app"
```

图标（改字形只动 `make-icon.swift` 的 `LETTER` 一行）：

```bash
swiftc -O -o /tmp/dd-icon/make-icon ~/.files/dsh/apps/daily-deck/make-icon.swift -framework AppKit
/tmp/dd-icon/make-icon
iconutil -c icns ~/.files/dsh/apps/daily-deck/icon/DailyDeck.iconset -o ~/.files/dsh/apps/daily-deck/icon/DailyDeck.icns
cp ~/.files/dsh/apps/daily-deck/icon/DailyDeck.icns ~/Applications/"Daily Deck.app"/Contents/Resources/
codesign --force --deep --sign - ~/Applications/"Daily Deck.app" && touch ~/Applications/"Daily Deck.app"
```

## 环境变量

| 变量 | 作用 |
|---|---|
| `DAILY_DECK_DEMO=1` | 用内置演示牌组（5 词 + 2 条指南），跳过刷新、**不写任何作答** |
| `DAILY_DECK_DUMP=<目录>` | 自绘目检：渲染 `01-home` … `08-guide-deep` 的 PNG + PDF 后退出；真实题单为空时自动用演示数据兜底 |
| `DAILY_DECK_SELFTEST=1` | 打印键位动作表并断言，末行 `SELFTEST=PASS` |
| `DAILY_DECK_SHOW_VIM=1` | 键帽上显示 `k ↑` / `j ↓` |

目检图归档在 `preview/`。**注意**：本机 `screencapture` 与 System Events 都被 TCC 拒（`could not create image from rect`），验证界面只能走 `DAILY_DECK_DUMP` 这条自绘通路，不要用截图。

演示模式启动（`open` 传不了环境变量）：

```bash
nohup env DAILY_DECK_DEMO=1 ~/Applications/"Daily Deck.app"/Contents/MacOS/DailyDeck >/dev/null 2>&1 &
```

## 数据流

```
Easydict 收藏 ──> english-daily.sh --prepare ──> vocab/review-today.json ─┐
                                                                          ├─> Daily Deck 读
书仓库 book/*.md ──> guide/sync.py ──> guide-items.json ──> deck.py ──────┘
                                                                          │
                           App 作答（↑/↓）──> review-results.jsonl ────────┘
                           （单词侧 vocab/、指南侧 guide/ 各一份）
```

App 启动时自调两侧的 `--prepare`（静默刷新题单，不播报不弹窗）。

## 定时

`~/Library/LaunchAgents/com.user.daily-deck.plist`，每日 **21:40** 经 `lib/job-run.sh` 跑
`~/.files/dsh/bin/daily-deck-daily.sh`：刷新两侧题单 → 合并**一条**通知 → 任一侧有卡就弹窗。
日志 `~/.dsh/logs/daily-deck.log`。旧的 `com.user.english-daily` 作业已退役
（plist 移到 `~/.files/dsh/launchd-retired/`）。

```bash
bash ~/.files/dsh/bin/daily-deck-daily.sh --dry        # 只刷新 + 打印
bash ~/.files/dsh/bin/daily-deck-daily.sh --no-open    # 刷新 + 播报，不弹窗
bash ~/.files/dsh/bin/daily-deck-daily.sh --audit      # 额外跑两侧审计
```

窗口本身是 `LSUIElement`（不进 Dock、不进 Cmd+Tab）；桌面快捷方式 `~/Desktop/Daily Deck.app`。

## 踩过的坑

- **`attributedStringValue` 会忽略 `NSTextField.alignment`**：加负字距必须自带 `NSMutableParagraphStyle(alignment:)`，否则整行左对齐。
- **label 文字在 frame 内是顶对齐**：位置要靠 frame 反推，别指望垂直居中。
- **`Timer.scheduledTimer(withTimeInterval:repeats:block:)` 现在是 `@Sendable (Timer) -> Void`（单参数）**：老写法 `{ t, _ in }` 直接编译失败；进度条补间改用 `target/selector` 形式。
- **`main.swift` 里类型声明不能写在顶层语句之后**：`KeyCatcher` 必须挪到 `app.run()` 之前。
- **退出键曾被守卫吞掉**：键位分发抽成纯函数 `keyAction(_:screen:hasCard:)` 后用 `DAILY_DECK_SELFTEST=1` 兜住（21 条断言）。
- 目检图里进度条补间要有 `RunLoop` 转一圈才截得到终值，否则只截到半格。

## 文件

| 文件 | 说明 |
|---|---|
| `main.swift` | 全部界面与逻辑（约 960 行，单文件，无第三方依赖） |
| `make-icon.swift` | 图标生成器（纯 AppKit） |
| `icon/` | `DailyDeck.iconset/`、`DailyDeck.icns`、三张预览图 |
| `preview/` | 界面目检图（8 张，真实题单为空时是演示数据） |
