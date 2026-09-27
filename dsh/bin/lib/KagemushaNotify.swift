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

func appLog(_ obj: [String: Any]) {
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

final class Delegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, NSWindowDelegate {
    var mode = ""
    var opts: [String: String] = [:]
    var win: NSWindow?
    var curHash = ""
    var curBody: NSAttributedString?

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)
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
            // 被通知点击唤起：等 didReceive；8 秒没等到就退出
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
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
        let t = Double(opts["timeout"] ?? "0") ?? 0
        if t > 0 {
            // 必须用 asyncAfter：模态会话运行在 modalPanel runloop mode 下，
            // default-mode 的 Timer 在 runModal() 期间不会触发（超时失效）。
            DispatchQueue.main.asyncAfter(deadline: .now() + t) {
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
        guard let e = event(h) else {
            let a = NSAlert()
            a.messageText = "找不到这条事件的详情"
            a.informativeText = "hash \(h)\n事件流可能已轮转（只保留最近若干条）。"
            a.addButton(withTitle: "关闭")
            a.runModal()
            NSApp.terminate(nil)
            return
        }
        curHash = h
        let persona = (e["persona"] as? String) ?? "anna"
        present(title: "\(EMOJI[persona] ?? "") \(WHO[persona] ?? "通知") · 详情",
                body: detailText(e),
                buttons: [("确认此条", #selector(ackNow)),
                          ("复制全文", #selector(copyAll)),
                          ("查看事件流", #selector(openLog)),
                          ("关闭", #selector(closeWin))])
    }

    // 单窗口渲染：详情 / 事件流共用（换内容不叠窗；关旧窗时摘掉 delegate，避免误终止 App）
    func present(title: String, body: NSAttributedString, buttons: [(String, Selector)]) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 740),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = title
        w.delegate = self
        w.isReleasedWhenClosed = false   // ARC 下必须置 false，否则 close 后过度释放崩溃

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
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -10),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            bar.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -20),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            bar.heightAnchor.constraint(equalToConstant: 30),
        ])
        if let old = win {
            old.delegate = nil
            old.close()
        }
        win = w
        w.center()
        w.level = .floating
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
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

    func presentList() {
        let n = Int(opts["lines"] ?? "") ?? 200
        var buttons: [(String, Selector)] = [("刷新", #selector(refreshList)),
                                             ("确认全部", #selector(ackAll))]
        if !curHash.isEmpty { buttons.append(("返回详情", #selector(backDetail))) }
        buttons.append(("关闭", #selector(closeWin)))
        present(title: "📜 通知事件流", body: eventsText(n), buttons: buttons)
    }
    @objc func refreshList() { presentList() }
    @objc func backDetail() { if !curHash.isEmpty { showDetail(curHash) } }

    func runNotify(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [notifySh] + args
        try? p.run()
        p.waitUntilExit()
    }

    @objc func ackNow() {
        if !curHash.isEmpty { runNotify(["ack", curHash]) }
        closeWin()
    }
    @objc func ackAll() {
        runNotify(["ack", "all"])
        presentList()
    }
    @objc func openLog() { presentList() }
    @objc func copyAll() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(curBody?.string ?? "", forType: .string)
    }
    @objc func closeWin() { win?.close() }
    func windowWillClose(_ n: Notification) { NSApp.terminate(nil) }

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
