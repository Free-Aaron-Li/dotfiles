// cg-display-set —— 把某块 CoreGraphics 显示器的模式钉成指定 <宽>x<高>@<背衬像素宽>，或读取当前模式
//
// 用法：
//   cg-display-set <displayID> <width> <height> <pixelWidth>   # 设置（pixelWidth 0 = 任意）
//   cg-display-set --current <displayID>                      # 读取：打印 "<宽> <高> <背衬宽>"
//
//   例：cg-display-set 24 1280 800 2560     # HiDPI 2×：界面元素放大一倍，背衬 2560x1600（当前采用）
//       cg-display-set 24 2560 1600 2560    # 1:1 / LoDPI：最锐但元素只有一半大
//       cg-display-set 24 1920 1080 3840    # HiDPI 2×，背衬 3840x2160
//
// 存在的理由：BetterDisplay 重建虚拟屏后模式会回到别的档位，而 end-to-end 串流要求
// 「虚拟屏背衬像素 == 编码分辨率 == 客户端分辨率」。同名模式并存（1280x800 既有
// pixelWidth=1280 也有 2560），只用宽高选会选错 ⇒ 必须带 pixelWidth 判据。
// 隐藏模式必须传 kCGDisplayShowDuplicateLowResolutionModes 才枚举得到。

import CoreGraphics
import Foundation

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(2)
}

func describe(_ mode: CGDisplayMode?) -> String {
    guard let m = mode else { return "nil" }
    return "\(m.width)x\(m.height) px=\(m.pixelWidth)x\(m.pixelHeight) @\(Int(m.refreshRate.rounded()))Hz"
}

let args = CommandLine.arguments

if args.count >= 3, args[1] == "--current" {
    guard let did = UInt32(args[2]) else { fail("usage: cg-display-set --current <displayID>") }
    let display = CGDirectDisplayID(did)
    guard CGDisplayIsOnline(display) != 0 else { fail("显示 ID \(did) 不在线") }
    guard let m = CGDisplayCopyDisplayMode(display) else { fail("读不到显示 ID \(did) 的模式") }
    print("\(m.width) \(m.height) \(m.pixelWidth)")
    exit(0)
}

guard args.count >= 5,
      let did = UInt32(args[1]),
      let wantW = Int(args[2]),
      let wantH = Int(args[3]),
      let wantPx = Int(args[4]) else {
    fail("usage: cg-display-set <displayID> <width> <height> <pixelWidth>   (pixelWidth 0 = 任意)\n       cg-display-set --current <displayID>")
}

let display = CGDirectDisplayID(did)
guard CGDisplayIsOnline(display) != 0 else {
    fail("显示 ID \(did) 不在线（cg-display-id --list 查看现有 ID）")
}

let opts: [String: Any] = [kCGDisplayShowDuplicateLowResolutionModes as String: true]
guard let modes = CGDisplayCopyAllDisplayModes(display, opts as CFDictionary) as? [CGDisplayMode] else {
    fail("无法枚举显示 ID \(did) 的模式")
}

let candidates = modes.filter { m in
    guard m.width == wantW, m.height == wantH else { return false }
    if wantPx > 0 && m.pixelWidth != wantPx { return false }
    return true
}
guard let chosen = candidates.sorted(by: { a, b in
    let a60 = abs(a.refreshRate - 60) < 0.5 ? 0 : 1
    let b60 = abs(b.refreshRate - 60) < 0.5 ? 0 : 1
    if a60 != b60 { return a60 < b60 }
    let a1 = a.pixelWidth == a.width ? 0 : 1
    let b1 = b.pixelWidth == b.width ? 0 : 1
    if a1 != b1 { return a1 < b1 }
    return a.pixelWidth < b.pixelWidth
}).first else {
    fail("显示 ID \(did) 上找不到 \(wantW)x\(wantH) px=\(wantPx == 0 ? "任意" : String(wantPx)) 的模式")
}

var cfg: CGDisplayConfigRef?
let eBegin = CGBeginDisplayConfiguration(&cfg)
guard eBegin == .success else { fail("CGBeginDisplayConfiguration 失败：\(eBegin.rawValue)") }
let eSet = CGConfigureDisplayWithDisplayMode(cfg, display, chosen, nil)
guard eSet == .success else {
    _ = CGCancelDisplayConfiguration(cfg)
    fail("CGConfigureDisplayWithDisplayMode 失败：\(eSet.rawValue)")
}
let eDone = CGCompleteDisplayConfiguration(cfg, .forSession)
guard eDone == .success else { fail("CGCompleteDisplayConfiguration 失败：\(eDone.rawValue)") }

let now = CGDisplayCopyDisplayMode(display)
print("显示 \(did) → \(describe(now))   (请求 \(wantW)x\(wantH) px=\(wantPx == 0 ? "任意" : String(wantPx)))")
if let m = now, m.width != wantW || m.height != wantH {
    fail("设置后实际模式与请求不符")
}
