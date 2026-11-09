// KagemushaNotify.swift — Kagemusha Notify 宿主（先生 2026-09-26 令；2026-09-27 人格用英文名）
// 由 lib/build-notify-app.sh 编译安装为 ~/Applications/Kagemusha Notify.app
//
// 为什么需要它：用 osascript 发通知时，系统把横幅归属到「脚本编辑器」，
// 点一下就会跳到 Script Editor —— 先生要的是「点击 → 看到详细信息」。
// 由本 App 自己发通知，横幅即归属本 App，点击即弹详情窗口。
//
// 模式：
//   post  --level L --persona P --title T --body B --hash H [--subtitle S]      系统横幅（点击开详情）
//   alert --level L --persona P --title T --body B --hash H [--timeout 秒]      阻塞弹窗（须点确认，可超时）
//   show  --hash H                                                             直接打开详情窗口
//   events [--lines N]                                                         内置事件流查看器（默认最近 200 条，新→旧）
//   auth  [--out 文件]                                                         申请通知授权（未决定时弹系统授权框）；
//                                                                              denied 时自动打开「系统设置 → 通知」并退出码 3
//   status [--out 文件]                                                        只读当前授权状态（不弹框），退出码 0
//
// ⚠️ 通知权限与「归属」关键（2026-09-27 排查结论）：必须以 LaunchServices 方式
//   （`open -n -a "Kagemusha Notify.app" --args post …`）启动，直接 exec 二进制时
//   UNUserNotificationCenter 会判定未授权（granted=false）⇒ notify.sh 回落到
//   osascript，横幅就归到「脚本编辑器」、点一下跳 Script Editor。
//   所有模式的执行结果都会追加到 ~/.dsh/logs/notify-app-post.log，便于判定。
// 先生 2026-09-26 追加：详情窗的「查看事件流」不再调系统 open（.jsonl 无默认打开程序会弹
// 「没有应用程序」选择框），改为 App 自带的查看器窗口。
//
// 先生 2026-09-27 追加：确认动作必须有动画（「表明该项已经确定了」）+ 用 macOS 自带透明特性
//   —— 详情窗/事件流窗底改为系统 vibrancy 材质（NSVisualEffectView .hudWindow，窗口不透明底
//   与标题栏一并透明），窗口淡入；按确认时中央浮出一张 HUD 材质卡片：圆圈描边 + 对勾描边 +
//   扩散环（失败为红叉），停留后淡出（详情窗→关闭、事件流窗→原地刷新列表）。
//   开关与测试钩子：`NOTIFY_ANIM=0` 关动画；`--anim-hold 秒` 改停留时长（详情默认 0.9、
//   「确认全部」默认 0.45）；`--click "按钮名"` 让窗口自己按该按钮（自动化截图验证动画用）。
// 先生 2026-09-27 追加（第二轮）：「刷新时间太快，与界面下文本融合闪烁刺眼，全部确认界面消失又太慢」
//   ⇒ 卡片下方先铺一层系统 HUD 遮罩（NSVisualEffectView .hudWindow + withinWindow，压暗底图），
//     卡片只与压暗后的背景混色，不再与文字糊在一起闪；列表刷新挪进遮罩后面**原地**换内容
//     （`refreshListInPlace()`，不重建窗口）⇒ 界面不整窗闪；停留时长分开调（详情 0.9 / 列表 0.45）。
import AppKit
import UserNotifications

let HOME = NSHomeDirectory()
let eventsPath = "\(HOME)/.dsh/logs/notify-events.jsonl"
let notifySh = "\(HOME)/.files/dsh/bin/lib/notify.sh"
let postLogPath = "\(HOME)/.dsh/logs/notify-app-post.log"

func isoNow() -> String {
    let f = ISO8601DateFormatter()
    f.timeZone = .current
    f.formatOptions = [.withInternetDateTime]
    return f.string(from: Date())
}

// 横幅正文只放一行短摘要：macOS 侧边栏对多行正文会直接截断，
// 完整内容由详情窗口从事件流里读（先生 2026-09-27）。
func shorten(_ s: String, _ n: Int) -> String {
    let one = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    if one.count <= n { return one }
    return String(one.prefix(max(1, n - 1))) + "…"
}

func appLog(_ raw: [String: Any]) {
    var obj = raw
    obj["pid"] = ProcessInfo.processInfo.processIdentifier
    obj["ts"] = isoNow()
    obj["up"] = (ProcessInfo.processInfo.systemUptime * 1000).rounded() / 1000
    guard let d = try? JSONSerialization.data(withJSONObject: obj),
          var line = String(data: d, encoding: .utf8) else { return }
    line = line.replacingOccurrences(of: "\n", with: " ")
    let fm = FileManager.default
    if !fm.fileExists(atPath: postLogPath) { fm.createFile(atPath: postLogPath, contents: nil) }
    if let fh = FileHandle(forWritingAtPath: postLogPath) {
        fh.seekToEndOfFile()
        fh.write((line + "\n").data(using: .utf8)!)
        fh.closeFile()
    }
}

func writeJSON(_ obj: [String: Any], _ path: String) {
    guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) else { return }
    try? d.write(to: URL(fileURLWithPath: path))
}

// 不触发授权弹窗地读当前授权状态
func authStatusString(_ timeout: Double = 3.0) -> String {
    var out = "unknown"
    let sem = DispatchSemaphore(value: 0)
    UNUserNotificationCenter.current().getNotificationSettings { st in
        switch st.authorizationStatus {
        case .authorized: out = "authorized"
        case .denied: out = "denied"
        case .notDetermined: out = "notDetermined"
        case .provisional: out = "provisional"
        case .ephemeral: out = "ephemeral"
        @unknown default: out = "unknown"
        }
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + timeout)
    return out
}

