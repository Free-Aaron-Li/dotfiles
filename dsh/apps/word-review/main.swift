// Word Review — 每日英语复习玻璃弹窗
// 先生 2026-10-12 令建立 · 同日 v2 视觉精修（品牌行 / 细进度条 / 键帽 / 交叉淡入 / 入场动效）
// 读 ~/env/learning/vocab/review-today.json → 键盘作答 → 结果追加到 review-results.jsonl
// 空格 翻面 · ↑(k) 认识 · ↓(j) 不认识 · Esc 退出（→/← 仍兼容；j/k 为 vim 习惯，先生令不上屏）
// 目检：WORD_REVIEW_DUMP=<dir> 离屏自绘 PNG/PDF（本机 screencapture 被 TCC 拒绝，故由 App 自绘）
import AppKit
import Foundation

struct Card: Decodable {
    let word: String
    let meaning: String?
    let phonetic: String?
    let source: String?
    let stage: String?
}
struct Payload: Decodable { let date: String?; let total: Int?; let cards: [Card] }

// ── 暖色提示（先生 2026-10-12 令：暖色 + 合理 emoji） ──────────────
let WARM_GREEN  = NSColor(srgbRed: 0.64, green: 0.88, blue: 0.65, alpha: 1)  // 认识
let WARM_ORANGE = NSColor(srgbRed: 0.98, green: 0.68, blue: 0.38, alpha: 1)  // 不认识
let WARM_AMBER  = NSColor(srgbRed: 0.97, green: 0.80, blue: 0.47, alpha: 1)  // 提示 / 进度

struct Chip { let key: String; let label: String; var tint: NSColor? = nil }
let CHIPS = [Chip(key: "space", label: "翻面"),
             Chip(key: "↑", label: "认识", tint: WARM_GREEN),
             Chip(key: "↓", label: "不认识", tint: WARM_ORANGE),
             Chip(key: "esc", label: "退出")]

/// 演示牌组：仅 WORD_REVIEW_DEMO=1 时使用，**绝不写入任何数据**（试版面/键位用）
let DEMO_CARDS = [
    Card(word: "extended", meaning: "adj. 扩展的，延长的\n（an extended period · 一段较长的时间）",
         phonetic: "/ɪkˈstendɪd/", source: "Large-Scale C++ Volume I", stage: "演示 · 第 1 次"),
    Card(word: "insulation", meaning: "n. 隔离，绝缘\n（降低组件间编译期耦合的手段）",
         phonetic: "/ˌɪnsjuˈleɪʃn/", source: "Large-Scale C++ Volume I · Ch 3", stage: "演示 · 第 1 次"),
    Card(word: "hierarchical reuse", meaning: "n. 层次化复用",
         phonetic: "", source: "Large-Scale C++ Volume I · Ch 0", stage: "演示 · 第 1 次"),
    Card(word: "callbacks", meaning: "n. 回调（五种解环技术之一）",
         phonetic: "/ˈkɔːlbæks/", source: "Large-Scale C++ Volume I · Ch 3", stage: "演示 · 第 1 次"),
    Card(word: "levelization", meaning: "n. 分层\n（把组件按依赖深度排成层级）",
         phonetic: "/ˌlevəlaɪˈzeɪʃn/", source: "Large-Scale C++ Volume I · Ch 3", stage: "演示 · 第 1 次")]

let HOME = FileManager.default.homeDirectoryForCurrentUser.path
let VOCAB = "\(HOME)/env/learning/vocab"
let TODAY = "\(VOCAB)/review-today.json"
let RESULTS = "\(VOCAB)/review-results.jsonl"
let SCRIPT = "\(HOME)/.files/dsh/bin/english-daily.sh"

// ── 版面（pt，原点左下） ─────────────────────────────────────────
let W: CGFloat = 520, H: CGFloat = 360, PAD: CGFloat = 34, RADIUS: CGFloat = 22
let STATUS_Y: CGFloat = H - 36
let BAR_Y: CGFloat = H - 52, BAR_H: CGFloat = 3.5
let WORD_Y: CGFloat = 204, WORD_H: CGFloat = 58
let PHON_Y: CGFloat = 174, PHON_H: CGFloat = 20
let MEAN_Y: CGFloat = 96, MEAN_H: CGFloat = 68
let SRC_Y: CGFloat = 68, SRC_H: CGFloat = 18
let DIV_Y: CGFloat = 56
let CHIP_Y: CGFloat = 20, CHIP_H: CGFloat = 22

