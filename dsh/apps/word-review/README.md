# Word Review（英语复习玻璃弹窗）

先生 2026-10-12 令建立。**双击即复习**：App 启动时先自跑一遍
`~/.files/dsh/bin/english-daily.sh --prepare`（同步 Easydict 收藏 → 消费上次作答 → 重算到期），
再读 `~/env/learning/vocab/review-today.json` 出题。

## 键位

| 键 | 作用 |
|---|---|
| `空格` | 翻面（正面单词 + 音标，翻面中文释义 + 出处） |
| `↑` / `k` | 认识（推 D+3 / D+10，答对 3 次毕业） |
| `↓` / `j` | 不认识（排到本轮末尾，一词只重排一次；阶段不推进） |
| `→` / `←` | 兼容旧习惯，等同 `↑` / `↓` |
| `Esc` | 退出（已答的保留，未答的明天继续） |

**`j` / `k` 默认不上屏**（先生 2026-10-12 令）；想让它们出现在键帽上，启动时带环境变量
`WORD_REVIEW_SHOW_VIM=1`（`open -a` 场景用 `env WORD_REVIEW_SHOW_VIM=1 ~/Applications/"Word Review.app"/Contents/MacOS/WordReview`）。

每答一题立刻把 `{"ts","date","word","result"}` 追加到 `~/env/learning/vocab/review-results.jsonl`。
只读 Easydict，不写回 —— 收藏的唯一入口永远是 Easydict 本身。

## 构建

```bash
cd ~/.files/dsh/apps/word-review
swiftc -O -framework AppKit -o /tmp/WordReview.new main.swift     # 0 警告
pkill -f "Word Review.app/Contents/MacOS/WordReview"
cp /tmp/WordReview.new ~/Applications/"Word Review.app"/Contents/MacOS/WordReview
codesign --force --deep --sign - ~/Applications/"Word Review.app"
```

窗口 borderless、`LSUIElement=true`（不进 Dock）；尺寸/材质见下面「版面 v2」节（460×300 圆角 16 已被取代）。**不要用 `screencapture` 验证**：屏幕录制权限未授，会报
`could not create image from rect`；改以 `pgrep` + 先生肉眼确认。

## 定时

`~/Library/LaunchAgents/com.user.english-daily.plist` → 每日 21:40 经 `job-run.sh` 跑
`english-daily.sh --open`（无到期词则不弹窗）；日志 `~/.dsh/logs/english-daily.log`。

## 版面 v2（2026-10-12 先生「更精致漂亮些」后重做）

- 画布 **520 × 360**、圆角 **22**、`NSVisualEffectView(.hudWindow)` 玻璃 + 顶部高光 + 1px 内描边。
- 顶部**品牌行**（`WORD REVIEW` 加字距）+ 右侧等宽数字 `1 / 2`；其下**细进度条**（系统强调色，9 帧缓动）。
- 正中 44pt 单词（−1.8% 字距）/ 等宽 IPA；翻面后单词降到 30pt、释义 24pt 淡入（交叉淡入 0.10s→0.20s）。
- 正面留白处有极淡的「空格 看释义」占位；底部**键帽**（`space 翻面` / `↑ 认识` / `↓ 不认识` / `esc 退出`）+ 分隔线。
- 启动有 0.26s 淡入上浮；答题时进度条缓动推进。

### 目检（本机 screencapture 被 TCC 拒绝，改用 App 自绘）

```bash
swiftc -O -o /tmp/wr/WordReview ~/.files/dsh/apps/word-review/main.swift -framework AppKit
WORD_REVIEW_DUMP=/tmp/wr /tmp/wr/WordReview      # 出 01-front / 02-back / 03-next / 04-done 的 png+pdf
```

坑：**`attributedStringValue` 会忽略 `NSTextField.alignment`** —— 大字必须自带 `NSMutableParagraphStyle(alignment:.center)`，否则变左对齐。

## 坑（2026-10-12 先生实测）

- **完成页按 Esc 没反应**：根因是 `onKey` 开头的 `guard index < queue.count` 排在 Esc 分支之前，
  完成页（`index == queue.count`）时 Esc 直接 `return false` 漏给系统。现已把键位分发抽成纯函数
  `keyAction(_:deckExhausted:)`，**Esc 永远第一优先**。
- 回归护栏：`WORD_REVIEW_SELFTEST=1 <二进制>` 会打印 2 × 9 的键位动作表，断言
  「Esc 在题单答完后仍 → quit」「其余键在答完后一律 → none」，末行 `SELFTEST=PASS` 才算过。
