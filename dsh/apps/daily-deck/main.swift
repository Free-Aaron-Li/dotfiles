// Daily Deck — 每日打卡（单词复习 + 高性价比指南）
//   首页两格：📚 单词复习 / 🧭 高性价比指南
//   单词：空格翻面 · ↑(k) 不认识 · ↓(j) 认识 · Esc 返回上一层
//   指南：空格 翻页（题目 → 说人话/成本 → 收益 → 来源 → 备注）· ↑(k) 没懂 · ↓(j) 懂了 · Esc 返回上一层
//   方向口径（先生 2026-10-12 定）：**上/左 = 没懂（不前进）· 下/右 = 懂了（前进）**，与 vim 的 j 向下、k 向上一致
//   键位规则抽成纯函数 keyAction()，可用 DAILY_DECK_SELFTEST=1 自检
//   自绘目检：DAILY_DECK_DUMP=<目录> 渲染 01-home … 08-guide-deep 的 PNG+PDF
//   演示数据：DAILY_DECK_DEMO=1（不读真实题单、不写任何数据）
import AppKit

// ── 路径与开关 ────────────────────────────────────────────────────────────
let HOME = NSHomeDirectory()
let VOCAB = "\(HOME)/env/learning/vocab"
let GUIDE = "\(HOME)/env/life/guide"
let WORD_TODAY = "\(VOCAB)/review-today.json"
let WORD_RESULTS = "\(VOCAB)/review-results.jsonl"
let GUIDE_TODAY = "\(GUIDE)/guide-today.json"
let GUIDE_RESULTS = "\(GUIDE)/review-results.jsonl"
let WORD_SCRIPT = "\(HOME)/.files/dsh/bin/english-daily.sh"
let GUIDE_SCRIPT = "\(HOME)/.files/dsh/bin/guide-daily.sh"

let ENV = ProcessInfo.processInfo.environment
let DEMO = ENV["DAILY_DECK_DEMO"] == "1"
let DUMP = ENV["DAILY_DECK_DUMP"]
let SHOW_VIM = ENV["DAILY_DECK_SHOW_VIM"] == "1"
let SELFTEST = ENV["DAILY_DECK_SELFTEST"] == "1"

// ── 版面常量（pt，原点在左下）────────────────────────────────────────────
let W: CGFloat = 520, H: CGFloat = 360, PAD: CGFloat = 34, RADIUS: CGFloat = 22
let STATUS_Y: CGFloat = H - 36                 // 品牌行
let BAR_Y: CGFloat = H - 52, BAR_H: CGFloat = 3.5
let TAG_Y: CGFloat = 286, TAG_H: CGFloat = 20  // 小标签行（第 N 节 / 说人话 / 收益）
let TITLE_Y: CGFloat = 132, TITLE_H: CGFloat = 140  // 大标题（指南正面）
let BODY_Y: CGFloat = 122, BODY_H: CGFloat = 152    // 正文块
let LINE_Y: CGFloat = 96, LINE_H: CGFloat = 22      // 强调行（成本 / 提示）
let FOOT_Y: CGFloat = 72, FOOT_H: CGFloat = 18      // 脚注行（要点 / 页码）
let DIV_Y: CGFloat = 56
let CHIP_Y: CGFloat = 20, CHIP_H: CGFloat = 22

let INK1 = NSColor(calibratedWhite: 0.97, alpha: 1)
let INK2 = NSColor(calibratedWhite: 0.58, alpha: 1)
let INK3 = NSColor(calibratedWhite: 0.40, alpha: 1)
let WARM_GREEN = NSColor(srgbRed: 0.64, green: 0.88, blue: 0.65, alpha: 1)
let WARM_ORANGE = NSColor(srgbRed: 0.98, green: 0.68, blue: 0.38, alpha: 1)
let WARM_AMBER = NSColor(srgbRed: 0.97, green: 0.80, blue: 0.47, alpha: 1)
let GUIDE_TEAL = NSColor(srgbRed: 0.62, green: 0.88, blue: 0.80, alpha: 1)

struct Chip { let key: String; let label: String; var tint: NSColor? = nil }

let CHIPS_WORD = [Chip(key: "space", label: "翻面"),
                  Chip(key: "↑", label: "不认识", tint: WARM_ORANGE),
                  Chip(key: "↓", label: "认识", tint: WARM_GREEN),
                  Chip(key: "esc", label: "返回")]
let CHIPS_WORD_VIM = [Chip(key: "space", label: "翻面"),
                      Chip(key: "k ↑", label: "不认识", tint: WARM_ORANGE),
                      Chip(key: "j ↓", label: "认识", tint: WARM_GREEN),
                      Chip(key: "esc", label: "返回")]
let CHIPS_GUIDE = [Chip(key: "space", label: "翻页"),
                   Chip(key: "↑", label: "没懂", tint: WARM_ORANGE),
                   Chip(key: "↓", label: "懂了", tint: WARM_GREEN),
                   Chip(key: "esc", label: "返回")]
let CHIPS_GUIDE_VIM = [Chip(key: "space", label: "翻页"),
                       Chip(key: "k ↑", label: "没懂", tint: WARM_ORANGE),
                       Chip(key: "j ↓", label: "懂了", tint: WARM_GREEN),
                       Chip(key: "esc", label: "返回")]
let CHIPS_HOME = [Chip(key: "space", label: "进入"),
                  Chip(key: "← →", label: "选择"),
                  Chip(key: "esc", label: "退出")]

