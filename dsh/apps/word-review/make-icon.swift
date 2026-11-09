// Word Review 应用图标生成器（无依赖，swiftc 直编）
// 设计：macOS 圆角方（占画布 80.4%）+ 暖琥珀→暖橘渐变 + 白色玻璃卡片（叠一张）+ 深棕圆体 A
import AppKit

let INK   = NSColor(srgbRed: 0.325, green: 0.180, blue: 0.055, alpha: 1)   // 深暖棕
let TOP   = NSColor(srgbRed: 0.996, green: 0.845, blue: 0.520, alpha: 1)   // 暖琥珀
let BOT   = NSColor(srgbRed: 0.930, green: 0.530, blue: 0.205, alpha: 1)   // 暖橘

func roundedFont(_ size: CGFloat) -> NSFont {
    let base = NSFont.systemFont(ofSize: size, weight: .heavy)
    guard let d = base.fontDescriptor.withDesign(.rounded) else { return base }
    return NSFont(descriptor: d, size: size) ?? base
}

func render(_ S: CGFloat) -> NSImage {
    let img = NSImage(size: NSSize(width: S, height: S))
    img.lockFocus()
    defer { img.unlockFocus() }
    guard let ctx = NSGraphicsContext.current else { return img }
    ctx.imageInterpolation = .high

    // ── 底：macOS 图标网格 ──
    let m = S * 0.0977
    let shape = NSRect(x: m, y: m, width: S - 2 * m, height: S - 2 * m)
    let sq = NSBezierPath(roundedRect: shape, xRadius: shape.width * 0.2245,
                          yRadius: shape.width * 0.2245)
    NSGradient(colors: [TOP, BOT])?.draw(in: sq, angle: -90)

    // 顶部高光
    ctx.saveGraphicsState()
    sq.addClip()
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.26),
                        NSColor.white.withAlphaComponent(0.0)])?
        .draw(in: NSRect(x: m, y: shape.midY, width: shape.width, height: shape.height / 2), angle: -90)
    ctx.restoreGraphicsState()

    // ── 后面那张卡（堆叠感） ──
    let cw = S * 0.470, ch = S * 0.560
    let off = S * 0.034
    let back = NSRect(x: (S - cw) / 2 + off, y: (S - ch) / 2 - S * 0.012 + off, width: cw, height: ch)
    let cr = S * 0.068
    let backPath = NSBezierPath(roundedRect: back, xRadius: cr, yRadius: cr)
    NSColor.white.withAlphaComponent(0.16).setFill(); backPath.fill()
    NSColor.white.withAlphaComponent(0.30).setStroke()
    backPath.lineWidth = max(1, S * 0.012); backPath.stroke()

    // ── 前面那张卡 ──
    let card = NSRect(x: (S - cw) / 2, y: (S - ch) / 2 - S * 0.012, width: cw, height: ch)
    let cardPath = NSBezierPath(roundedRect: card, xRadius: cr, yRadius: cr)
    let sh = NSShadow()
    sh.shadowColor = NSColor(srgbRed: 0.45, green: 0.24, blue: 0.04, alpha: 0.30)
    sh.shadowOffset = NSSize(width: 0, height: -S * 0.016)
    sh.shadowBlurRadius = S * 0.036
    ctx.saveGraphicsState(); sh.set()
    NSColor.white.withAlphaComponent(0.22).setFill(); cardPath.fill()
    ctx.restoreGraphicsState()
    NSColor.white.withAlphaComponent(0.46).setStroke()
    cardPath.lineWidth = max(1, S * 0.013); cardPath.stroke()

    // ── 圆体 A ──
    let fs = S * 0.395
    let text = NSAttributedString(string: "A", attributes: [
        .font: roundedFont(fs), .foregroundColor: INK])
    let ts = text.size()
    text.draw(at: NSPoint(x: card.midX - ts.width / 2, y: card.midY - ts.height / 2))
    return img
}

func save(_ img: NSImage, px: Int, to path: String) {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    img.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.restoreGraphicsState()
    if let d = rep.representation(using: .png, properties: [:]) {
        try? d.write(to: URL(fileURLWithPath: path))
    }
}

let dir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon"
try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
let set = "\(dir)/WordReview.iconset"
try? FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
let pairs: [(String, Int)] = [("icon_16x16", 16), ("icon_16x16@2x", 32),
                              ("icon_32x32", 32), ("icon_32x32@2x", 64),
                              ("icon_128x128", 128), ("icon_128x128@2x", 256),
                              ("icon_256x256", 256), ("icon_256x256@2x", 512),
                              ("icon_512x512", 512), ("icon_512x512@2x", 1024)]
for (name, px) in pairs { save(render(CGFloat(px)), px: px, to: "\(set)/\(name).png") }
save(render(1024), px: 1024, to: "\(dir)/icon-preview-1024.png")
save(render(128), px: 128, to: "\(dir)/icon-preview-128.png")
save(render(32), px: 32, to: "\(dir)/icon-preview-32.png")
print("iconset 已生成：\(set)")