let INK1 = NSColor.white.withAlphaComponent(0.97)
let INK2 = NSColor.white.withAlphaComponent(0.58)
let INK3 = NSColor.white.withAlphaComponent(0.40)

func sysFont(_ size: CGFloat, _ weight: NSFont.Weight, _ rounded: Bool = false) -> NSFont {
    let base = NSFont.systemFont(ofSize: size, weight: weight)
    if rounded, let d = base.fontDescriptor.withDesign(.rounded) {
        return NSFont(descriptor: d, size: size) ?? base
    }
    return base
}
func monoFont(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
    NSFont.monospacedSystemFont(ofSize: size, weight: weight)
}
func mkLabel(_ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor,
             _ align: NSTextAlignment = .center) -> NSTextField {
    let l = NSTextField(labelWithString: "")
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.alignment = align
    l.lineBreakMode = .byWordWrapping
    l.cell?.wraps = true
    l.cell?.isScrollable = false
    l.drawsBackground = false
    l.maximumNumberOfLines = 2
    return l
}
func style(_ l: NSTextField, _ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) {
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = color
}
/// 大字号加轻微负字距，更紧凑
func styledWord(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) -> NSAttributedString {
    let para = NSMutableParagraphStyle()
    para.alignment = .center
    para.lineBreakMode = .byWordWrapping
    return NSAttributedString(string: s, attributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: color,
        .kern: -size * 0.018,
        .paragraphStyle: para])
}

// ── 玻璃质感：顶部高光 / 内描边 / 顶部细进度条 + 底部键帽 ──────────
final class SheenView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let r = NSRect(x: 0, y: bounds.height * 0.52, width: bounds.width, height: bounds.height * 0.48)
        NSGradient(colors: [NSColor.white.withAlphaComponent(0.095),
                            NSColor.white.withAlphaComponent(0.0)])?.draw(in: r, angle: -90)
    }
}

final class BorderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                             xRadius: RADIUS - 0.5, yRadius: RADIUS - 0.5)
        NSColor.white.withAlphaComponent(0.13).setStroke()
        p.lineWidth = 1
        p.stroke()
    }
}