let EMOJI: [String: String] = ["anna": "👩", "kagemusha": "🥷", "finance": "💰"]
let WHO: [String: String] = ["anna": "Anna", "kagemusha": "Darth Vader", "finance": "Scrooge"]
let LEVEL: [String: String] = ["info": "🌿 信息", "progress": "⏳ 进度",
                               "warn": "⚠️ 警告", "alert": "🔔 告警", "critical": "🚨 严重"]

// 人格开场白（先生 2026-09-26：不同等级由不同人回答）
let LEAD: [String: String] = [
    "anna": "先生，这边有个情况想跟您说一下～",
    "kagemusha": "先生，以下情况需要您过目。",
    "finance": "先生，账目如下，请过目。",
]

func parseArgs() -> [String: String] {
    var out: [String: String] = [:]
    var a = Array(CommandLine.arguments.dropFirst())
    if let f = a.first, !f.hasPrefix("--") { out["_cmd"] = f; a.removeFirst() }
    var i = 0
    while i < a.count {
        if a[i].hasPrefix("--") {
            let key = String(a[i].dropFirst(2))
            if i + 1 < a.count && !a[i + 1].hasPrefix("--") { out[key] = a[i + 1]; i += 2 }
            else { out[key] = "1"; i += 1 }
        } else { i += 1 }
    }
    return out
}

func allEvents() -> [[String: Any]] {
    guard let txt = try? String(contentsOfFile: eventsPath, encoding: .utf8) else { return [] }
    var out: [[String: Any]] = []
    for line in txt.components(separatedBy: "\n") where !line.isEmpty {
        guard let d = line.data(using: .utf8) else { continue }
        if let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] { out.append(o) }
    }
    return out
}

func event(_ h: String) -> [String: Any]? {
    return allEvents().last { ($0["hash"] as? String) == h }
}

func para(_ text: String, _ size: CGFloat = 13, _ bold: Bool = false,
          _ color: NSColor = .labelColor, _ space: CGFloat = 8) -> NSAttributedString {
    let f = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
    let p = NSMutableParagraphStyle()
    p.paragraphSpacing = space
    p.lineSpacing = 3
    return NSAttributedString(string: text + "\n",
                              attributes: [.font: f, .foregroundColor: color, .paragraphStyle: p])
}

func isTrue(_ v: Any?) -> Bool { return (v as? Bool) ?? ((v as? NSNumber)?.boolValue ?? false) }

// 人设化详情：谁说话、什么等级、现象 / 关键点 / 原因 / 建议
func detailText(_ e: [String: Any]) -> NSAttributedString {
    let persona = (e["persona"] as? String) ?? "anna"
    let level = (e["level"] as? String) ?? "info"
    let s = NSMutableAttributedString()
    s.append(para("\(EMOJI[persona] ?? "") \(WHO[persona] ?? persona)", 19, true, .labelColor, 2))
    s.append(para("\(LEVEL[level] ?? level)　·　组件 \(e["component"] as? String ?? "-")　·　\(e["ts"] as? String ?? "")",
                  11, false, .secondaryLabelColor, 14))
    s.append(para(LEAD[persona] ?? "", 12, false, .secondaryLabelColor, 14))
    s.append(para("📋 具体信息", 13, true, .labelColor, 2))
    s.append(para((e["message"] as? String) ?? "-", 13, false, .labelColor, 10))
    if let d = e["detail"] as? String, !d.isEmpty {
        s.append(para("📄 补充说明", 13, true, .labelColor, 2))
        s.append(para(d, 13, false, .labelColor, 10))
    }
    if let p = e["points"] as? String, !p.isEmpty {
        s.append(para("📌 关键点", 13, true, .labelColor, 2))
        for one in p.components(separatedBy: "；") where !one.isEmpty {
            s.append(para("   • \(one)", 13, false, .labelColor, 3))
        }
        s.append(NSAttributedString(string: "\n"))
    }
    if let c = e["cause"] as? String, !c.isEmpty {
        s.append(para("🧩 错误原因", 13, true, .labelColor, 2))
        s.append(para(c, 13, false, .labelColor, 10))
    }
    if let a = e["advice"] as? String, !a.isEmpty {
        s.append(para("🛠️ 解决方案", 13, true, .labelColor, 2))
        s.append(para(a, 13, false, .labelColor, 10))
    }
    if let w = e["steps"] as? String, !w.isEmpty {
        s.append(para("🧭 工作流", 13, true, .labelColor, 2))
        var i = 0
        for one in w.components(separatedBy: "；") where !one.isEmpty {
            i += 1
            s.append(para("   \(i). \(one)", 13, false, .labelColor, 3))
        }
        s.append(NSAttributedString(string: "\n"))
    }
    var flags: [String] = []
    if isTrue(e["deduped"]) { flags.append("300 秒内重复 → 已抑制投递") }
    if isTrue(e["muted"]) { flags.append("夜间静音 → 只入事件流") }
    if !isTrue(e["delivered"]) && flags.isEmpty { flags.append("未投递（无 GUI 会话或通知权限未开）") }
    if !flags.isEmpty {
        s.append(para("📮 投递备注" + flags.joined(separator: "；"), 11, false, .secondaryLabelColor, 10))
    }
    s.append(para("hash \(e["hash"] as? String ?? "-")", 10, false, .tertiaryLabelColor, 2))
    s.append(para("事件流 \(eventsPath)", 10, false, .tertiaryLabelColor, 0))
    return s
}

