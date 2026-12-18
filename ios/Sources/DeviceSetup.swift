// SPDX-License-Identifier: GPL-2.0-or-later
//
// DeviceSetup.swift
// 手机上完成「装系统」需要的一切：导入固件 / NVRAM / 磁盘镜像，下载、校验、建盘、
// 以及把 .hvsparse 解包成真正可挂载的 windows11.img。
//
// 设计约束：不依赖电脑、不依赖越狱、不调用任何外部二进制。
// 所有文件都落在 Documents/Machines/Win11（开启 UIFileSharing 后可从「文件」App 直接拖）。

import Foundation
import Combine
import UIKit

enum SetupArtifact: String, CaseIterable, Identifiable {
    case codeFD = "code.fd"
    case varsFD = "vars.fd"
    case disk   = "windows11.hvsparse"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .codeFD: return "UEFI 固件 code.fd"
        case .varsFD: return "UEFI 变量 vars.fd"
        case .disk:   return "Windows 磁盘 windows11.hvsparse"
        }
    }

    var hint: String {
        switch self {
        case .codeFD: return "EDK2 ArmVirtQemu 的 AARCH64 固件，64MB，只读"
        case .varsFD: return "64MB NVRAM。没有现成文件时 App 可直接生成"
        case .disk:   return "已置备的 Windows 11 ARM64 系统盘（稀疏打包格式）"
        }
    }

    var expectedBytes: Int64? {
        switch self {
        case .codeFD: return 64 << 20
        case .varsFD: return 64 << 20
        case .disk:   return nil
        }
    }
}

@MainActor
final class DeviceSetup: ObservableObject {

    static let shared = DeviceSetup()

    @Published var artifacts: [SetupArtifact: Int64] = [:]
    /// 机内自建生成的安装介质 installer.img（路线 B）；与系统盘二者居其一即可引导。
    @Published var installerBytes: Int64? = nil
    @Published var busy: String? = nil
    @Published var progress: Double = 0
    @Published var message: String = ""