// ── 键位规则（纯函数，可自检）─────────────────────────────────────────────
func keyAction(_ code: UInt16, screen: String, hasCard: Bool) -> String {
    switch code {
    case 53:                                    // Esc：首页退出；卡片页一律回上一层
        return screen == "home" ? "quit" : "home"
    case 49:                                    // 空格
        return screen == "home" ? "enter" : "advance"
    case 36, 76:                                // Return / enter
        return screen == "home" ? "enter" : (hasCard ? "known" : "none")
    case 126, 40:                               // ↑ / k ＝ 向上 ＝ 没懂（不前进）
        return screen == "home" ? "prevTile" : (hasCard ? "unknown" : "none")
    case 125, 38:                               // ↓ / j ＝ 向下 ＝ 懂了（前进）
        return screen == "home" ? "nextTile" : (hasCard ? "known" : "none")
    case 123:                                   // ← ＝ 向左 ＝ 没懂（老键位兼容）
        return screen == "home" ? "prevTile" : (hasCard ? "unknown" : "none")
    case 124:                                   // → ＝ 向右 ＝ 懂了（老键位兼容）
        return screen == "home" ? "nextTile" : (hasCard ? "known" : "none")
    default:
        return "none"
    }
}

// ── 数据模型 ──────────────────────────────────────────────────────────────
struct WordCard: Decodable {
    let word: String
    let meaning: String?
    let phonetic: String?
    let source: String?
    let stage: Int?
}
struct WordPayload: Decodable {
    let date: String?
    let total: Int?
    let cards: [WordCard]
}
struct GuideCard: Decodable {
    let id: String
    let mode: String
    let sec: Int
    let secName: String
    let n: Int
    let title: String
    let costTags: [String: String]?
    let gainLevel: String
    let caliber: String
    let ratio: String
    let cost: String
    let human: String
    let gain: String
    let grade: String
    let dispute: Bool
    let sources: [String]
    let note: String
    let url: String
    let stage: Int
    let learnedOn: String?
}
struct GuideStats: Decodable {
    let total: Int
    let introduced: Int
    let learning: Int
    let reviewing: Int
    let graduated: Int
    let remaining: Int
}
struct GuidePayload: Decodable {
    let date: String
    let learn: Int
    let review: Int
    let backlog: Int
    let total: Int
    let stats: GuideStats
    let cards: [GuideCard]
}

// ── 字体/控件助手 ─────────────────────────────────────────────────────────
func sysFont(_ size: CGFloat, _ weight: NSFont.Weight, rounded: Bool = false) -> NSFont {
    let base = NSFont.systemFont(ofSize: size, weight: weight)
    guard rounded, let d = base.fontDescriptor.withDesign(.rounded) else { return base }
    return NSFont(descriptor: d, size: size) ?? base
}
func monoFont(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
    NSFont.monospacedSystemFont(ofSize: size, weight: weight)
}
func mkLabel(_ size: CGFloat, _ weight: NSFont.Weight, _ alpha: CGFloat,
             _ align: NSTextAlignment = .center, rounded: Bool = false) -> NSTextField {
    let l = NSTextField(labelWithString: "")
    l.font = rounded ? sysFont(size, weight, rounded: true) : sysFont(size, weight)
    l.textColor = NSColor.labelColor.withAlphaComponent(alpha)
    l.alignment = align
    l.lineBreakMode = .byWordWrapping
    l.maximumNumberOfLines = 0
    return l
}
func style(_ l: NSTextField, _ text: String, _ color: NSColor, size: CGFloat? = nil) {
    let ps = NSMutableParagraphStyle()
    ps.alignment = l.alignment
    ps.lineBreakMode = .byWordWrapping
    var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: color, .paragraphStyle: ps]
    if let s = size { attrs[.font] = sysFont(s, .semibold) }
    l.attributedStringValue = NSAttributedString(string: text, attributes: attrs)
}

/// 正文/释义：带行距的富文本（NSTextField 默认行距偏挤）
func bodyStyle(_ l: NSTextField, _ text: String, font: NSFont, color: NSColor,
               align: NSTextAlignment, spacing: CGFloat = 3.5) {
    let ps = NSMutableParagraphStyle()
    ps.alignment = align
    ps.lineBreakMode = .byWordWrapping
    ps.lineSpacing = spacing
    l.attributedStringValue = NSAttributedString(string: text, attributes: [
        .font: font, .foregroundColor: color, .paragraphStyle: ps])
}

// ── 玻璃底 + 高光 + 内描边 ────────────────────────────────────────────────
final class SheenView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let r = NSRect(x: 0, y: bounds.midY, width: bounds.width, height: bounds.height - bounds.midY)
        let g = NSGradient(starting: NSColor(calibratedWhite: 1, alpha: 0.085),
                           ending: NSColor(calibratedWhite: 1, alpha: 0))!
        g.draw(in: r, angle: -90)
    }
}
final class BorderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75),
                             xRadius: RADIUS - 1, yRadius: RADIUS - 1)
        p.lineWidth = 1.5
        NSColor(calibratedWhite: 1, alpha: 0.13).setStroke()
        p.stroke()
    }
}

// ── 品牌行 / 进度条 / 分隔线 / 键帽 ───────────────────────────────────────
final class ChromeView: NSView {
    var brand = "DAILY DECK"
    var counter = ""
    var progress: CGFloat? = nil
    var chips: [Chip] = CHIPS_WORD
    var tint: NSColor = WARM_AMBER
    var tint2: NSColor = WARM_ORANGE
    private var shown: CGFloat = 0
    private var tweenFrom: CGFloat = 0
    private var tweenTo: CGFloat = 0
    private var tweenFrame = 0
    private var tweenTimer: Timer?

