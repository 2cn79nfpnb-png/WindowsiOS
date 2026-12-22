// SPDX-License-Identifier: GPL-2.0-or-later
// WinLog.swift
// 运行日志 + 崩溃报告的 Swift 入口。日志目录固定在 Documents/LOG，
// 因为 Info.plist 开了 UIFileSharingEnabled / LSSupportsOpeningDocumentsInPlace，
// 用户可在「文件」App → 我的 iPhone → Windows 11 → LOG 直接取到：
//   app.log               运行日志（含 stdout/stderr、Swift fatalError 文本）
//   crash-<time>-<n>.txt  信号崩溃报告（PC/LR/寄存器/backtrace/slide）
//   exception-*.txt       ObjC 未捕获异常
// 出问题把整个 LOG 文件夹发给开发者即可定位。
import Foundation

enum WinLog {
    static let directory: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("LOG", isDirectory: true)
    }()

    static var directoryPath: String { directory.path }

    /// 必须最先调用（早于 VMViewModel / 视图构造），安装信号处理器与 stderr 重定向。
    static func install() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directory.path.withCString { winlog_init($0) }
        let readme = directory.appendingPathComponent("README.txt")
        if !FileManager.default.fileExists(atPath: readme.path) {
            let text = """
            WindowsiOS 日志目录

            app.log               运行日志（含 stdout/stderr、Swift fatalError 文本）
            crash-*.txt           闪退/崩溃报告（signal、si_addr、PC/LR/SP/FP、x0~x7、backtrace、slide）
            exception-*.txt       Objective-C 未捕获异常

            遇到闪退或报错时，把整个 LOG 文件夹（或最新的 crash-*.txt + app.log）发给开发者。
            """
            try? text.write(to: readme, atomically: true, encoding: .utf8)
        }
    }

    static var availableMB: Int { Int(winlog_available_mb()) }

    /// 一行紧凑的内存摘要：footprint 与距 jetsam 上限的剩余可用内存。
    static var memorySummary: String {
        "footprint=\(winlog_footprint_mb())MB avail=\(winlog_available_mb())MB"
    }

    static func info(_ tag: String, _ message: String) {
        tag.withCString { t in
            message.withCString { m in
                winlog_log(t, m)
            }
        }
    }
}