// ── 确认动画（纯 AppKit + CoreAnimation，无外部依赖）NOTIFY_ANIM2────────────────────────
func animEnabled() -> Bool {
    return (ProcessInfo.processInfo.environment["NOTIFY_ANIM"] ?? "1") != "0"
}

/// 在窗口中央浮出一张「已确认」卡片：系统 HUD 透明材质 + 圆圈/对勾描边 + 扩散环。
/// hold 秒后淡出，淡出结束回调 done（详情窗→关窗；事件流窗→刷新列表）。
func showConfirmOverlay(in window: NSWindow, mark: String, note: String,
                        ok: Bool, hold: Double, midway: (() -> Void)? = nil,
                        done: @escaping () -> Void) {
    guard let content = window.contentView else { done(); return }
    let tint: NSColor = ok ? .systemGreen : .systemRed

    // 先生 2026-09-27：卡片曾与底下事件流文字「融合闪烁刺眼」⇒ 先压暗底图，卡片只与压暗后的
    // 背景混色；列表刷新也在遮罩后面完成，界面不会闪。
    // 注意：遮罩必须用普通图层视图 —— 窗口底本身已是 .behindWindow 材质，再嵌一层 .withinWindow
    // 材质会去采样桌面、把窗口自己的内容整片盖掉（实测事件流文字全部看不见）。
    let scrim = NSView(frame: content.bounds)
    scrim.wantsLayer = true
    scrim.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.42).cgColor
    scrim.autoresizingMask = [.width, .height]
    scrim.alphaValue = 0
    content.addSubview(scrim)
    let cardW: CGFloat = 320, cardH: CGFloat = 158
    let card = NSVisualEffectView(frame: NSRect(x: (content.bounds.width - cardW) / 2,
                                                y: (content.bounds.height - cardH) / 2,
                                                width: cardW, height: cardH))
    card.material = .hudWindow
    card.blendingMode = .withinWindow
    card.state = .active
    card.appearance = NSAppearance(named: .vibrantDark)
    card.wantsLayer = true
    card.layer?.cornerRadius = 22
    card.layer?.masksToBounds = true
    card.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
    card.alphaValue = 0
    content.addSubview(card)

    let c = CGPoint(x: cardW / 2, y: cardH - 58)     // 圆心（AppKit 层坐标 y 向上）
    let r: CGFloat = 26
    let ring = CAShapeLayer()
    ring.path = CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), transform: nil)
    ring.fillColor = NSColor.clear.cgColor
    ring.strokeColor = tint.withAlphaComponent(0.95).cgColor
    ring.lineWidth = 3
    ring.lineCap = .round
    ring.strokeEnd = 0
    card.layer?.addSublayer(ring)

    let ripple = CAShapeLayer()
    ripple.path = ring.path
    ripple.fillColor = NSColor.clear.cgColor
    ripple.strokeColor = tint.withAlphaComponent(0.45).cgColor
    ripple.lineWidth = 2
    ripple.opacity = 0
    card.layer?.addSublayer(ripple)

    let glyph = CAShapeLayer()
    let p = CGMutablePath()
    if ok {                                          // 对勾
        p.move(to: CGPoint(x: c.x - 12, y: c.y + 1))
        p.addLine(to: CGPoint(x: c.x - 4, y: c.y - 8))
        p.addLine(to: CGPoint(x: c.x + 13, y: c.y + 11))
    } else {                                         // 叉
        p.move(to: CGPoint(x: c.x - 10, y: c.y - 10))
        p.addLine(to: CGPoint(x: c.x + 10, y: c.y + 10))
        p.move(to: CGPoint(x: c.x - 10, y: c.y + 10))
        p.addLine(to: CGPoint(x: c.x + 10, y: c.y - 10))
    }
    glyph.path = p
    glyph.fillColor = NSColor.clear.cgColor
    glyph.strokeColor = tint.cgColor
    glyph.lineWidth = 3.5
    glyph.lineCap = .round
    glyph.lineJoin = .round
    glyph.strokeEnd = 0
    card.layer?.addSublayer(glyph)

    let lab = NSTextField(labelWithString: mark)
    lab.font = .systemFont(ofSize: 16, weight: .semibold)
    lab.textColor = .labelColor
    lab.alignment = .center
    lab.frame = NSRect(x: 0, y: 44, width: cardW, height: 22)
    card.addSubview(lab)
    if !note.isEmpty {
        let sub = NSTextField(labelWithString: note)
        sub.font = .systemFont(ofSize: 11)
        sub.textColor = .secondaryLabelColor
        sub.alignment = .center
        sub.frame = NSRect(x: 0, y: 24, width: cardW, height: 18)
        card.addSubview(sub)
    }

    let finish: () -> Void = {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            card.animator().alphaValue = 0
            scrim.animator().alphaValue = 0
        }, completionHandler: {
            card.removeFromSuperview()
            scrim.removeFromSuperview()
            done()
        })
    }

    if !animEnabled() {
        scrim.alphaValue = 1
        card.alphaValue = 1
        ring.strokeEnd = 1
        glyph.strokeEnd = 1
        midway?()
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) { finish() }
        return
    }

    NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.14
        scrim.animator().alphaValue = 1
        card.animator().alphaValue = 1
    }
    // 卡片落定后立刻在遮罩后面换内容：刷新发生在暗处，界面不会「先闪一下再慢慢消失」
    if let m = midway {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { m() }
    }
    let pop = CASpringAnimation(keyPath: "transform.scale")
    pop.fromValue = 0.92
    pop.toValue = 1.0
    pop.damping = 14
    pop.stiffness = 220
    pop.mass = 1
    pop.duration = pop.settlingDuration
    card.layer?.add(pop, forKey: "pop")

    let now = CACurrentMediaTime()
    let draw = CABasicAnimation(keyPath: "strokeEnd")
    draw.fromValue = 0
    draw.toValue = 1
    draw.duration = 0.30
    draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
    ring.add(draw, forKey: "draw")
    ring.strokeEnd = 1

    let draw2 = CABasicAnimation(keyPath: "strokeEnd")
    draw2.fromValue = 0
    draw2.toValue = 1
    draw2.duration = 0.30
    draw2.beginTime = now + 0.28
    draw2.fillMode = .backwards
    glyph.add(draw2, forKey: "draw2")
    glyph.strokeEnd = 1

    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 0.9
    fade.toValue = 0
    fade.duration = 0.6
    fade.beginTime = now + 0.30
    fade.fillMode = .backwards
    let grow = CABasicAnimation(keyPath: "transform.scale")
    grow.fromValue = 1.0
    grow.toValue = 1.75
    grow.duration = 0.6
    grow.beginTime = fade.beginTime
    grow.fillMode = .backwards
    ripple.add(fade, forKey: "fade")
    ripple.add(grow, forKey: "grow")

    DispatchQueue.main.asyncAfter(deadline: .now() + hold) { finish() }
}