- 演示模式：`WORD_REVIEW_DEMO=1` 用内置 5 张示例牌，**不写任何数据**、结束页不自动关闭（Esc 才退）。

## 版面 v2.1 · 暖色提示 + emoji（先生 2026-10-12 令：「上下不用换符号，可以适当修改样式暖色提示，合理利用emoji」）

- **调色板**（定义在 `CHIPS` 之前，Swift 顶层 `let` 按顺序初始化，顺序不能调）：
  `WARM_GREEN (0.64,0.88,0.65)` = 认识 · `WARM_ORANGE (0.98,0.68,0.38)` = 不认识 ·
  `WARM_AMBER (0.97,0.80,0.47)` = 提示与进度条。
- **键帽按语义上暖色**：`Chip` 加 `var tint: NSColor?`，↑ 键帽 = 绿底 0.17 + 绿边 0.42 + 绿字，
  ↓ 键帽 = 橘底/橘边/橘字；`space`/`esc` 保持中性（不加 tint）。宽度仍按同字号量，颜色不影响排版。
- **进度条**：轨道 `WARM_AMBER α0.20`，填充改为 `NSGradient(WARM_AMBER → WARM_ORANGE)` 水平渐变；
  分隔线 `WARM_AMBER α0.10`。
- **emoji（只用在提示/状态，不碰锁定的键位）**：正面占位 `💡 空格 看释义`（暖琥珀 α0.46）·
  出处行 `📖 <source>` · 完成页 `🎉 本轮完成` / 空题单 `🌙 今天没有要复习的词` ·
  `👍 认识 x / y　·　🌙 不认识的已顺延到明天` · `✅ 结果已写回 …` · 演示 `🧪 演示模式 · 未写入任何数据`。
- **预览截图时序坑**：完成页进度条是 Timer 补间，`finish()` 后立刻 `capture` 只能截到半格 ⇒
  `dumpAll` 在截 `04-done` 前先 `RunLoop.current.run(until: +0.35s)` 让补间跑完（`Thread.sleep` 无效，
  Timer 需要 runloop 转）。
- 预览图：`preview/01-front.png`（正面·暖键帽+💡）· `02-back.png`（翻面·📖）· `03-done.png`（完成页）·
  `04-vim-chips.png`（`WORD_REVIEW_SHOW_VIM=1` 的 6 键帽）。

## 应用图标（2026-10-12）

- **设计**：暖琥珀→暖橘竖直渐变圆角方（占画布 80.4%，圆角 22.45%，对齐 macOS 图标网格）+ 顶部高光 +
  两张叠放的玻璃卡片 + 深暖棕圆体 `A`（正是 App 内的暖色板：`TOP (0.996,0.845,0.520)`、
  `BOT (0.930,0.530,0.205)`、`INK (0.325,0.180,0.055)`）。
- **生成器**：`make-icon.swift`（纯 AppKit，无第三方依赖；改字形只需改里面 `NSAttributedString(string: "A")`）。
  重建：
  ```bash
  swiftc -O -o /tmp/make-icon ~/.files/dsh/apps/word-review/make-icon.swift -framework AppKit
  /tmp/make-icon ~/.files/dsh/apps/word-review/icon          # 生成 icon/WordReview.iconset + 预览图
  iconutil -c icns ~/.files/dsh/apps/word-review/icon/WordReview.iconset \
           -o ~/.files/dsh/apps/word-review/icon/WordReview.icns
  cp ~/.files/dsh/apps/word-review/icon/WordReview.icns \
     ~/Applications/"Word Review.app"/Contents/Resources/WordReview.icns
  ```
- **bundle 绑定**：`Info.plist` 加 `CFBundleIconFile = WordReview`（`plistlib` 写入），随后
  `codesign --force --deep --sign -` + `touch` + `lsregister -f` 刷新图标缓存。
- **验证口径（不依赖截图权限）**：`sips -g pixelWidth` 读 icns（1024×1024）+ 小程序调
  `NSWorkspace.shared.icon(forFile:)` 落盘 PNG —— 后者就是 Finder/Spotlight 实际显示的图标。
  ⚠️ `qlmanage -t` 在本机沙箱内取不到东西，不要用它判成败。
- 产物：`icon/WordReview.icns`（265KB，含 16→1024 十档）、`icon/icon-preview-{32,128,1024}.png`。
