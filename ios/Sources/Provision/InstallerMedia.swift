// SPDX-License-Identifier: GPL-2.0-or-later
//
// InstallerMedia.swift
// imgbuild.c 的 Swift 封装：建盘、建目录、塞文件、收尾。
// 生成的是「单分区 GPT + FAT32」的安装介质，UEFI 认、WinPE 读得动。

import Foundation

enum InstallerMediaError: LocalizedError {
    case failed(Int32, String)
    case outOfSpace

    var errorDescription: String? {
        switch self {
        case .failed(let code, let msg): return "\(msg) (errno \(code))"
        case .outOfSpace: return "镜像空间不足"
        }
    }
}

private final class ProgressBox {
    let handler: (Double) -> Void
    init(_ h: @escaping (Double) -> Void) { handler = h }
}

private func imgbuildProgressTrampoline(_ done: UInt64, _ total: UInt64, _ opaque: UnsafeMutableRawPointer?) {
    guard let opaque else { return }
    let box = Unmanaged<ProgressBox>.fromOpaque(opaque).takeUnretainedValue()
    box.handler(total == 0 ? 1.0 : Double(done) / Double(total))
}

enum InstallerMedia {

    private static func check(_ rc: Int32, _ err: UnsafeMutablePointer<CChar>) throws {
        guard rc != 0 else { return }
        let msg = String(cString: err)
        throw InstallerMediaError.failed(-rc, msg.isEmpty ? "imgbuild 失败" : msg)
    }

    static func create(at url: URL, totalBytes: UInt64) throws {
        var err = [CChar](repeating: 0, count: 256)
        let rc = url.path.withCString { p in
            winimg_create(p, totalBytes, &err, err.count)
        }
        try check(Int32(rc), &err)
    }

    /* 空白稀疏目标盘：不写分区表，留给 WinPE 里的 Setup 自己分。 */
    static func createBlank(at url: URL, totalBytes: UInt64) throws {
        var err = [CChar](repeating: 0, count: 256)
        let rc = url.path.withCString { p in
            winimg_create_blank(p, totalBytes, &err, err.count)
        }
        try check(Int32(rc), &err)
    }

    static func mkdir(_ path: String) throws {
        var err = [CChar](repeating: 0, count: 256)
        let rc = path.withCString { winimg_mkdir($0) }
        try check(Int32(rc), &err)
    }

    static func addFile(_ path: String, from src: URL, progress: ((Double) -> Void)? = nil) throws {
        var err = [CChar](repeating: 0, count: 256)
        let box = progress.map { ProgressBox($0) }
        let opaque = box.map { Unmanaged.passUnretained($0).toOpaque() }
        defer { _ = box }   // 保持存活到调用结束

        let cb: winimg_progress_cb? = (progress == nil) ? nil : imgbuildProgressTrampoline
        let rc = path.withCString { vp in
            src.path.withCString { sp in
                winimg_add_file(vp, sp, cb, opaque)
            }
        }
        try check(Int32(rc), &err)
    }

    static func finish() throws {
        var err = [CChar](repeating: 0, count: 256)
        try check(Int32(winimg_close(&err, err.count)), &err)
    }

    static func abort() { winimg_abort() }

    static var freeBytes: UInt64 { winimg_free_bytes() }

    static var partitionOffset: UInt64 { winimg_partition_offset() }
}