final class Delegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, NSWindowDelegate {
    var mode = ""
    var opts: [String: String] = [:]
    var win: NSWindow?
    var curHash = ""
    var curBody: NSAttributedString?
    var buttonBar: NSStackView?
    var curText: NSTextView?          // 当前窗口正文视图（供就地刷新用）
    var listLines = 200               // 事件流窗当前显示条数（就地刷新要复用）
    var autoClicked = false
    /// 确认卡片停留时长（`--anim-hold 秒`）：详情窗默认 0.9（够看清对勾），
    /// 事件流「确认全部」默认 0.45（先生 2026-09-27：那张消失太慢）
    var animHold: Double { Double(opts["anim-hold"] ?? "") ?? 0.9 }
    var animHoldList: Double { Double(opts["anim-hold"] ?? "") ?? 0.45 }

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installEditMenu()        // 先生 2026-09-29：详情窗正文要能手动选中 + ⌘C
        installCopyKeyMonitor()
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        switch mode {
        case "post": doPost(c)
        case "alert": doAlert()
        case "auth": doAuth()
        case "status": doStatus()
        case "show":
            if let h = opts["hash"] { showDetail(h) } else { NSApp.terminate(nil) }
        case "events": presentList()
        default:
            // 被通知点击唤起：等 didReceive。先生 2026-09-29 令「我来决定关闭」⇒ 兜底回收
            // 从 8s 放宽到 300s，避免窗口还来不及出现就被判成僵尸进程退出。
            DispatchQueue.main.asyncAfter(deadline: .now() + 300) {
                appLog(["ev": "watchdog-no-window", "winNil": self.win == nil])
                if self.win == nil { NSApp.terminate(nil) }
            }
        }
    }

    func doPost(_ c: UNUserNotificationCenter) {
        let persona = opts["persona"] ?? "anna"
        let hash = opts["hash"] ?? ""
        c.requestAuthorization(options: [.alert, .sound, .badge]) { granted, err in
            let st = authStatusString()
            appLog(["ts": isoNow(), "mode": "post", "hash": hash, "granted": granted, "status": st,
                    "bundle": Bundle.main.bundleIdentifier ?? "-",
                    "err": err?.localizedDescription ?? ""])
            if let out = self.opts["out"] {
                writeJSON(["mode": "post", "granted": granted, "status": st, "hash": hash,
                           "err": err?.localizedDescription ?? ""], out)
            }
            guard granted else { DispatchQueue.main.async { exit(3) }; return }
            let content = UNMutableNotificationContent()
            content.title = self.opts["title"] ?? "Darth Vader"
            content.subtitle = "\(EMOJI[persona] ?? "") \(WHO[persona] ?? persona) · 点击查看完整详情"
            content.body = shorten(self.opts["body"] ?? "", 150)
            content.sound = .default
            content.userInfo = ["hash": hash]
            let req = UNNotificationRequest(identifier: hash.isEmpty ? UUID().uuidString : hash,
                                            content: content, trigger: nil)
            c.add(req) { e2 in
                appLog(["ts": isoNow(), "mode": "post", "hash": hash, "added": e2 == nil,
                        "err": e2?.localizedDescription ?? ""])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { exit(e2 == nil ? 0 : 4) }
            }
        }
        // 回调没来（例如非 LaunchServices 启动）＝投递失败，交回 notify.sh 处理
        RunLoop.main.run(until: Date().addingTimeInterval(5))
        appLog(["ts": isoNow(), "mode": "post", "hash": hash, "added": false, "err": "timeout"])
        exit(5)
    }

    // 申请通知授权（未决定时弹系统框）；被拒时自动打开系统设置的通知面板
    func doAuth() {
        let c = UNUserNotificationCenter.current()
        c.requestAuthorization(options: [.alert, .sound, .badge]) { granted, err in
            let st = authStatusString()
            appLog(["ts": isoNow(), "mode": "auth", "granted": granted, "status": st,
                    "err": err?.localizedDescription ?? ""])
            if let out = self.opts["out"] {
                writeJSON(["mode": "auth", "granted": granted, "status": st,
                           "err": err?.localizedDescription ?? ""], out)
            }
            if !granted { DispatchQueue.main.async { self.openNotificationSettings() } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { exit(granted ? 0 : 3) }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(25))
        exit(5)
    }

    func doStatus() {
        let st = authStatusString()
        if let out = self.opts["out"] {
            writeJSON(["mode": "status", "status": st, "bundle": Bundle.main.bundleIdentifier ?? "-",
                       "app": Bundle.main.bundlePath], out)
        }
        appLog(["ts": isoNow(), "mode": "status", "status": st])
        print("authorization=\(st)")
        NSApp.terminate(nil)
    }

    func openNotificationSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(u)
        }
    }

    func doAlert() {
        let persona = opts["persona"] ?? "kagemusha"
        let a = NSAlert()
        a.messageText = "\(EMOJI[persona] ?? "") \(WHO[persona] ?? "通知") · \(opts["title"] ?? "通知")"
        var info = opts["body"] ?? ""
        if let adv = opts["advice"], !adv.isEmpty { info += "\n\n🛠️ 建议" + adv }
        a.informativeText = info
        a.alertStyle = (opts["level"] == "critical") ? .critical : .warning
        a.addButton(withTitle: "知道了")
        a.addButton(withTitle: "查看详情")
        // 先生 2026-09-27：其他提示也带动效 —— 弹窗淡入（半透明材质由系统 NSAlert 自带）
        if animEnabled() {
            a.window.alphaValue = 0
            DispatchQueue.main.async {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.22
                    a.window.animator().alphaValue = 1
                }
            }
            // 兜底：万一动画块没能跑（模态 runloop 异常），0.8s 后强制可见，绝不把告警藏起来
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { a.window.alphaValue = 1 }
        }
        let t = Double(opts["timeout"] ?? "0") ?? 0
        if t > 0 {
            // 必须用 asyncAfter：模态会话运行在 modalPanel runloop mode 下，
            // default-mode 的 Timer 在 runModal() 期间不会触发（超时失效）。
            DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                appLog(["ev": "alert-timeout", "after": t])
                a.window.orderOut(nil)
                NSApp.abortModal()
            }
        }
        if a.runModal() == .alertSecondButtonReturn, let h = opts["hash"] {
            showDetail(h)
        } else {
            NSApp.terminate(nil)
        }
    }

    func showDetail(_ h: String) {
        appLog(["ev": "showDetail", "hash": h, "mode": mode])
        guard let e = event(h) else {
            let a = NSAlert()
            a.messageText = "找不到这条事件的详情"
            a.informativeText = "hash \(h)\n事件流可能已轮转（只保留最近若干条）。"
            a.addButton(withTitle: "关闭")
            a.runModal()
            appLog(["ev": "terminate", "why": "event-not-found", "hash": h])
            NSApp.terminate(nil)
            return
        }
        curHash = h
        let persona = (e["persona"] as? String) ?? "anna"
        present(title: "\(EMOJI[persona] ?? "") \(WHO[persona] ?? "通知") · 详情",
                body: detailText(e),
                buttons: [("确认此条", #selector(ackNow(_:))),
                          ("复制全文", #selector(copyAll(_:))),
                          ("查看事件流", #selector(openLog)),
                          ("关闭", #selector(closeWin))])
        if ProcessInfo.processInfo.environment["KAGEMUSHA_SELFTEST"] == "1" {
            runCmdCSelfTest(after: 1.0)
        }
    }

    // 单窗口渲染：详情 / 事件流共用（换内容不叠窗；关旧窗时摘掉 delegate，避免误终止 App）
    func present(title: String, body: NSAttributedString, buttons: [(String, Selector)]) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 740),
                         styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = title
        w.delegate = self
        w.isReleasedWhenClosed = false   // ARC 下必须置 false，否则 close 后过度释放崩溃

        // 先生 2026-09-27：macOS 自带透明特性 —— 窗口不透明底与标题栏一并交给系统 vibrancy
        w.isOpaque = false
        w.backgroundColor = .clear
        w.titlebarAppearsTransparent = true
        let vib = NSVisualEffectView()
        vib.material = .hudWindow
        vib.blendingMode = .behindWindow
        vib.state = .active
        vib.autoresizingMask = [.width, .height]
        w.contentView = vib

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false

        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 860, height: 620))
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 20, height: 18)
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: 860, height: CGFloat.greatestFiniteMagnitude)
        tv.textStorage?.setAttributedString(body)
        curBody = body
        curText = tv
        scroll.documentView = tv

        let bar = NSStackView()
        bar.orientation = .horizontal
        bar.spacing = 10
        for (t, sel) in buttons { bar.addArrangedSubview(NSButton(title: t, target: self, action: sel)) }

        let content = w.contentView!
        content.addSubview(scroll)
        content.addSubview(bar)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        bar.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 34),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -10),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            bar.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -20),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            bar.heightAnchor.constraint(equalToConstant: 30),
        ])
        if let old = win {
            appLog(["ev": "present-close-old", "oldTitle": old.title])
            old.delegate = nil
            old.close()
        }
        win = w
        buttonBar = bar
        w.center()
        w.level = .floating
        if animEnabled() { w.alphaValue = 0 }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        w.makeFirstResponder(tv)   // 正文直接可选中（⌘A/⌘C 的响应链终点）
        if animEnabled() {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                w.animator().alphaValue = 1
            }
        }
        if let p = opts["dump-window"], !p.isEmpty {
            // 自动化验证钩子（2026-09-27）：窗口可能被全屏 App 挡在别的 Space 里截不到图
            // ⇒ 让窗口自己把事实落盘，供复核（标题/透明/vibrancy/层级/几何）
            let vv = w.contentView as? NSVisualEffectView
            let vib = (vv != nil) || (w.contentView?.subviews.contains { $0 is NSVisualEffectView } ?? false)
            let f = w.frame
            let json = "{\"title\":\"\(w.title)\",\"isOpaque\":\(w.isOpaque),\"vibrancy\":\(vib),"
                + "\"material\":\"\(vv == nil ? "none" : (vv!.material == .hudWindow ? "hudWindow" : "other"))\","
                + "\"level\":\(w.level.rawValue),"
                + "\"frame\":[\"\(Int(f.origin.x))\",\"\(Int(f.origin.y))\",\"\(Int(f.width))\",\"\(Int(f.height))\"],"
                + "\"animEnabled\":\(animEnabled()),\"listLines\":\(listLines),"
                + "\"ts\":\"\(ISO8601DateFormatter().string(from: Date()))\"}"
            try? json.write(toFile: p, atomically: true, encoding: .utf8)
        }
        autoClickIfRequested()
    }

    /// 自动化测试钩子：`--click "按钮名"` 让窗口自己按下该按钮；用 `|` 分隔可连点
    /// （2026-09-29 加连点，用于回归「先确认此条、再复制全文」时复制是否仍可用）
    func autoClickIfRequested() {
        guard !autoClicked, let want = opts["click"], !want.isEmpty, buttonBar != nil else { return }
        autoClicked = true
        let names = want.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for (i, name) in names.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9 + Double(i) * 0.8) { [weak self] in
                guard let self = self, let bar = self.buttonBar else { return }
                for case let b as NSButton in bar.arrangedSubviews where b.title == name {
                    b.performClick(nil)
                    return
                }
            }
        }
    }

    // ── 事件流查看器（先生 2026-09-26：不再依赖系统给 .jsonl 指定的打开程序）──
    func eventsText(_ n: Int) -> NSAttributedString {
        let all = allEvents()
        let tail = Array(all.suffix(n).reversed())
        let s = NSMutableAttributedString()
        s.append(para("📜 通知事件流　最近 \(tail.count) 条 / 共 \(all.count) 条　（新 → 旧）", 17, true, .labelColor, 2))
        s.append(para(eventsPath, 10, false, .tertiaryLabelColor, 12))
        if tail.isEmpty {
            s.append(para("（暂无事件）", 13, false, .secondaryLabelColor, 8))
            return s
        }
        for e in tail {
            let persona = (e["persona"] as? String) ?? ""
            let level = (e["level"] as? String) ?? "info"
            let color: NSColor
            switch level {
            case "critical": color = .systemRed
            case "alert": color = .systemOrange
            case "warn": color = .systemYellow
            case "progress": color = .systemTeal
            default: color = .secondaryLabelColor
            }
            let h = (e["hash"] as? String) ?? "-"
            let short = h.count > 8 ? String(h.prefix(8)) : h
            var flags: [String] = []
            if isTrue(e["deduped"]) { flags.append("重复抑制") }
            if isTrue(e["muted"]) { flags.append("夜间静音") }
            if !isTrue(e["delivered"]) && flags.isEmpty { flags.append("未投递") }
            let head = "\(LEVEL[level] ?? level)　\(EMOJI[persona] ?? "·")　\(WHO[persona] ?? "系统")"
                + "　·　\(e["component"] as? String ?? "-")　·　\(e["ts"] as? String ?? "")　·　#\(short)"
                + (flags.isEmpty ? "" : "　[\(flags.joined(separator: " · "))]")
            s.append(para(head, 11, false, color, 2))
            s.append(para((e["title"] as? String) ?? "-", 14, true, .labelColor, 2))
            let msg = (e["message"] as? String) ?? ""
            if !msg.isEmpty { s.append(para(msg, 12, false, .secondaryLabelColor, 8)) }
            s.append(para("────────────────────────────────", 9, false, .quaternaryLabelColor, 4))
        }
        return s
    }

    /// 未确认告警摘要（把原 Kagemusha Alert.app 面板的「未确认告警」文本搬进动效窗标题）
    /// 依据：`notify.sh pending` 每条未确认告警的行以 "! " 开头（无则输出「（无未确认告警）」）
    func pendingSummary() -> String {
        let (_, out) = runNotifyCapture(["pending"])
        let n = out.split(separator: "\n").filter { $0.hasPrefix("! ") }.count
        return n == 0 ? "无未确认告警" : "未确认 \(n) 条"
    }

    func presentList() {
        let n = Int(opts["lines"] ?? "") ?? 200
        listLines = n
        var buttons: [(String, Selector)] = [("刷新", #selector(refreshList)),
                                             ("确认全部", #selector(ackAll(_:)))]
        if !curHash.isEmpty { buttons.append(("返回详情", #selector(backDetail))) }
        buttons.append(("关闭", #selector(closeWin)))
        present(title: "📜 通知事件流 · \(pendingSummary())", body: eventsText(n), buttons: buttons)
    }
    @objc func refreshList() { refreshListInPlace() }

    /// 事件流窗就地换内容（不重建窗口、不闪）：确认动画期间在遮罩后面刷新，手动「刷新」也用它
    func refreshListInPlace() {
        guard let tv = curText else { presentList(); return }
        tv.textStorage?.setAttributedString(eventsText(listLines))
        tv.window?.title = "📜 通知事件流 · \(pendingSummary())"
        guard let bar = buttonBar else { return }
        for case let b as NSButton in bar.arrangedSubviews {
            b.isEnabled = true
            if b.title.hasPrefix("✓ 已确认") {
                b.title = "确认全部"
                b.contentTintColor = nil
            }
        }
    }
    @objc func backDetail() { if !curHash.isEmpty { showDetail(curHash) } }

    func runNotify(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [notifySh] + args
        try? p.run()
        p.waitUntilExit()
    }

    /// 带退出码与输出的执行：确认动画要如实反映「确认成功/失败」，不靠猜
    func runNotifyCapture(_ args: [String]) -> (Int32, String) {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [notifySh] + args
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (127, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    static func ackCount(_ out: String) -> Int {
        guard let r = out.range(of: "已确认 ") else { return 0 }
        return Int(out[r.upperBound...].prefix { $0.isNumber }) ?? 0
    }

    // 先生 2026-09-29：只禁用「确认」类按钮。原来整排连坐，确认后连「复制全文 / 查看事件流 / 关闭」都点不动。
    func disableBar() {
        guard let bar = buttonBar else { return }
        for case let b as NSButton in bar.arrangedSubviews where b.title.contains("确认") { b.isEnabled = false }
    }

    // 先生 2026-09-27：确认要有动画，表明该项已经确定了
    @objc func ackNow(_ sender: NSButton) {
        let ev = NSApp.currentEvent
        appLog(["ev": "ackNow", "btn": sender.title, "hash": curHash,
                "eventType": ev == nil ? "nil" : String(ev!.type.rawValue),
                "appActive": NSApp.isActive, "keyWindow": win?.isKeyWindow ?? false,
                "mouse": "\(Int(NSEvent.mouseLocation.x)),\(Int(NSEvent.mouseLocation.y))",
                "evTs": ev?.timestamp ?? -1])
        let h = curHash
        guard !h.isEmpty else { closeWin(); return }
        disableBar()
        sender.title = "✓ 已确认"
        sender.contentTintColor = .systemGreen
        let (rc, out) = runNotifyCapture(["ack", h])
        let n = Delegate.ackCount(out)
        let ok = (rc == 0)
        let note = ok ? (n > 0 ? "已写入确认记录（\(n) 条）" : "此前已确认，无需重复")
                      : "确认失败（rc=\(rc)）"
        guard let w = win else { return }
        // 先生 2026-09-29 令「我希望我来决定关闭」：确认后不再自动关窗，
        // 一律等他点「关闭」或窗口红点（此前确认动画结束就 closeWin，看着像自己关掉）。
        showConfirmOverlay(in: w, mark: ok ? "已确认 ✓" : "确认失败",
                           note: note, ok: ok, hold: animHold) {
            appLog(["ev": "ackNow-done-keep-window", "hash": h])
        }
    }

    @objc func ackAll(_ sender: NSButton) {
        disableBar()
        sender.title = "✓ 已确认全部"
        sender.contentTintColor = .systemGreen
        let (rc, out) = runNotifyCapture(["ack", "all"])
        let n = Delegate.ackCount(out)
        let ok = (rc == 0)
        let note = ok ? (n > 0 ? "共写入 \(n) 条确认记录" : "暂无未确认告警")
                      : "确认失败（rc=\(rc)）"
        guard let w = win else { return }
        // 先生 2026-09-27：原来 done 里重建整窗 ⇒ 又闪又慢；改为遮罩后原地刷新，卡片随即淡出
        showConfirmOverlay(in: w, mark: ok ? "已确认全部 ✓" : "确认失败",
                           note: note, ok: ok, hold: animHoldList,
                           midway: { [weak self] in self?.refreshListInPlace() }) { }
    }
    @objc func openLog() { presentList() }
    // 先生 2026-09-29：点「复制全文」剪贴板空 ⇒ 已堵两个真因：
    //   ① 原实现 `curBody?.string ?? ""`：curBody 为空时反而 clearContents 把剪贴板清成空且无声；
    //   ② `disableBar()` 连坐禁用整排按钮，先点「确认此条」后复制就完全没反应。
    @objc func copyAll(_ sender: NSButton) {
        let body = curBody?.string ?? ""
        let s = body.isEmpty ? (curText?.string ?? "") : body
        guard !s.isEmpty else {
            NSSound.beep()
            notifyCopyLog("skip: 正文字符数为 0，未动剪贴板")
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(s, forType: .string)
        item.setString(s, forType: NSPasteboard.PasteboardType("NSStringPboardType"))
        var ok = pb.writeObjects([item])
        if !ok { ok = pb.setString(s, forType: .string) }
        notifyCopyLog("write ok=\(ok) chars=\(s.count)")
        let old = sender.title
        sender.title = ok ? "✓ 已复制 \(s.count) 字" : "复制失败"
        sender.contentTintColor = ok ? .systemGreen : .systemRed
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            sender.title = old
            sender.contentTintColor = nil
        }
    }

    // 本轮修 ⌘C 的**端到端自测**（仅 KAGEMUSHA_SELFTEST=1）：先给正文设选区，
    // 再分别走「主菜单 key equivalent」与「本地按键兜底」两条路，核对剪贴板是否真被写入选区。
    // 只记长度与是否命中，不记正文内容（详情可能含敏感信息）。
    func cmdCEvent(windowNumber: Int) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                         timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: windowNumber, context: nil,
                         characters: "c", charactersIgnoringModifiers: "c",
                         isARepeat: false, keyCode: 8)
    }

    func runCmdCSelfTest(after seconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            guard let tv = self.curText, let w = self.win else {
                appLog(["ev": "selftest", "result": "no-view"])
                NSApp.terminate(nil)
                return
            }
            let full = tv.string as NSString
            let n = min(12, full.length)
            tv.setSelectedRange(NSRange(location: 0, length: n))
            let expect = full.substring(with: NSRange(location: 0, length: n))
            appLog(["ev": "selftest", "result": "armed", "bodyChars": full.length, "selChars": n])

            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("__sentinel__", forType: .string)
            let menuHandled = NSApp.mainMenu?.performKeyEquivalent(with: self.cmdCEvent(windowNumber: w.windowNumber)!) ?? false
            let pbMenu = NSPasteboard.general.string(forType: .string) ?? "<nil>"
            appLog(["ev": "selftest", "result": "menu-path", "handled": menuHandled,
                    "matched": pbMenu == expect, "gotChars": pbMenu.count])

            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("__sentinel__", forType: .string)
            if let ev = self.cmdCEvent(windowNumber: w.windowNumber) { NSApp.postEvent(ev, atStart: false) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                let pbMon = NSPasteboard.general.string(forType: .string) ?? "<nil>"
                appLog(["ev": "selftest", "result": "monitor-path",
                        "matched": pbMon == expect, "gotChars": pbMon.count])
                NSApp.terminate(nil)
            }
        }
    }

    // 复制动作自证：即使 UI 反馈看不见，也留下可核查的一行（只记成败与字数，不记正文）
    func notifyCopyLog(_ msg: String, kind: String = "copyAll") {
        let dir = "\(NSHomeDirectory())/.dsh/logs"
        let p = "\(dir)/kagemusha-notify.log"
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(kind) \(msg)\n"
        if !FileManager.default.fileExists(atPath: dir) {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        if let fh = FileHandle(forWritingAtPath: p) {
            fh.seekToEndOfFile()
            fh.write(line.data(using: .utf8) ?? Data())
            try? fh.close()
        } else {
            try? line.write(toFile: p, atomically: true, encoding: .utf8)
        }
    }
    // ── 先生 2026-09-29：详情窗正文「鼠标选中 + ⌘C」复制不了 ─────────────────
    // 根因：本 App 是 accessory（无菜单栏），且此前**从未设置 NSApp.mainMenu**；
    //   AppKit 的 ⌘C/⌘A 靠主菜单 key equivalent 派发到响应链 ⇒ 没有菜单，正文
    //   视图再 isSelectable=true 也永远收不到 ⌘C（而「复制全文」按钮一直正常）。
    // 处置：① 装隐身「编辑」菜单（拷贝/全选）；② 另挂本地按键兜底；两路都写自证日志。
    func installEditMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "隐藏 Kagemusha Notify",
                        action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 Kagemusha Notify",
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "编辑")
        let ci = NSMenuItem(title: "拷贝", action: #selector(copySelection(_:)), keyEquivalent: "c")
        ci.target = self
        let ai = NSMenuItem(title: "全选", action: #selector(selectAllBody(_:)), keyEquivalent: "a")
        ai.target = self
        edit.addItem(ci)
        edit.addItem(ai)
        editItem.submenu = edit
        NSApp.mainMenu = main
        appLog(["ev": "edit-menu-installed", "topItems": main.numberOfItems])
    }

    func installCopyKeyMonitor() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard let self = self else { return ev }
            let mods = ev.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard mods.contains(.command), !mods.contains(.shift), !mods.contains(.option),
                  let ch = ev.charactersIgnoringModifiers?.lowercased() else { return ev }
            if ch == "c" { self.copySelection(ev); return nil }
            if ch == "a" { self.selectAllBody(ev); return nil }
            return ev
        }
        appLog(["ev": "copy-key-monitor-installed"])
    }

    /// ⌘C：只复制正文里**已选中的那一段**（与「复制全文」区分）
    @objc func copySelection(_ sender: Any?) {
        guard let tv = curText else { NSSound.beep(); return }
        let full = tv.string as NSString
        let sel = tv.selectedRange()
        guard sel.length > 0, sel.location + sel.length <= full.length else {
            NSSound.beep()
            notifyCopyLog("无选区，正文=\(full.length) 字符", kind: "cmdC")
            return
        }
        let picked = full.substring(with: sel)
        let pb = NSPasteboard.general
        pb.clearContents()
        var ok = pb.setString(picked, forType: .string)
        if !ok {
            let item = NSPasteboardItem()
            item.setString(picked, forType: .string)
            ok = pb.writeObjects([item])
        }
        notifyCopyLog("选区=\(picked.count) 字符 ok=\(ok)", kind: "cmdC")
    }

    @objc func selectAllBody(_ sender: Any?) {
        curText?.selectAll(nil)
        notifyCopyLog("全选=\(curText?.string.count ?? 0) 字符", kind: "cmdA")
    }

    @objc func closeWin() {
        // 先生 2026-09-29：把「谁关的窗」也记下来（真人点击 / 代码），便于下次复现时定性
        let ev = NSApp.currentEvent
        appLog(["ev": "closeWin", "eventType": ev == nil ? "nil" : String(ev!.type.rawValue),
                "mouse": "\(Int(NSEvent.mouseLocation.x)),\(Int(NSEvent.mouseLocation.y))",
                "evTs": ev?.timestamp ?? -1])
        win?.close()
    }
    func applicationWillTerminate(_ n: Notification) { appLog(["ev": "willTerminate", "mode": mode]) }
    func windowWillClose(_ n: Notification) {
        appLog(["ev": "windowWillClose", "windowTitle": (n.object as? NSWindow)?.title ?? "?"])
        curText = nil
        NSApp.terminate(nil)
    }

    // 点击横幅 → 详情
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let h = response.notification.request.identifier
        DispatchQueue.main.async { self.showDetail(h) }
        done()
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound, .list])
    }
}

let o = parseArgs()
let d = Delegate()
d.mode = o["_cmd"] ?? ""
d.opts = o
let app = NSApplication.shared
app.delegate = d
app.run()