final class ChromeView: NSView {
    var progress: CGFloat = 0
    var showsChips = true
    /// 键帽列表；默认不显示 vim 的 j/k（先生令），设 WORD_REVIEW_SHOW_VIM=1 才亮出来
    var chips: [Chip] = CHIPS
    private var tween: Timer?

    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: PAD, y: BAR_Y, width: bounds.width - 2 * PAD, height: BAR_H)
        WARM_AMBER.withAlphaComponent(0.20).setFill()
        NSBezierPath(roundedRect: track, xRadius: BAR_H / 2, yRadius: BAR_H / 2).fill()
        let p = min(max(progress, 0), 1)
        if p > 0 {
            let fill = NSRect(x: PAD, y: BAR_Y, width: max(BAR_H, track.width * p), height: BAR_H)
            let bar = NSBezierPath(roundedRect: fill, xRadius: BAR_H / 2, yRadius: BAR_H / 2)
            if let g = NSGradient(colors: [WARM_AMBER, WARM_ORANGE]) { g.draw(in: bar, angle: 0) }
            else { WARM_ORANGE.setFill(); bar.fill() }
        }
        WARM_AMBER.withAlphaComponent(0.10).setFill()
        NSRect(x: PAD, y: DIV_Y, width: bounds.width - 2 * PAD, height: 1).fill()
        if showsChips { drawChips() }
    }

    private func drawChips() {
        let kFont = sysFont(11, .medium, true)
        let lFont = NSFont.systemFont(ofSize: 11, weight: .regular)
        let kAttr: [NSAttributedString.Key: Any] = [.font: kFont, .foregroundColor: NSColor.white]
        let lAttr: [NSAttributedString.Key: Any] = [.font: lFont, .foregroundColor: NSColor.white]
        let kPad: CGFloat = 9, gap: CGFloat = 7, groupGap: CGFloat = 22
        var chipW: [CGFloat] = [], labelW: [CGFloat] = []
        for c in chips {
            chipW.append(ceil((c.key as NSString).size(withAttributes: kAttr).width) + 2 * kPad)
            labelW.append(ceil((c.label as NSString).size(withAttributes: lAttr).width))
        }
        var total: CGFloat = 0
        for i in 0..<chips.count { total += chipW[i] + gap + labelW[i] }
        total += groupGap * CGFloat(chips.count - 1)
        var x = (bounds.width - total) / 2
        for (i, c) in chips.enumerated() {
            let r = NSRect(x: x, y: CHIP_Y, width: chipW[i], height: CHIP_H)
            let path = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
            if let t = c.tint {
                t.withAlphaComponent(0.17).setFill(); path.fill()
                t.withAlphaComponent(0.42).setStroke()
            } else {
                NSColor.white.withAlphaComponent(0.085).setFill(); path.fill()
                NSColor.white.withAlphaComponent(0.14).setStroke()
            }
            path.lineWidth = 1; path.stroke()
            let ka: [NSAttributedString.Key: Any] = [.font: kFont,
                .foregroundColor: c.tint ?? NSColor.white.withAlphaComponent(0.92)]
            let la: [NSAttributedString.Key: Any] = [.font: lFont,
                .foregroundColor: c.tint?.withAlphaComponent(0.88)
                    ?? NSColor.white.withAlphaComponent(0.46)]
            let ks = (c.key as NSString).size(withAttributes: ka)
            (c.key as NSString).draw(at: NSPoint(x: r.midX - ks.width / 2,
                                                 y: r.minY + (CHIP_H - ks.height) / 2), withAttributes: ka)
            let ls = (c.label as NSString).size(withAttributes: la)
            (c.label as NSString).draw(at: NSPoint(x: x + chipW[i] + gap,
                                                   y: r.minY + (CHIP_H - ls.height) / 2), withAttributes: la)
            x += chipW[i] + gap + labelW[i] + groupGap
        }
    }

    func setProgress(_ target: CGFloat, animated: Bool) {
        tween?.invalidate(); tween = nil
        let to = min(max(target, 0), 1)
        guard animated else { progress = to; needsDisplay = true; return }
        let from = progress, steps = 9
        var i = 0
        tween = Timer.scheduledTimer(withTimeInterval: 0.022, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            i += 1
            let f = CGFloat(i) / CGFloat(steps)
            let e = 1 - pow(1 - f, 3)
            self.progress = from + (to - from) * e
            self.needsDisplay = true
            if i >= steps { t.invalidate(); self.tween = nil }
        }
    }
}

final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// ── 主逻辑 ──────────────────────────────────────────────────────
func loadPayload() -> (String, [Card]) {
    guard let d = FileManager.default.contents(atPath: TODAY),
          let p = try? JSONDecoder().decode(Payload.self, from: d) else { return ("", []) }
    return (p.date ?? "", p.cards)
}

