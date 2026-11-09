// vision-ocr.swift — 基于 Apple Vision 的精确 OCR 助手（2026-11-09）
// 用法: vision-ocr [--langs zh-Hans,en] [--fast] [--no-correct] IMG [IMG ...]
// 输出: 每张图一行 JSON {"file","text","conf","lines","chars"}
// conf = 各识别行置信度的均值（0..1）；text 按行拼接（保留换行）。
import Foundation
import Vision
import ImageIO
import CoreGraphics

struct Out: Codable {
    let file: String
    let text: String
    let conf: Double
    let lines: Int
    let chars: Int
    let err: String?
}

var langs: [String] = ["zh-Hans", "en-US"]
var level: VNRequestTextRecognitionLevel = .accurate
var correct = true
var files: [String] = []

var i = 1
let argv = CommandLine.arguments
while i < argv.count {
    let a = argv[i]
    switch a {
    case "--langs":
        i += 1
        if i < argv.count { langs = argv[i].split(separator: ",").map { String($0) } }
    case "--fast":
        level = .fast
    case "--no-correct":
        correct = false
    case "--help":
        print("用法: vision-ocr [--langs zh-Hans,en-US] [--fast] [--no-correct] IMG...")
        exit(0)
    default:
        files.append(a)
    }
    i += 1
}

if files.isEmpty {
    FileHandle.standardError.write("vision-ocr: 缺少图片路径\n".data(using: .utf8)!)
    exit(2)
}

func ocr(_ path: String) -> Out {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
    else {
        return Out(file: path, text: "", conf: 0, lines: 0, chars: 0, err: "cannot-load-image")
    }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = level
    req.recognitionLanguages = langs
    req.usesLanguageCorrection = correct
    if #available(macOS 13.0, *) { req.automaticallyDetectsLanguage = true }

    let handler = VNImageRequestHandler(cgImage: img, options: [:])
    do {
        try handler.perform([req])
    } catch {
        return Out(file: path, text: "", conf: 0, lines: 0, chars: 0, err: "vision-error")
    }
    guard let obs = req.results else {
        return Out(file: path, text: "", conf: 0, lines: 0, chars: 0, err: "no-result")
    }
    var lines: [String] = []
    var confs: [Double] = []
    for o in obs {
        guard let c = o.topCandidates(1).first else { continue }
        lines.append(c.string)
        confs.append(Double(c.confidence))
    }
    let mean = confs.isEmpty ? 0 : confs.reduce(0, +) / Double(confs.count)
    let text = lines.joined(separator: "\n")
    return Out(file: path, text: text, conf: mean, lines: lines.count,
               chars: text.count, err: nil)
}

let enc = JSONEncoder()
enc.outputFormatting = []
for f in files {
    let o = ocr(f)
    if let d = try? enc.encode(o), let s = String(data: d, encoding: .utf8) {
        print(s)
    }
    fflush(stdout)
}