    let machineDir: URL

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        machineDir = docs.appendingPathComponent("Machines/Win11", isDirectory: true)
        refresh()
    }

    // MARK: - 状态

    func refresh() {
        var found: [SetupArtifact: Int64] = [:]
        for a in SetupArtifact.allCases {
            let p = machineDir.appendingPathComponent(a.rawValue).path
            if let attrs = try? FileManager.default.attributesOfItem(atPath: p),
               let size = attrs[.size] as? NSNumber {
                found[a] = size.int64Value
            }
        }
        artifacts = found
        let installer = machineDir.appendingPathComponent("installer.img").path
        installerBytes = (try? FileManager.default.attributesOfItem(atPath: installer))
            .flatMap { $0[.size] as? NSNumber }?.int64Value
        // 路线 B 自建的空白系统盘 windows11.img 也算系统盘就位
        let rawImg = machineDir.appendingPathComponent("windows11.img").path
        if let attrs = try? FileManager.default.attributesOfItem(atPath: rawImg),
           let size = attrs[.size] as? NSNumber, size.int64Value >= 64 << 20 {
            found[.disk] = size.int64Value
            artifacts = found
        }
    }

    var missing: [SetupArtifact] {
        SetupArtifact.allCases.filter { artifacts[$0] == nil }
    }

    var hasInstallerMedia: Bool { installerBytes != nil }

    var isReady: Bool {
        guard artifacts[.codeFD] != nil, artifacts[.varsFD] != nil else { return false }
        // 已置备系统盘，或机内生成的安装介质，二者居其一即可启动
        return artifacts[.disk] != nil || hasInstallerMedia
    }

    func sizeText(for a: SetupArtifact) -> String {
        guard let b = artifacts[a] else { return "未导入" }
        return ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }

    // MARK: - 目录与建盘

    @discardableResult
    func ensureMachineDir() throws -> URL {
        try FileManager.default.createDirectory(at: machineDir, withIntermediateDirectories: true)
        return machineDir
    }

    /// EDK2 的变量区。优先用 App 内置的模板（保真），没有就写全零 64MB，
    /// 固件检测到空存储会自己重建默认变量表。
    func generateNVRAM() throws {
        try ensureMachineDir()
        let dst = machineDir.appendingPathComponent(SetupArtifact.varsFD.rawValue)
        if FileManager.default.fileExists(atPath: dst.path) { return }

        if let tpl = Bundle.main.url(forResource: "vars-template", withExtension: "fd") {
            try FileManager.default.copyItem(at: tpl, to: dst)
        } else {
            FileManager.default.createFile(atPath: dst.path, contents: nil)
            let h = try FileHandle(forWritingTo: dst)
            try h.truncate(atOffset: UInt64(SetupArtifact.varsFD.expectedBytes ?? 0))
            try h.close()
        }
        refresh()
        message = "已生成 vars.fd"
    }

    // MARK: - 导入（文件 App / AirDrop）

    /// 调用方需先 startAccessingSecurityScopedResource()
    func importFile(from url: URL, as artifact: SetupArtifact) throws {
        try ensureMachineDir()
        let dst = machineDir.appendingPathComponent(artifact.rawValue)
        if FileManager.default.fileExists(atPath: dst.path) {
            try FileManager.default.removeItem(at: dst)
        }
        try FileManager.default.copyItem(at: url, to: dst)
        do {
            try validate(artifact)
        } catch {
            try? FileManager.default.removeItem(at: dst)
            throw error
        }
        refresh()
        message = "已导入 \(artifact.rawValue)"
    }

    // MARK: - 下载（纯手机操作的主路径）

    func download(_ remote: URL, as artifact: SetupArtifact) async {
        busy = "下载 \(artifact.rawValue)"
        progress = 0
        defer { busy = nil }

        do {
            try ensureMachineDir()
            let dst = machineDir.appendingPathComponent(artifact.rawValue + ".part")
            try? FileManager.default.removeItem(at: dst)

            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 60
            let (tmp, resp) = try await URLSession(configuration: cfg).download(from: remote)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw NSError(domain: "Setup", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)"])
            }
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.moveItem(at: tmp, to: dst)

            let final = machineDir.appendingPathComponent(artifact.rawValue)
            try? FileManager.default.removeItem(at: final)
            try FileManager.default.moveItem(at: dst, to: final)
            try validate(artifact)
            refresh()
            message = "已下载 \(artifact.rawValue)"
        } catch {
            message = "下载失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 校验

    private func validate(_ artifact: SetupArtifact) throws {
        let p = machineDir.appendingPathComponent(artifact.rawValue)
        let attrs = try FileManager.default.attributesOfItem(atPath: p.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        switch artifact {
        case .codeFD:
            guard size >= 1 << 20, size <= 128 << 20 else {
                throw err("code.fd 大小异常（\(size) 字节），应为 64MB 级固件")
            }
            // EDK2 发布的 AAVMF_CODE.fd / QEMU_EFI.fd 是 FD 封装（0x0004 0x0014 开头，
            // 内部 firmware volume 约在 0x1000 处、PEI 的 PE 镜像更靠后），并不以 MZ 开头。
            // 只认 MZ 会把官方固件误判为非法，所以 FD 与 PE 两种头都放行。
            let head = try FileHandle(forReadingFrom: p).read(upToCount: 2)
            let isPE = head?.first == 0x4D && head?.last == 0x5A
            let isFD = head?.first == 0x00 && head?.last == 0x04
            guard isPE || isFD else {
                throw err("code.fd 既不是 EDK2 固件（FD 头）也不是 PE 镜像")
            }
        case .varsFD:
            guard size >= 1 << 20 else { throw err("vars.fd 过小") }
        case .disk:
            guard size > 1 << 30 else { throw err("磁盘镜像小于 1GB，不像系统盘") }
            let magic = try FileHandle(forReadingFrom: p).read(upToCount: 8)
            if magic == "HVSPARSE".data(using: .ascii) { return }
            // 也允许直接是 raw 镜像；但文件名必须是 hvsparse，启动前会按名字找
            throw err("不是 HVSPARSE 格式。请在电脑上先跑 scripts/provision_windows_arm64.py 打包")
        }
    }

    private func err(_ s: String) -> NSError {
        NSError(domain: "Setup", code: -2, userInfo: [NSLocalizedDescriptionKey: s])
    }

    // MARK: - 空间

    func freeDiskBytes() -> Int64 {
        let v = try? machineDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    func checkSpace(forGB gb: Int) -> Bool {
        freeDiskBytes() > Int64(gb) * 1024 * 1024 * 1024
    }
}