/// 点开即复习：启动时先自跑一遍流水线（同步 Easydict 收藏 → 消费上次作答 → 重算到期），
/// 于是「双击 App」＝更新题单 + 直接出题，不必先开终端。
func prepareDeck() {
    guard FileManager.default.isExecutableFile(atPath: SCRIPT) else { return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/bash")
    p.arguments = [SCRIPT, "--prepare"]
    p.standardOutput = Pipe()
    p.standardError  = Pipe()
    p.environment = ["HOME": HOME,
                     "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"]
    do { try p.run() } catch { return }
    p.waitUntilExit()
}

/// 键位 → 动作（纯函数，便于离线自测）。
/// ⚠️ Esc 必须排在「题单已答完」判断之前：否则完成页（index == queue.count）按 Esc 毫无反应。
func keyAction(_ code: UInt16, deckExhausted: Bool) -> String {
    if code == 53 { return "quit" }          // Esc —— 任何状态都生效
    if deckExhausted { return "none" }
    switch code {
    case 49: return "flip"                   // 空格
    case 126, 40, 124: return "known"        // ↑ / k / →
    case 125, 38, 123: return "unknown"      // ↓ / j / ←
    default: return "none"
    }
}

func appendResult(_ word: String, _ result: String, _ date: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    let esc = word.replacingOccurrences(of: "\\", with: "\\\\")
                  .replacingOccurrences(of: "\"", with: "\\\"")
    let line = "{\"ts\":\"\(ts)\",\"date\":\"\(date)\",\"word\":\"\(esc)\",\"result\":\"\(result)\"}\n"
    guard let data = line.data(using: .utf8) else { return }
    if let fh = FileHandle(forWritingAtPath: RESULTS) {
        fh.seekToEndOfFile(); fh.write(data); fh.closeFile()
    } else {
        try? data.write(to: URL(fileURLWithPath: RESULTS))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: KeyWindow!
    var chrome: ChromeView!
    var queue: [Card] = []
    var index = 0
    var knownCount = 0
    var initialTotal = 0
    var requeued = Set<String>()
    var dateStr = ""
    var flipped = false
    var dumpDir: String? = ProcessInfo.processInfo.environment["WORD_REVIEW_DUMP"]
    var demo = ProcessInfo.processInfo.environment["WORD_REVIEW_DEMO"] == "1"

    let word   = mkLabel(44, .semibold, INK1)
    let phon   = mkLabel(15, .regular, INK2)
    let meaning = mkLabel(24, .medium, INK1)
    let source = mkLabel(12, .regular, INK3)
    let brand  = mkLabel(10.5, .semibold, INK3, .left)
    let counter = mkLabel(11.5, .medium, INK2, .right)

    func applicationDidFinishLaunching(_ n: Notification) {
        if ProcessInfo.processInfo.environment["WORD_REVIEW_SELFTEST"] == "1" {
            var bad = 0
            for exhausted in [false, true] {
                for (code, name) in [(UInt16(53), "Esc"), (49, "space"), (126, "↑"), (125, "↓"),
                                     (40, "k"), (38, "j"), (124, "→"), (123, "←"), (0, "A")] {
                    let a = keyAction(code, deckExhausted: exhausted)
                    print("题单\(exhausted ? "已答完" : "进行中 ") · \(name)(\(code)) → \(a)")
                    if code == 53, a != "quit" { bad += 1 }
                    if code != 53, exhausted, a != "none" { bad += 1 }
                }
            }
            print(bad == 0 ? "SELFTEST=PASS" : "SELFTEST=FAIL(\(bad))")
            exit(bad == 0 ? 0 : 1)
        }
        if let dir = dumpDir { dumpAll(to: dir); return }
        if demo {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
            dateStr = f.string(from: Date())
            queue = DEMO_CARDS; initialTotal = queue.count
        } else {
            prepareDeck()
            let (d, cards) = loadPayload()
            dateStr = d; queue = cards; initialTotal = cards.count
        }
        build()
        if queue.isEmpty { finish() } else { render(animated: false) }
        NSApp.activate(ignoringOtherApps: true)
        let target = window.frame
        window.alphaValue = 0
        window.setFrameOrigin(NSPoint(x: target.origin.x, y: target.origin.y - 16))
        window.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.26
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
            window.animator().setFrame(target, display: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { self.window.alphaValue = 1 }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard let self = self else { return ev }
            return self.onKey(ev) ? nil : ev
        }
    }

    func build() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: W, height: H))
        root.wantsLayer = true
        root.layer?.cornerRadius = RADIUS
        root.layer?.masksToBounds = true
        if dumpDir != nil { root.layer?.backgroundColor = NSColor(calibratedWhite: 0.17, alpha: 1).cgColor }

        let ve = NSVisualEffectView(frame: root.bounds)
        ve.material = .hudWindow
        ve.blendingMode = .behindWindow
        ve.state = .active
        ve.autoresizingMask = [.width, .height]
        root.addSubview(ve)

        let sheen = SheenView(frame: ve.bounds)
        sheen.autoresizingMask = [.width, .height]
        ve.addSubview(sheen)

        let border = BorderView(frame: ve.bounds)
        border.autoresizingMask = [.width, .height]
        ve.addSubview(border)

        chrome = ChromeView(frame: ve.bounds)
        chrome.autoresizingMask = [.width, .height]
        if ProcessInfo.processInfo.environment["WORD_REVIEW_SHOW_VIM"] == "1" {
            chrome.chips = [Chip(key: "space", label: "翻面"),
                            Chip(key: "k ↑", label: "认识", tint: WARM_GREEN),
                            Chip(key: "j ↓", label: "不认识", tint: WARM_ORANGE),
                            Chip(key: "esc", label: "退出")]
        }
        ve.addSubview(chrome)

        brand.frame   = NSRect(x: PAD, y: STATUS_Y, width: 260, height: 16)
        counter.frame = NSRect(x: W - PAD - 160, y: STATUS_Y, width: 160, height: 16)
        word.frame    = NSRect(x: PAD, y: WORD_Y, width: W - 2 * PAD, height: WORD_H)
        phon.frame    = NSRect(x: PAD, y: PHON_Y, width: W - 2 * PAD, height: PHON_H)
        meaning.frame = NSRect(x: PAD, y: MEAN_Y, width: W - 2 * PAD, height: MEAN_H)
        source.frame  = NSRect(x: PAD, y: SRC_Y, width: W - 2 * PAD, height: SRC_H)

        brand.attributedStringValue = NSAttributedString(string: demo ? "WORD REVIEW · 演示" : "WORD REVIEW", attributes: [
            .font: sysFont(10.5, .semibold, true),
            .foregroundColor: NSColor.white.withAlphaComponent(0.38),
            .kern: 2.4])
        brand.alignment = .left
        counter.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        counter.alignment = .right
        phon.font = monoFont(14.5, .regular)

        for l in [word, phon, meaning, source, brand, counter] { ve.addSubview(l) }

        window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: W, height: H),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentView = root
        window.center()
    }

    /// 把当前状态写进控件（不负责动画）
    func apply(_ c: Card) {
        let m = (c.meaning ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        word.attributedStringValue = styledWord(c.word, flipped ? 30 : 44, .semibold,
                                                flipped ? NSColor.white.withAlphaComponent(0.86) : INK1)
        phon.stringValue = c.phonetic ?? ""
        meaning.frame = NSRect(x: PAD, y: MEAN_Y, width: W - 2 * PAD, height: MEAN_H)
        source.frame  = NSRect(x: PAD, y: SRC_Y, width: W - 2 * PAD, height: SRC_H)
        if flipped {
            meaning.stringValue = m.isEmpty ? "—" : m
            style(meaning, 24, .medium, INK1)
            var line: [String] = []
            let stage = (c.stage ?? "").trimmingCharacters(in: .whitespaces)
            let src2 = (c.source ?? "").trimmingCharacters(in: .whitespaces)
            if !stage.isEmpty { line.append(stage) }
            if !src2.isEmpty { line.append("📖 \(src2)") }
            source.stringValue = line.joined(separator: "   ·   ")
        } else {
            meaning.frame = NSRect(x: PAD, y: 110, width: W - 2 * PAD, height: 28)
            meaning.stringValue = "💡 空格 看释义"
            style(meaning, 12.5, .regular, WARM_AMBER.withAlphaComponent(0.46))
            let src = (c.source ?? "").trimmingCharacters(in: .whitespaces)
            source.stringValue = src.isEmpty ? "" : "📖 \(src)"
        }
        chrome.needsDisplay = true
    }

    func render(animated: Bool) {
        guard index < queue.count else { return }
        let c = queue[index]
        counter.stringValue = "\(index + 1) / \(queue.count)"
        chrome.setProgress(CGFloat(index) / CGFloat(max(queue.count, 1)), animated: animated)
        let fading = [meaning, source]
        if !animated {
            apply(c)
            for v in fading { v.alphaValue = 1 }
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.10
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            for v in fading { v.animator().alphaValue = 0 }
        }, completionHandler: { [weak self] in
            guard let self = self else { return }
            self.apply(c)
            for v in fading { v.alphaValue = 0 }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for v in fading { v.animator().alphaValue = 1 }
            }
        })
    }

    func onKey(_ ev: NSEvent) -> Bool {
        switch keyAction(ev.keyCode, deckExhausted: index >= queue.count) {
        case "quit":    NSApp.terminate(nil); return true
        case "flip":    flipped.toggle(); render(animated: true); return true
        case "known":   answer(known: true); return true
        case "unknown": answer(known: false); return true
        default:        return false
        }
    }

    func answer(known: Bool) {
        let c = queue[index]
        if !demo { appendResult(c.word, known ? "known" : "unknown", dateStr) }
        if known { knownCount += 1 }
        else if requeued.insert(c.word).inserted { queue.append(c) }
        index += 1
        flipped = false
        if index >= queue.count { finish() } else { render(animated: true) }
    }

    func finish() {
        let empty = initialTotal == 0
        chrome.setProgress(1, animated: true)
        chrome.showsChips = false
        chrome.needsDisplay = true
        counter.stringValue = ""
        word.attributedStringValue = styledWord(empty ? "🌙 今天没有要复习的词" : "🎉 本轮完成",
                                                empty ? 24 : 32, .semibold, INK1)
        phon.stringValue = ""
        meaning.frame = NSRect(x: PAD, y: 150, width: W - 2 * PAD, height: 54)
        source.frame  = NSRect(x: PAD, y: 110, width: W - 2 * PAD, height: 18)
        meaning.stringValue = empty
            ? "读完新章节后在 Easydict 收藏生词，明天会自动排上"
            : "👍 认识 \(knownCount) / \(initialTotal)　·　🌙 不认识的已顺延到明天"
        style(meaning, 17, .regular, WARM_AMBER.withAlphaComponent(0.82))
        meaning.alphaValue = 1
        source.stringValue = empty ? "" : "✅ 结果已写回 review-results.jsonl　·　窗口即将自动关闭"
        source.alphaValue = 1
        if demo {
            source.stringValue = "🧪 演示模式 · 未写入任何数据　·　Esc 关闭"
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (empty ? 3.0 : 2.2)) { NSApp.terminate(nil) }
    }

    // ── 目检模式：离屏自绘当前版面（不写任何数据） ────────────────
    func capture(_ name: String, to dir: String) {
        guard let view = window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        view.display()
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            if let d = rep.representation(using: .png, properties: [:]) {
                try? d.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
            }
        }
        let pdf = view.dataWithPDF(inside: view.bounds)
        try? pdf.write(to: URL(fileURLWithPath: "\(dir)/\(name).pdf"))
    }

    func dumpAll(to dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let sample = [
            Card(word: "extended",
                 meaning: "adj. 扩展的，延长的\n（an extended period · 一段较长的时间）",
                 phonetic: "/ɪkˈstendɪd/", source: "Large-Scale C++ Volume I", stage: "第 1 次"),
            Card(word: "period", meaning: "n. 期，一段时间；句号",
                 phonetic: "/ˈpɪəriəd/", source: "Large-Scale C++ Volume I", stage: "第 1 次")]
        dateStr = "2026-10-12"
        queue = sample
        initialTotal = sample.count
        build()
        index = 0; flipped = false; knownCount = 0
        apply(queue[0]); counter.stringValue = "1 / 2"
        chrome.setProgress(0, animated: false)
        capture("01-front", to: dir)
        flipped = true; apply(queue[0])
        chrome.setProgress(0.5, animated: false)
        capture("02-back", to: dir)
        index = 1; flipped = false; apply(queue[1]); counter.stringValue = "2 / 2"
        chrome.setProgress(0.5, animated: false)
        capture("03-next", to: dir)
        index = 2; knownCount = 1; finish()
        // 完成页进度条是 Timer 驱动的补间；截图前把 runloop 转一会儿，让预览拿到真实的满格
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        capture("04-done", to: dir)
        exit(0)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
