// Daily Deck 应用图标生成器（纯 AppKit，无第三方依赖）
//   构建：swiftc -O -o /tmp/dd-icon/make-icon make-icon.swift -framework AppKit
//   运行：/tmp/dd-icon/make-icon            → 写出 icon/DailyDeck.iconset 与三张预览图
//   合成：iconutil -c icns icon/DailyDeck.iconset -o icon/DailyDeck.icns
//   换字形只改 LETTER 一行。
import AppKit

let LETTER = "D"
let OUT = (NSHomeDirectory() as NSString).appendingPathComponent(".files/dsh/apps/daily-deck/icon")

// macOS 图标网格：形状占画布 80.4%，圆角 = 形状的 22.45%
let TOP = NSColor(srgbRed: 0.996, green: 0.845, blue: 0.520, alpha: 1)
let BOT = NSColor(srgbRed: 0.930, green: 0.530, blue: 0.205, alpha: 1)
let INK = NSColor(srgbRed: 0.325, green: 0.180, blue: 0.055, alpha: 1)
let TEAL = NSColor(srgbRed: 0.45, green: 0.83, blue: 0.75, alpha: 1)

func render(_ S: CGFloat) -> NSImage {
    let img = NSImage(size: NSSize(width: S, height: S))
    img.lockFocus()
    let side = S * 0.804
    let origin = (S - side) / 2
    let shape = NSRect(x: origin, y: origin, width: side, height: side)
    let radius = side * 0.2245

    // 底色渐变
    let squircle = NSBezierPath(roundedRect: shape, xRadius: radius, yRadius: radius)
    NSGradient(starting: TOP, ending: BOT)!.draw(in: squircle, angle: -90)

    // 顶部高光
    NSGraphicsContext.saveGraphicsState()
    squircle.addClip()
    let sheen = NSRect(x: shape.minX, y: shape.midY, width: shape.width, height: shape.height / 2)
    NSGradient(starting: NSColor(calibratedWhite: 1, alpha: 0.26),
               ending: NSColor(calibratedWhite: 1, alpha: 0))!.draw(in: sheen, angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // 两张叠放的玻璃卡：后卡偏青（指南），前卡暖白（单词）
    let cardW = side * 0.56, cardH = side * 0.66
    let back = NSRect(x: shape.midX - cardW / 2 + side * 0.034,
                      y: shape.midY - cardH / 2 + side * 0.034,
                      width: cardW, height: cardH)
    let front = NSRect(x: shape.midX - cardW / 2 - side * 0.012,
                       y: shape.midY - cardH / 2 - side * 0.012,
                       width: cardW, height: cardH)
    let backPath = NSBezierPath(roundedRect: back, xRadius: cardH * 0.10, yRadius: cardH * 0.10)
    TEAL.withAlphaComponent(0.20).setFill(); backPath.fill()
    TEAL.withAlphaComponent(0.42).setStroke(); backPath.lineWidth = S * 0.006; backPath.stroke()

    let shadow = NSShadow()
    shadow.shadowColor = NSColor(srgbRed: 0.45, green: 0.24, blue: 0.04, alpha: 0.30)
    shadow.shadowOffset = NSSize(width: 0, height: -S * 0.012)
    shadow.shadowBlurRadius = S * 0.03
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    let frontPath = NSBezierPath(roundedRect: front, xRadius: cardH * 0.10, yRadius: cardH * 0.10)
    NSColor(calibratedWhite: 1, alpha: 0.22).setFill(); frontPath.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSColor(calibratedWhite: 1, alpha: 0.46).setStroke()
    frontPath.lineWidth = S * 0.006
    frontPath.stroke()

    // 字母
    let base = NSFont.systemFont(ofSize: side * 0.40, weight: .heavy)
    var font = base
    if let d = base.fontDescriptor.withDesign(.rounded), let f = NSFont(descriptor: d, size: side * 0.40) { font = f }
    let ps = NSMutableParagraphStyle(); ps.alignment = .center
    let text = NSAttributedString(string: LETTER, attributes: [
        .font: font, .foregroundColor: INK, .paragraphStyle: ps])
    let h = text.size().height
    text.draw(in: NSRect(x: front.minX, y: front.midY - h / 2, width: front.width, height: h))

    img.unlockFocus()
    return img
}

/// 按精确像素重采样（lockFocus 走屏幕 2x 背衬，必须显式建位图，否则 iconset 尺寸翻倍）
func save(_ img: NSImage, px: Int, to path: String) {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    img.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else { return }
    try? png.write(to: URL(fileURLWithPath: path))
}

let fm = FileManager.default
let set = "\(OUT)/DailyDeck.iconset"
try? fm.createDirectory(atPath: set, withIntermediateDirectories: true)
let sizes: [(String, Int)] = [("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32),
                              ("icon_32x32@2x", 64), ("icon_128x128", 128), ("icon_128x128@2x", 256),
                              ("icon_256x256", 256), ("icon_256x256@2x", 512), ("icon_512x512", 512),
                              ("icon_512x512@2x", 1024)]
for (name, px) in sizes { save(render(CGFloat(px)), px: px, to: "\(set)/\(name).png") }
for px in [32, 128, 1024] { save(render(CGFloat(px)), px: px, to: "\(OUT)/icon-preview-\(px).png") }
print("ICON=ok \(set)")