    func setProgress(_ v: CGFloat?, animated: Bool) {
        tweenTimer?.invalidate()
        tweenTimer = nil
        guard let v = v else { progress = nil; shown = 0; needsDisplay = true; return }
        progress = v
        guard animated else { shown = v; needsDisplay = true; return }
        tweenFrom = shown
        tweenTo = v
        tweenFrame = 0
        tweenTimer = Timer.scheduledTimer(timeInterval: 0.022, target: self,
                                          selector: #selector(tweenTick), userInfo: nil, repeats: true)
    }

    @objc private func tweenTick() {
        tweenFrame += 1
        let k = min(1, CGFloat(tweenFrame) / 9)
        shown = tweenFrom + (tweenTo - tweenFrom) * (1 - pow(1 - k, 3))
        needsDisplay = true
        if tweenFrame >= 9 { tweenTimer?.invalidate(); tweenTimer = nil; shown = tweenTo; needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        // 品牌
        let bs = NSAttributedString(string: brand, attributes: [
            .font: sysFont(11, .medium, rounded: true), .foregroundColor: INK2, .kern: 2.6])
        bs.draw(at: NSPoint(x: PAD, y: STATUS_Y + 2))
        // 计数
        if !counter.isEmpty {
            let cs = NSAttributedString(string: counter, attributes: [
                .font: monoFont(12, .medium), .foregroundColor: INK2])
            cs.draw(at: NSPoint(x: W - PAD - cs.size().width, y: STATUS_Y + 1))
        }
        // 进度条
        if progress != nil {
            let track = NSRect(x: PAD, y: BAR_Y, width: W - PAD * 2, height: BAR_H)
            tint.withAlphaComponent(0.20).setFill()
            NSBezierPath(roundedRect: track, xRadius: BAR_H / 2, yRadius: BAR_H / 2).fill()
            let w = max(0, track.width * shown)
            if w > 0.5 {
                let bar = NSRect(x: PAD, y: BAR_Y, width: w, height: BAR_H)
                NSGradient(colors: [tint, tint2])?.draw(in: bar, angle: 0)
            }
        }
        // 分隔线
        tint.withAlphaComponent(0.10).setFill()
        NSRect(x: PAD, y: DIV_Y, width: W - PAD * 2, height: 1).fill()
        // 键帽
        var x = PAD
        for c in chips {
            let keyStr = NSAttributedString(string: c.key, attributes: [
                .font: monoFont(11, .medium),
                .foregroundColor: c.tint ?? INK1])
            let labStr = NSAttributedString(string: c.label, attributes: [
                .font: sysFont(12, .regular),
                .foregroundColor: (c.tint ?? INK2).withAlphaComponent(c.tint == nil ? 1 : 0.88)])
            let kw = keyStr.size().width + 16, lw = labStr.size().width
            let cap = NSRect(x: x, y: CHIP_Y, width: kw, height: CHIP_H)
            let p = NSBezierPath(roundedRect: cap, xRadius: 6, yRadius: 6)
            (c.tint ?? NSColor(calibratedWhite: 1, alpha: 0.10)).withAlphaComponent(c.tint == nil ? 0.10 : 0.17).setFill()
            p.fill()
            (c.tint ?? NSColor(calibratedWhite: 1, alpha: 0.16)).withAlphaComponent(c.tint == nil ? 0.16 : 0.42).setStroke()
            p.lineWidth = 1
            p.stroke()
            keyStr.draw(at: NSPoint(x: cap.minX + 8, y: cap.minY + 5))
            labStr.draw(at: NSPoint(x: cap.maxX + 7, y: cap.minY + 4))
            x = cap.maxX + 7 + lw + 18
        }
    }
}

// ── 首页卡片格 ────────────────────────────────────────────────────────────
final class TileView: NSView {
    var emoji = "📚"
    var title = ""
    var subtitle = ""
    var detail = ""
    var tint: NSColor = WARM_AMBER
    var enabled = true
    var selected = false

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1, dy: 1)
        let p = NSBezierPath(roundedRect: r, xRadius: 16, yRadius: 16)
        let alpha: CGFloat = selected ? 0.17 : (enabled ? 0.08 : 0.04)
        (selected ? tint : NSColor(calibratedWhite: 1, alpha: 1)).withAlphaComponent(alpha).setFill()
        p.fill()
        (selected ? tint : NSColor(calibratedWhite: 1, alpha: 1))
            .withAlphaComponent(selected ? 0.55 : 0.12).setStroke()
        p.lineWidth = selected ? 1.6 : 1
        p.stroke()

        let cx = bounds.midX
        let e = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: 34)])
        e.draw(at: NSPoint(x: cx - e.size().width / 2, y: r.maxY - 58))
        let ts = NSAttributedString(string: title, attributes: [
            .font: sysFont(16, .semibold, rounded: true),
            .foregroundColor: enabled ? INK1 : INK3])
        ts.draw(at: NSPoint(x: cx - ts.size().width / 2, y: r.maxY - 98))
        let ss = NSAttributedString(string: subtitle, attributes: [
            .font: sysFont(13, .medium),
            .foregroundColor: enabled ? tint.withAlphaComponent(0.92) : INK3])
        ss.draw(at: NSPoint(x: cx - ss.size().width / 2, y: r.maxY - 124))
    }
}

