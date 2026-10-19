// dsh-permission-audit —— 用 macOS 官方 preflight API 采集本进程的权限状态。
//
// 设计约束（2026-10-19 实证）：TCC.db 在 macOS 26/27 上连 root 都读不到
// （authorization denied / Operation not permitted），因此任何"读库审计"都不可行。
// 唯一可靠的信息源是系统公开的 preflight 查询接口：它们只报告状态，不触发弹窗。
//
// 用法：
//   dsh-permission-audit            # JSON（单行对象）
//   dsh-permission-audit --table    # 人读表格
//   dsh-permission-audit --keys     # 只输出 key=status，供 shell 比对

import Foundation
import CoreGraphics
import ApplicationServices
import AVFoundation
import Photos
import Contacts
import EventKit
import Speech
import CoreBluetooth

// MARK: - 状态枚举映射（直接读 rawValue，避免不同 SDK 的 case 名差异）

func name(_ raw: Int, _ table: [Int: String]) -> String {
    table[raw] ?? "unknown(\(raw))"
}

let fourState: [Int: String] = [0: "notDetermined", 1: "restricted", 2: "denied", 3: "authorized"]
let fiveState: [Int: String] = [0: "notDetermined", 1: "restricted", 2: "denied", 3: "authorized", 4: "limited"]
let ekState: [Int: String] = [0: "notDetermined", 1: "restricted", 2: "denied", 3: "authorized", 4: "fullAccess", 5: "writeOnly"]
let speechState: [Int: String] = [0: "notDetermined", 1: "denied", 2: "restricted", 3: "authorized"]
let btState: [Int: String] = [0: "notDetermined", 1: "restricted", 2: "denied", 3: "allowedAlways"]

// MARK: - 采集

var rows: [(key: String, status: String, source: String, risk: String)] = []

// 1. 屏幕录制 —— CGPreflightScreenCaptureAccess() 仅查询，不弹窗
let screenOK = CGPreflightScreenCaptureAccess()
rows.append(("screen_recording",
             screenOK ? "granted" : "not_granted",
             "CGPreflightScreenCaptureAccess()",
             "high"))

// 2. 辅助功能 —— AXIsProcessTrusted() 仅查询
let axOK = AXIsProcessTrusted()
rows.append(("accessibility",
             axOK ? "granted" : "not_granted",
             "AXIsProcessTrusted()",
             "high"))

// 3. 完全磁盘访问 —— 无官方 preflight API，用"受保护路径 open 的非侵入探测"代替。
//    关键：EPERM/EACCES = 未授权；成功 = 已授权；ENOENT = 无法判定（不能当成未授权）。
var fdaStatus = "unknown"
var fdaNote = "open(/Library/Application Support/com.apple.TCC/TCC.db)"
let fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
if fd >= 0 {
    close(fd)
    fdaStatus = "granted"
    fdaNote += " → OK"
} else {
    let e = errno
    if e == EPERM || e == EACCES {
        fdaStatus = "not_granted"
        fdaNote += " → EPERM"
    } else {
        fdaNote += " → errno=\(e)"
    }
}
rows.append(("full_disk_access", fdaStatus, fdaNote, "critical"))

// 4. 照片
rows.append(("photos",
             name(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue, fiveState),
             "PHPhotoLibrary.authorizationStatus(.readWrite)",
             "high"))

// 5/6. 相机 / 麦克风（本轮未真正发起采集，纯查询）
rows.append(("camera",
             name(AVCaptureDevice.authorizationStatus(for: .video).rawValue, fiveState),
             "AVCaptureDevice.authorizationStatus(.video)",
             "medium"))
rows.append(("microphone",
             name(AVCaptureDevice.authorizationStatus(for: .audio).rawValue, fiveState),
             "AVCaptureDevice.authorizationStatus(.audio)",
             "medium"))

// 7. 通讯录
rows.append(("contacts",
             name(CNContactStore.authorizationStatus(for: .contacts).rawValue, fiveState),
             "CNContactStore.authorizationStatus(.contacts)",
             "high"))

// 8/9. 日历 / 提醒
rows.append(("calendars",
             name(EKEventStore.authorizationStatus(for: .event).rawValue, ekState),
             "EKEventStore.authorizationStatus(.event)",
             "medium"))
rows.append(("reminders",
             name(EKEventStore.authorizationStatus(for: .reminder).rawValue, ekState),
             "EKEventStore.authorizationStatus(.reminder)",
             "medium"))

// 10. 语音识别
rows.append(("speech_recognition",
             name(SFSpeechRecognizer.authorizationStatus().rawValue, speechState),
             "SFSpeechRecognizer.authorizationStatus()",
             "medium"))

// 11. 蓝牙（macOS 11+）
if #available(macOS 11.0, *) {
    rows.append(("bluetooth",
                 name(CBManager.authorization.rawValue, btState),
                 "CBManager.authorization",
                 "medium"))
}

// MARK: - 输出

func tableOutput() {
    let wKey = rows.map { $0.key.count }.max() ?? 10
    let wStatus = rows.map { $0.status.count }.max() ?? 8
    print("PERMISSION".padding(toLength: wKey, withPad: " ", startingAt: 0)
          + "  " + "STATUS".padding(toLength: wStatus, withPad: " ", startingAt: 0)
          + "  SOURCE")
    for r in rows {
        print(r.key.padding(toLength: wKey, withPad: " ", startingAt: 0)
              + "  " + r.status.padding(toLength: wStatus, withPad: " ", startingAt: 0)
              + "  " + r.source)
    }
}

let args = Set(CommandLine.arguments.dropFirst())

if args.contains("--keys") {
    for r in rows { print("\(r.key)=\(r.status)") }
} else if args.contains("--table") {
    tableOutput()
} else {
    var perms: [String: [String: String]] = [:]
    for r in rows {
        perms[r.key] = ["status": r.status, "source": r.source, "risk": r.risk]
    }
    let payload: [String: Any] = [
        "ts": ISO8601DateFormatter().string(from: Date()),
        "host": ProcessInfo.processInfo.hostName,
        "pid": getpid(),
        "exe": CommandLine.arguments[0],
        "permissions": perms,
    ]
    let pretty = args.contains("--pretty")
    let opts: JSONSerialization.WritingOptions = pretty ? [.sortedKeys, .prettyPrinted] : [.sortedKeys]
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: opts),
       let s = String(data: data, encoding: .utf8) {
        print(s)
    }
}