// ── 主控制器 ──────────────────────────────────────────────────────────────
final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// 全键盘接线：无边框窗口没有默认第一响应者，用一个透明视图接 keyDown
final class KeyCatcher: NSView {
    weak var sink: AppDelegate?
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) { sink?.keyDown(event.keyCode) }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: KeyWindow!
    var root: NSView!
    var chrome: ChromeView!
    // 屏
    var screen = "home"
    // 首页
    var tiles: [TileView] = []
    var tileIndex = 0
    var tileFoot: NSTextField!
    // 单词
    var wordDeck: [WordCard] = []
    var wordIndex = 0
    var wordKnown = 0
    var wordFlipped = false
    var wordRequeued: [WordCard] = []
    var wordDate = ""
    // 指南
    var guideDeck: [GuideCard] = []
    var guideIndex = 0
    var guideKnown = 0
    var guideRequeued: [GuideCard] = []
    var guideDate = ""
    var guideStats: GuideStats?
    var gPage = 0
    var gPages: [(String, String)] = []      // (小节标题, 文本)
    // 控件
    var tag: NSTextField!
    var title: NSTextField!
    var body: NSTextField!
    var line: NSTextField!
    var foot: NSTextField!
    var closeTimer: Timer?

    // MARK: - 启动
    func applicationDidFinishLaunching(_ n: Notification) {
        if SELFTEST { runSelftest() }
        if DUMP == nil && !DEMO { prepareDecks() }
        loadAll()
        tileIndex = (wordDeck.isEmpty && !guideDeck.isEmpty) ? 1 : 0   // 默认落在有卡的一格
        build()
        if let dir = DUMP { dumpAll(to: dir); exit(0) }
        showScreen("home", animated: false)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 启动时自刷新两侧题单（不播报、不弹窗）
    func prepareDecks() {
        for script in [WORD_SCRIPT, GUIDE_SCRIPT] {
            guard FileManager.default.fileExists(atPath: script) else { continue }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [script, "--prepare"]
            p.environment = ["HOME": HOME, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"]
            p.standardOutput = Pipe(); p.standardError = Pipe()
            try? p.run()
            p.waitUntilExit()
        }
    }

    func loadAll() {
        if !DEMO {
            if let d = try? Data(contentsOf: URL(fileURLWithPath: WORD_TODAY)),
               let p = try? JSONDecoder().decode(WordPayload.self, from: d) {
                wordDeck = p.cards
                wordDate = p.date ?? ""
            }
            if let d = try? Data(contentsOf: URL(fileURLWithPath: GUIDE_TODAY)),
               let p = try? JSONDecoder().decode(GuidePayload.self, from: d) {
                guideDeck = p.cards
                guideDate = p.date
                guideStats = p.stats
            }
        }
        // 演示/目检：真实数据为空时用内置牌组兜底（演示数据不写盘）
        if DEMO || (DUMP != nil && wordDeck.isEmpty && guideDeck.isEmpty) {
            if wordDeck.isEmpty { wordDeck = Self.demoWords(); wordDate = "演示" }
            if guideDeck.isEmpty {
                let (cards, stats) = Self.demoGuide()
                guideDeck = cards
                guideStats = stats
                guideDate = "演示"
            }
        }
    }

    // MARK: - 窗口
    func build() {
        let win = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: W, height: H),
                            styleMask: [.borderless], backing: .buffered, defer: false)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.level = .floating
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.isMovableByWindowBackground = true

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: W, height: H))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = RADIUS
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]
        win.contentView = effect
        root = effect

        let sheen = SheenView(frame: effect.bounds)
        sheen.autoresizingMask = [.width, .height]
        root.addSubview(sheen)
        let border = BorderView(frame: effect.bounds)
        border.autoresizingMask = [.width, .height]
        root.addSubview(border)

        chrome = ChromeView(frame: effect.bounds)
        chrome.autoresizingMask = [.width, .height]
        root.addSubview(chrome)

        // 首页两格
        let tw = (W - PAD * 2 - 16) / 2
        for i in 0..<2 {
            let t = TileView(frame: NSRect(x: PAD + CGFloat(i) * (tw + 16), y: 118, width: tw, height: 146))
            root.addSubview(t)
            tiles.append(t)
        }
        tiles[0].emoji = "📚"; tiles[0].title = "单词复习"; tiles[0].tint = WARM_AMBER; tiles[0].enabled = false
        tiles[1].emoji = "🧭"; tiles[1].title = "高性价比指南"; tiles[1].tint = GUIDE_TEAL; tiles[1].enabled = false

        tag = mkLabel(13, .medium, 1, .center); tag.frame = NSRect(x: PAD, y: TAG_Y, width: W - PAD * 2, height: TAG_H)
        title = mkLabel(21, .semibold, 1, .center); title.frame = NSRect(x: PAD, y: TITLE_Y, width: W - PAD * 2, height: TITLE_H)
        body = mkLabel(14.5, .regular, 1, .left); body.frame = NSRect(x: PAD, y: BODY_Y, width: W - PAD * 2, height: BODY_H)
        line = mkLabel(13.5, .medium, 1, .center); line.frame = NSRect(x: PAD, y: LINE_Y, width: W - PAD * 2, height: LINE_H)
        foot = mkLabel(11.5, .regular, 1, .center); foot.frame = NSRect(x: PAD, y: FOOT_Y, width: W - PAD * 2, height: FOOT_H)
        for v in [tag!, title!, body!, line!, foot!] { root.addSubview(v) }
        tileFoot = mkLabel(12, .regular, 1, .center)
        tileFoot.frame = NSRect(x: PAD, y: 82, width: W - PAD * 2, height: 24)
        root.addSubview(tileFoot)

        let catcher = KeyCatcher(frame: effect.bounds)
        catcher.sink = self
        catcher.autoresizingMask = [.width, .height]
        root.addSubview(catcher)

        window = win
        win.center()
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(catcher)
        win.alphaValue = 0
        if DUMP == nil {
            NSAnimationContext.runAnimationGroup { c in
                c.duration = 0.26
                win.animator().alphaValue = 1
                win.animator().setFrame(win.frame.offsetBy(dx: 0, dy: 16), display: true)
            }
            Timer.scheduledTimer(timeInterval: 0.7, target: self,
                                 selector: #selector(forceOpaque), userInfo: nil, repeats: false)
        } else {
            win.alphaValue = 1
        }
    }

    @objc func forceOpaque() { window?.alphaValue = 1 }

    // MARK: - 屏切换
    func showScreen(_ s: String, animated: Bool) {
        screen = s
        let home = (s == "home")
        for t in tiles { t.isHidden = !home }
        tag.isHidden = home
        title.isHidden = home
        body.isHidden = home
        line.isHidden = home
        foot.isHidden = home
        tileFoot.isHidden = !home
        chrome.chips = home ? CHIPS_HOME
            : (s == "words" ? (SHOW_VIM ? CHIPS_WORD_VIM : CHIPS_WORD)
                            : (SHOW_VIM ? CHIPS_GUIDE_VIM : CHIPS_GUIDE))
        chrome.tint = (s == "guide") ? GUIDE_TEAL : WARM_AMBER
        chrome.tint2 = (s == "guide") ? WARM_AMBER : WARM_ORANGE
        if home { renderHome() } else if s == "words" { renderWord() } else { renderGuide() }
        chrome.needsDisplay = true
        _ = animated
    }

    /// 每屏的排版框（单词卡、指南正面、指南正文、完成页各不相同）
    func frames(_ kind: String) {
        let cw = W - PAD * 2
        switch kind {
        case "word":
            title.frame = NSRect(x: PAD, y: 196, width: cw, height: 58)
            tag.frame   = NSRect(x: PAD, y: 168, width: cw, height: 20)
            body.frame  = NSRect(x: PAD, y: 104, width: cw, height: 58)
            line.frame  = NSRect(x: PAD, y: 74,  width: cw, height: 20)
            foot.frame  = NSRect(x: PAD, y: 74,  width: cw, height: 18)
        case "guideFront":
            tag.frame   = NSRect(x: PAD, y: 274, width: cw, height: 18)
            title.frame = NSRect(x: PAD, y: 164, width: cw, height: 104)
            body.frame  = NSRect(x: PAD, y: 164, width: cw, height: 104)
            line.frame  = NSRect(x: PAD, y: 140, width: cw, height: 22)
            foot.frame  = NSRect(x: PAD, y: 112, width: cw, height: 18)
        case "guideBody":
            tag.frame  = NSRect(x: PAD, y: 274, width: cw, height: 18)
            title.frame = NSRect(x: PAD, y: 274, width: cw, height: 18)
            body.frame = NSRect(x: PAD, y: 116, width: cw, height: 150)
            line.frame = NSRect(x: PAD, y: 92,  width: cw, height: 18)
            foot.frame = NSRect(x: PAD, y: 68,  width: cw, height: 16)
        default:
            tag.frame   = NSRect(x: PAD, y: 262, width: cw, height: 18)
            title.frame = NSRect(x: PAD, y: 206, width: cw, height: 46)
            body.frame  = NSRect(x: PAD, y: 138, width: cw, height: 58)
            line.frame  = NSRect(x: PAD, y: 104, width: cw, height: 20)
            foot.frame  = NSRect(x: PAD, y: 74,  width: cw, height: 18)
        }
    }

    func renderHome() {
        let wTotal = wordDeck.count
        let gLearn = guideDeck.filter { $0.mode == "learn" }.count
        let gReview = guideDeck.count - gLearn
        tiles[0].subtitle = wTotal > 0 ? "今天 \(wTotal) 张" : "今天没有要复习的"
        tiles[0].enabled = wTotal > 0
        tiles[1].subtitle = (gLearn + gReview) > 0 ? "学习 \(gLearn) · 复习 \(gReview)" : "今天没有要看的"
        tiles[1].enabled = (gLearn + gReview) > 0
        for (i, t) in tiles.enumerated() { t.selected = (i == tileIndex); t.needsDisplay = true }
        chrome.counter = ""
        chrome.setProgress(nil, animated: false)
        chrome.brand = "DAILY DECK"
        tileFoot.textColor = NSColor.labelColor.withAlphaComponent(0.55)
        tileFoot.stringValue = homeFootnote()
    }

    func homeFootnote() -> String {
        if tileIndex == 0 {
            if wordDeck.isEmpty { return "📚 今天没有要复习的词　·　读完新章节后在 Easydict 收藏生词" }
            return "📚 单词题单 \(wordDate)　·　今天 \(wordDeck.count) 张　·　空格 开始"
        }
        guard let st = guideStats else { return "🧭 内容未同步　·　先跑 guide-daily.sh" }
        return "🧭 已学 \(st.introduced)/\(st.total)　·　复习中 \(st.reviewing)　·　毕业 \(st.graduated)　·　今日 \(guideDeck.count) 条"
    }

    // MARK: - 单词卡
    var currentWord: WordCard? {
        guard screen == "words" else { return nil }
        return wordIndex < wordDeck.count ? wordDeck[wordIndex] : nil
    }

    func renderWord() {
        frames("word")
        chrome.brand = "DAILY DECK · 单词"
        let n = max(wordDeck.count, 1)
        chrome.counter = "\(min(wordIndex + 1, wordDeck.count)) / \(wordDeck.count)"
        chrome.setProgress(wordDeck.isEmpty ? 0 : CGFloat(wordIndex) / CGFloat(n), animated: true)
        guard let c = currentWord else { renderWordDone(); return }
        title.isHidden = false
        tag.isHidden = false
        line.isHidden = false
        body.isHidden = !wordFlipped
        chrome.needsDisplay = true
        style(title, c.word, INK1, size: wordFlipped ? 30 : 44)
        tag.stringValue = c.phonetic ?? ""
        tag.textColor = NSColor.labelColor.withAlphaComponent(0.62)
        tag.font = monoFont(15)
        if wordFlipped {
            bodyStyle(body, c.meaning ?? "—", font: sysFont(15, .medium),
                      color: NSColor.labelColor.withAlphaComponent(0.95),
                      align: .center, spacing: 4)
            var meta: [String] = []
            if let st = c.stage, st > 0 { meta.append("第 \(st) 次") }
            if let src = c.source, !src.isEmpty { meta.append("📖 \(src)") }
            line.stringValue = meta.joined(separator: "　·　")
            line.textColor = NSColor.labelColor.withAlphaComponent(0.62)
            line.font = sysFont(12.5, .regular)
        } else {
            line.stringValue = "💡 空格 看释义"
            line.textColor = WARM_AMBER.withAlphaComponent(0.46)
            line.font = sysFont(12.5, .medium)
        }
        foot.stringValue = ""
    }

    func renderWordDone() {
        frames("done")
        tag.isHidden = true
        title.isHidden = false
        body.isHidden = false
        line.isHidden = false
        chrome.counter = ""
        chrome.setProgress(1, animated: true)
        if wordDeck.isEmpty {
            style(title, "🌙 今天没有要复习的词", INK1, size: 24)
            body.stringValue = "读完新章节后，在 Easydict 里收藏生词\n第二天自动排进复习"
            body.font = sysFont(14, .regular)
            body.textColor = NSColor.labelColor.withAlphaComponent(0.55)
            body.alignment = .center
            line.stringValue = ""
            foot.stringValue = "空格 返回首页　·　esc 返回首页"
        } else {
            style(title, "🎉 本轮完成", INK1, size: 26)
            body.stringValue = "👍 认识 \(wordKnown) / \(wordDeck.count)　·　🌙 不认识的已顺延到明天"
            body.font = sysFont(16, .medium)
            body.textColor = WARM_AMBER.withAlphaComponent(0.85)
            body.alignment = .center
            line.stringValue = "✅ 结果已写回 review-results.jsonl"
            line.textColor = WARM_AMBER.withAlphaComponent(0.72)
            line.font = sysFont(12.5, .regular)
            foot.stringValue = DEMO ? "🧪 演示模式 · 未写入任何数据　·　Esc 关闭" : "空格 / esc 返回首页"
        }
    }

    func answerWord(_ known: Bool) {
        guard let c = currentWord else { return }
        if !DEMO { appendResult(WORD_RESULTS, ["word": c.word, "result": known ? "known" : "unknown"]) }
        if known { wordKnown += 1 } else { wordRequeued.append(c) }
        wordIndex += 1
        wordFlipped = false
        if wordIndex >= wordDeck.count && !wordRequeued.isEmpty {
            wordDeck = wordRequeued
            wordRequeued = []
            wordIndex = 0
        }
        renderWord()
    }

    // MARK: - 指南卡
    var currentGuide: GuideCard? {
        guard screen == "guide" else { return nil }
        return guideIndex < guideDeck.count ? guideDeck[guideIndex] : nil
    }

    func pageList(_ c: GuideCard) -> [(String, String)] {
        var secs: [(String, String)] = []
        var first = c.human
        if !c.cost.isEmpty { first += "\n\n💰 成本：\(c.cost)" }
        secs.append(("💬 说人话", first))
        if !c.gain.isEmpty { secs.append(("📈 收益（为什么值得做）", c.gain)) }
        if !c.sources.isEmpty {
            let s = c.sources.enumerated().map { "[\($0.offset + 1)] \($0.element)" }.joined(separator: "\n\n")
            secs.append(("🔗 来源", s))
        }
        if !c.note.isEmpty { secs.append(("📝 备注（坑与互引）", c.note)) }
        var pages: [(String, String)] = []
        for (t, text) in secs {
            for chunk in paginate(text, limit: 200) { pages.append((t, chunk)) }
        }
        return pages
    }

    /// 句子流贪婪装箱成 ≤limit 字的页；段落之间保留空行（避免「一段一页」的碎片页）
    func paginate(_ text: String, limit: Int) -> [String] {
        let clean = text.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        var pieces: [(String, Bool)] = []
        for para in clean.components(separatedBy: "\n\n") {
            let sents = splitSentences(para)
            for (i, one) in sents.enumerated() { pieces.append((one, i == sents.count - 1)) }
        }
        var out: [String] = []
        var buf = ""
        for (piece, paraEnd) in pieces {
            let add = paraEnd ? piece + "\n\n" : piece
            if buf.count + add.count > limit && !buf.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(buf.trimmingCharacters(in: .whitespacesAndNewlines))
                buf = ""
            }
            buf += add
        }
        if !buf.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.append(buf.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return out.isEmpty ? [clean] : out
    }

    func splitSentences(_ s: String) -> [String] {
        var out: [String] = []
        var buf = ""
        for ch in s {
            buf.append(ch)
            if "。；！？\n".contains(ch) { out.append(buf); buf = "" }
        }
        if !buf.isEmpty { out.append(buf) }
        return out
    }

    func pointsLine(_ c: GuideCard) -> String {
        var bits: [String] = []
        if !c.ratio.isEmpty { bits.append("性价比\(c.ratio)") }
        if !c.gainLevel.isEmpty { bits.append("收益\(c.gainLevel)") }
        if !c.caliber.isEmpty { bits.append("口径：\(c.caliber)") }
        if !c.grade.isEmpty { bits.append("证据 \(c.grade) 级" + (c.dispute ? "（有争议）" : "")) }
        return bits.joined(separator: " · ")
    }

    func renderGuide() {
        frames(gPage == 0 ? "guideFront" : "guideBody")
        chrome.brand = "DAILY DECK · 指南"
        let n = max(guideDeck.count, 1)
        chrome.counter = "\(min(guideIndex + 1, guideDeck.count)) / \(guideDeck.count)"
        chrome.setProgress(guideDeck.isEmpty ? 0 : CGFloat(guideIndex) / CGFloat(n), animated: true)
        guard let c = currentGuide else { renderGuideDone(); return }
        gPages = pageList(c)
        if gPage >= gPages.count + 1 { gPage = 0 }
        tag.isHidden = false
        title.isHidden = true
        body.isHidden = true
        line.isHidden = false
        foot.isHidden = false
        if gPage == 0 {
            title.isHidden = false
            tag.stringValue = "第 \(c.sec) 节 · 第 \(c.n) 条 · \(c.secName)"
            tag.textColor = GUIDE_TEAL.withAlphaComponent(0.72)
            tag.font = sysFont(12.5, .medium)
            style(title, c.title, INK1, size: 21)
            line.stringValue = "🤔 想一想：为什么值得做，要花多少代价？"
            line.textColor = NSColor.labelColor.withAlphaComponent(0.62)
            line.font = sysFont(13, .medium)
            foot.stringValue = "💡 \(pointsLine(c))"
            foot.textColor = NSColor.labelColor.withAlphaComponent(0.45)
            foot.font = sysFont(11.5, .regular)
        } else {
            let (secTitle, text) = gPages[gPage - 1]
            tag.stringValue = secTitle
            tag.textColor = GUIDE_TEAL.withAlphaComponent(0.85)
            tag.font = sysFont(12.5, .semibold)
            body.isHidden = false
            bodyStyle(body, text, font: sysFont(14, .regular),
                      color: NSColor.labelColor.withAlphaComponent(0.94),
                      align: .left, spacing: 4)
            line.stringValue = "💡 \(pointsLine(c))"
            line.textColor = NSColor.labelColor.withAlphaComponent(0.45)
            line.font = sysFont(11.5, .regular)
            foot.stringValue = "\(gPage) / \(gPages.count)　·　空格 继续"
            foot.textColor = NSColor.labelColor.withAlphaComponent(0.38)
            foot.font = sysFont(11.5, .regular)
        }
    }

    func renderGuideDone() {
        frames("done")
        tag.isHidden = true
        title.isHidden = false
        body.isHidden = false
        line.isHidden = false
        foot.isHidden = false
        chrome.counter = ""
        chrome.setProgress(1, animated: true)
        if guideDeck.isEmpty {
            style(title, "🌙 今天没有要看的条目", INK1, size: 24)
            body.stringValue = "书已全部学完，或今日无到期。\n没懂的条目会留在池里，明天再来。"
            body.font = sysFont(14, .regular)
            body.textColor = NSColor.labelColor.withAlphaComponent(0.55)
            body.alignment = .center
            line.stringValue = ""
            foot.stringValue = "空格 / esc 返回首页"
        } else {
            style(title, "🎉 今天这轮看完了", INK1, size: 26)
            var s = "👍 懂了 \(guideKnown) / \(guideDeck.count)"
            if let st = guideStats {
                s += "　·　累计已学 \(st.introduced)/\(st.total)　·　毕业 \(st.graduated)"
            }
            body.stringValue = s
            body.font = sysFont(15, .medium)
            body.textColor = GUIDE_TEAL.withAlphaComponent(0.85)
            body.alignment = .center
            line.stringValue = "✅ 结果已写回 guide/review-results.jsonl"
            line.textColor = GUIDE_TEAL.withAlphaComponent(0.7)
            line.font = sysFont(12.5, .regular)
            foot.stringValue = DEMO ? "🧪 演示模式 · 未写入任何数据　·　Esc 关闭" : "空格 / esc 返回首页"
        }
    }

    func answerGuide(_ known: Bool) {
        guard let c = currentGuide else { return }
        if !DEMO {
            appendResult(GUIDE_RESULTS, ["id": c.id, "mode": c.mode, "result": known ? "known" : "unknown"])
        }
        if known { guideKnown += 1 } else { guideRequeued.append(c) }
        guideIndex += 1
        gPage = 0
        if guideIndex >= guideDeck.count && !guideRequeued.isEmpty {
            guideDeck = guideRequeued
            guideRequeued = []
            guideIndex = 0
        }
        renderGuide()
    }

    // MARK: - 写回
    func appendResult(_ path: String, _ extra: [String: String]) {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let iso = ISO8601DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        var rec: [String: Any] = ["ts": iso.string(from: Date()), "date": df.string(from: Date())]
        for (k, v) in extra { rec[k] = v }
        guard let data = try? JSONSerialization.data(withJSONObject: rec),
              let line = String(data: data, encoding: .utf8) else { return }
        let url = URL(fileURLWithPath: path)
        if let fh = try? FileHandle(forWritingTo: url) {
            fh.seekToEndOfFile()
            fh.write((line + "\n").data(using: .utf8)!)
            try? fh.close()
        } else {
            try? (line + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - 键盘
    func keyDown(_ code: UInt16) {
        let hasCard: Bool
        if screen == "words" { hasCard = currentWord != nil }
        else if screen == "guide" { hasCard = currentGuide != nil }
        else { hasCard = true }                       // 首页两格始终可选
        switch keyAction(code, screen: screen, hasCard: hasCard) {
        case "quit": NSApp.terminate(nil)
        case "home": showScreen("home", animated: true)
        case "nextTile": if screen == "home" { tileIndex = (tileIndex + 1) % 2; renderHome() }
        case "prevTile": if screen == "home" { tileIndex = (tileIndex + 1) % 2; renderHome() }
        case "enter":
            guard screen == "home" else { return }
            let t = tiles[tileIndex]
            guard t.enabled else { NSSound.beep(); return }
            showScreen(tileIndex == 0 ? "words" : "guide", animated: true)
        case "advance":
            if screen == "words" {
                guard currentWord != nil else { showScreen("home", animated: true); return }
                wordFlipped.toggle(); renderWord()
            } else if screen == "guide" {
                guard currentGuide != nil else { showScreen("home", animated: true); return }
                gPage += 1
                if gPage > gPages.count { gPage = 0 }
                renderGuide()
            } else {
                let t = tiles[tileIndex]
                guard t.enabled else { NSSound.beep(); return }
                showScreen(tileIndex == 0 ? "words" : "guide", animated: true)
            }
        case "known": if screen == "words" { answerWord(true) } else if screen == "guide" { answerGuide(true) }
        case "unknown": if screen == "words" { answerWord(false) } else if screen == "guide" { answerGuide(false) }
        default: break
        }
    }

    // MARK: - 演示数据
    static func demoWords() -> [WordCard] {
        let json = """
        {"date":"演示","total":5,"cards":[
          {"word":"extended","meaning":"adj. 扩展的，延长的\\n(an extended period · 一段较长的时间)","phonetic":"/ɪkˈstendɪd/","source":"Large-Scale C++ Volume I","stage":1},
          {"word":"insulation","meaning":"n. 隔离；绝缘\\n(insulate the implementation from the interface)","phonetic":"/ˌɪnsjuˈleɪʃn/","source":"Large-Scale C++ Volume I","stage":2},
          {"word":"hierarchical reuse","meaning":"n. 层次化复用","phonetic":null,"source":"Large-Scale C++ Volume I","stage":1},
          {"word":"callbacks","meaning":"n. 回调","phonetic":"/ˈkɔːlbæks/","source":"Large-Scale C++ Volume I","stage":1},
          {"word":"levelization","meaning":"n. 分层（物理依赖排序）","phonetic":"/ˌlevəlaɪˈzeɪʃn/","source":"Large-Scale C++ Volume I","stage":3}
        ]}
        """
        return (try? JSONDecoder().decode(WordPayload.self, from: Data(json.utf8)))?.cards ?? []
    }

    static func demoGuide() -> ([GuideCard], GuideStats) {
        let json = """
        {"date":"演示","learn":1,"review":1,"backlog":0,"total":2,
         "stats":{"total":687,"introduced":12,"learning":3,"reviewing":9,"graduated":2,"remaining":675},
         "cards":[
          {"id":"1-1","mode":"learn","sec":1,"secName":"不要早死","n":1,
           "title":"系安全带，前排后排都系",
           "costTags":{"money":"0","time":"少","will":"否"},"gainLevel":"大","caliber":"死亡率",
           "ratio":"极高","cost":"不花钱。每次上车多花 2 秒。",
           "human":"坐前排系上安全带，出车祸时被撞死的概率大约降一半。坐轻型卡车前排的降六成。美国 2022 年死在车里的人，能查到系没系带的里面，没系的占了将近一半。后排同样要系。",
           "gain":"美国交通安全主管部门（NHTSA）估计，系安全带能让轿车前排乘员受致命伤的风险下降 45%，轻型卡车前排下降 60%。同一份报告里，第二排被撞死的人有 60% 没系带。中国 2021 年的数据里，道路交通伤害仍是 15–44 岁人群的主要死因之一。这条建议的成本几乎为零，收益是全书里最硬的那一档。",
           "grade":"A","dispute":false,
           "sources":["NHTSA (2024). Occupant Protection in Passenger Vehicles: 2022 Data (DOT HS 813 573). https://crashstats.nhtsa.dot.gov/Api/Public/ViewPublication/813573","WHO (2025). Road traffic injuries fact sheet. https://www.who.int/news-room/fact-sheets/detail/road-traffic-injuries"],
           "note":"后排也要系。同一份报告里，第二排被撞死的人有 60% 没系带。45%、60% 这两个数是美国的数据，中国没有同样口径的公开统计，但方向一致。",
           "url":"https://eternity4719.github.io/HowToLiveBetter/#e-1-1","stage":0,"learnedOn":"2026-10-12"},
          {"id":"1-3","mode":"review","sec":1,"secName":"不要早死","n":3,
           "title":"装烟雾报警器；冬天在室内烧煤、用燃气取暖的再装一氧化碳报警器",
           "costTags":{"money":"少","time":"少","will":"否"},"gainLevel":"大","caliber":"死亡率",
           "ratio":"高","cost":"一个报警器几十到一百多块，装上去不用管，几年换一次电池。",
           "human":"火灾里死人，多数不是被烧死，是睡着以后被烟呛死。烟雾报警器能把你叫醒，一氧化碳报警器能把你从无色无味的煤气里叫醒。租房也要装，搬家可以带走。",
           "gain":"美国消防协会（NFPA）的统计里，有工作的烟雾报警器能把住宅火灾的死亡风险降低大约一半。一氧化碳中毒在冬天集中发生，多数发生在夜间睡眠中，当事人没有机会自己察觉。",
           "grade":"B","dispute":false,
           "sources":["NFPA. Smoke Alarms in U.S. Home Fires. https://www.nfpa.org/education-and-research/research/nfpa-research/fire-statistical-reports"],
           "note":"","url":"https://eternity4719.github.io/HowToLiveBetter/#e-1-3","stage":1,"learnedOn":"2026-10-01"}
        ]}
        """
        guard let p = try? JSONDecoder().decode(GuidePayload.self, from: Data(json.utf8)) else { return ([], GuideStats(total: 687, introduced: 0, learning: 0, reviewing: 0, graduated: 0, remaining: 687)) }
        return (p.cards, p.stats)
    }

    // MARK: - 自检
    func runSelftest() {
        let cases: [(UInt16, String, Bool, String)] = [
            (53, "home", true, "quit"), (53, "words", true, "home"), (53, "words", false, "home"),
            (53, "guide", false, "home"),
            (49, "home", true, "enter"), (49, "words", false, "advance"), (49, "guide", true, "advance"),
            (36, "home", true, "enter"), (36, "words", false, "none"),
            (126, "words", true, "unknown"), (40, "words", true, "unknown"), (123, "words", true, "unknown"),
            (125, "guide", true, "known"), (38, "guide", true, "known"), (124, "guide", true, "known"),
            (126, "words", false, "none"), (125, "guide", false, "none"),
            (126, "home", true, "prevTile"), (125, "home", true, "nextTile"),
            (123, "home", true, "prevTile"), (124, "home", true, "nextTile")
            ,(40, "guide", true, "unknown"), (38, "words", true, "known"),
            (7, "words", true, "none"), (0, "guide", true, "none"),
        ]
        var bad = 0
        for (code, scr, has, want) in cases {
            let got = keyAction(code, screen: scr, hasCard: has)
            let ok = got == want
            if !ok { bad += 1 }
            print("\(ok ? "ok  " : "FAIL") code=\(code) screen=\(scr) hasCard=\(has) → \(got) (want \(want))")
        }
        print(bad == 0 ? "SELFTEST=PASS" : "SELFTEST=FAIL (\(bad))")
        exit(bad == 0 ? 0 : 1)
    }

    // MARK: - 目检渲染
    func dumpAll(to dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let gray = NSColor(calibratedWhite: 0.17, alpha: 1)
        root.wantsLayer = true
        root.layer?.backgroundColor = gray.cgColor

        func shot(_ name: String) {
            root.layoutSubtreeIfNeeded()
            chrome.needsDisplay = true
            RunLoop.current.run(until: Date().addingTimeInterval(0.35))
            guard let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { return }
            root.cacheDisplay(in: root.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
            }
            if let pdf = root.dataWithPDF(inside: root.bounds) as Data? {
                try? pdf.write(to: URL(fileURLWithPath: "\(dir)/\(name).pdf"))
            }
        }

        showScreen("home", animated: false); shot("01-home")
        tileIndex = 1; renderHome(); shot("02-home-guide")
        showScreen("words", animated: false); renderWord(); shot("03-word-front")
        wordFlipped = true; renderWord(); shot("04-word-back")
        wordIndex = wordDeck.count; renderWord(); shot("05-word-done")
        wordIndex = 0; wordFlipped = false
        showScreen("guide", animated: false); renderGuide(); shot("06-guide-front")
        gPage = 1; renderGuide(); shot("07-guide-answer")
        gPage = 3; renderGuide(); shot("08-guide-deep")
    }
}

// ── 入口 ──────────────────────────────────────────────────────────────────
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate

app.run()
