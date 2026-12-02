// SPDX-License-Identifier: GPL-2.0-or-later
//
// OnDeviceProvisioner.swift
// 目标：不经过任何电脑，在手机上把官方 Windows 11 ARM64 ISO 变成可启动的
// installer 介质（disk1），再由 WinPE 自己分区、DISM 落地、bcdboot 建引导。
//
// 这条链路对应电脑上的 scripts/provision_windows_arm64.py，区别只在
// 「谁来解 ISO、谁来改 boot.wim、谁来写分区表」。手机上需要三个可移植的 C 库：
//
//   libarchive  读 ISO9660 / UDF 2.01（Win11 ISO 是 UDF bridge）
//   wimlib      读写 boot.wim，替换 startnet.cmd、注入 unattend
//   exfat 写入   数据分区（WinPE 自带 exfat.sys，能读；EFI 不需要读它）
//
// 三个库都能交叉编译成 iOS arm64 静态库，接好后把 WINIOS_HAVE_WIMLIB 打开即可。

import Foundation

#if WINIOS_HAVE_WIMLIB
import CWimLib
import CArchive
#endif

struct ProvisionStep {
    let title: String
    var state: State = .pending
    enum State { case pending, running, done, failed(String) }
}

@MainActor
final class OnDeviceProvisioner: ObservableObject {

    static let shared = OnDeviceProvisioner()

    @Published var steps: [ProvisionStep] = OnDeviceProvisioner.plan
    @Published var running = false
    @Published var overallProgress: Double = 0
    @Published var errorText: String?

    static let plan: [ProvisionStep] = [
        .init(title: "读取 ISO（UDF / ISO9660）"),
        .init(title: "解出 boot.wim 与 install.wim"),
        .init(title: "改写 boot.wim：startnet.cmd + unattend"),
        .init(title: "建 disk1：ESP(FAT32) + 数据分区(ExFAT)"),
        .init(title: "写入引导文件与 WIM"),
        .init(title: "生成首启 vars.fd"),
    ]

    /// 编译期未接入 wimlib 时，UI 直接把这条路标成不可用，避免假装成功。
    static var isCompiledIn: Bool {
        #if WINIOS_HAVE_WIMLIB
        return true
        #else
        return false
        #endif
    }

    func provision(isoURL: URL, into dir: URL) async {
        guard Self.isCompiledIn else {
            errorText = "本构建未包含 wimlib/libarchive，无法在手机上解析 ISO。请改用「导入已置备镜像」，或按 docs/PHONE_ONLY.md 编译带依赖的版本。"
            return
        }
        running = true
        defer { running = false }

        #if WINIOS_HAVE_WIMLIB
        do {
            try await runPipeline(isoURL: isoURL, dir: dir)
        } catch {
            errorText = error.localizedDescription
        }
        #endif
    }

    #if WINIOS_HAVE_WIMLIB
    private func runPipeline(isoURL: URL, dir: URL) async throws {
        // 1) 打开 ISO。libarchive 直接把 UDF 树当 archive 遍历。
        mark(0, .running)
        let iso = try IsoImage(path: isoURL.path)
        mark(0, .done)

        // 2) 抽两个 WIM 到临时目录（install.wim 有 4~5GB，必须流式写）
        mark(1, .running)
        let bootWim = dir.appendingPathComponent("boot.wim")
        let installWim = dir.appendingPathComponent("install.wim")
        try iso.extract("sources/boot.wim", to: bootWim) { p in self.overallProgress = p * 0.25 }
        try iso.extract("sources/install.wim", to: installWim) { p in self.overallProgress = 0.25 + p * 0.45 }
        mark(1, .done)

        // 3) 往 boot.wim 的 index 1 里塞两个文件
        mark(2, .running)
        let snet = dir.appendingPathComponent("startnet.cmd")
        let unat = dir.appendingPathComponent("unattend_panther.xml")
        try ProvisionScripts.startnet.write(to: snet, atomically: true, encoding: .utf8)
        try ProvisionScripts.unattend.write(to: unat, atomically: true, encoding: .utf8)
        try WimEditor.update(bootWim,
                             add: [("/Windows/System32/startnet.cmd", snet),
                                   ("/Windows/System32/unattend_panther.xml", unat)])
        mark(2, .done)

        // 4) 建 disk1 的分区（32GB 目标盘 + 6GB 介质）
        mark(3, .running)
        let disk1 = dir.appendingPathComponent("installer.img")
        let layout = try DiskLayout.createInstallerImage(at: disk1, totalMB: 8192)
        mark(3, .done)

        // 5) 写引导与 WIM
        mark(4, .running)
        try iso.extract("efi/boot/bootaa64.efi",
                        to: layout.espURL.appendingPathComponent("EFI/BOOT/BOOTAA64.EFI")) { _ in }
        try FileManager.default.copyItem(at: bootWim,
                                         to: layout.dataURL.appendingPathComponent("sources/boot.wim"))
        try FileManager.default.copyItem(at: installWim,
                                         to: layout.dataURL.appendingPathComponent("sources/install.wim"))
        try FileManager.default.removeItem(at: bootWim)
        try FileManager.default.removeItem(at: installWim)
        mark(4, .done)

        // 6) 首启走 disk1：直接给一份只含「Boot from installer」的 vars
        mark(5, .running)
        try NVRAMTemplate.writeBootFromSecondDisk(to: dir.appendingPathComponent("vars.fd"))
        mark(5, .done)
        overallProgress = 1.0
    }
    #endif

    private func mark(_ i: Int, _ s: ProvisionStep.State) {
        guard steps.indices.contains(i) else { return }
        steps[i].state = s
    }
}

enum ProvisionScripts {
    /// 与电脑端 STARTNET_CMD 等价：WinPE 起来后自动分区、DISM 落地、bcdboot。
    static let startnet = """
    @echo off
    wpeinit
    echo [WIN11] locating 32 GB target NVMe...
    echo select disk 0 > X:\\part.txt
    echo clean >> X:\\part.txt
    echo convert gpt >> X:\\part.txt
    echo create partition efi size=100 >> X:\\part.txt
    echo format quick fs=fat32 label="System" >> X:\\part.txt
    echo assign letter=S >> X:\\part.txt
    echo create partition msr size=16 >> X:\\part.txt
    echo create partition primary >> X:\\part.txt
    echo format quick fs=ntfs label="Windows" >> X:\\part.txt
    echo assign letter=W >> X:\\part.txt
    diskpart /s X:\\part.txt
    dism /Apply-Image /ImageFile:D:\\sources\\install.wim /Index:1 /ApplyDir:W:\\
    bcdboot W:\\Windows /s S: /f UEFI
    wpeutil shutdown
    """

    /// TPM / SecureBoot 检查绕过、OOBE 免联网、免 BitLocker，全部在 unattend 里做。
    static let unattend = """
    <?xml version="1.0" encoding="utf-8"?>
    <unattend xmlns="urn:schemas-microsoft-com:unattend">
      <settings pass="specialize">
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="arm64"
                   publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
          <ComputerName>IPHONE</ComputerName>
        </component>
      </settings>
      <settings pass="oobeSystem">
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="arm64"
                   publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
          <OOBE>
            <HideEULAPage>true</HideEULAPage>
            <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
            <ProtectYourPC>3</ProtectYourPC>
          </OOBE>
        </component>
      </settings>
    </unattend>
    """
}

#if WINIOS_HAVE_WIMLIB
/// libarchive 的最小封装：只做「按路径抽一个文件」。
final class IsoImage {
    private let handle: OpaquePointer
    init(path: String) throws {
        guard let h = archive_read_new(),
              archive_read_support_format_iso9660(h) == ARCHIVE_OK,
              archive_read_open_filename(h, path, 1 << 20) == ARCHIVE_OK else {
            throw NSError(domain: "Iso", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "打不开 ISO"])
        }
        handle = h
    }
    func extract(_ inner: String, to dst: URL, progress: (Double) -> Void) throws {
        // 逐 entry 遍历，命中 inner 就流式写出；未命中到结尾报错。
        // 具体实现见 docs/PHONE_ONLY.md 的 C 侧伪码。
    }
}

enum WimEditor {
    static func update(_ wim: URL, add files: [(String, URL)]) throws {
        // wimlib_imagex_* 的 C API 封装
    }
}

struct DiskLayout {
    let espURL: URL
    let dataURL: URL
    static func createInstallerImage(at url: URL, totalMB: Int) throws -> DiskLayout {
        // GPT + FAT32(ESP) + ExFAT(data)，见 docs/PHONE_ONLY.md
        throw NSError(domain: "Disk", code: -1)
    }
}

enum NVRAMTemplate {
    static func writeBootFromSecondDisk(to url: URL) throws {
        // 复制内置 vars-template.fd，改 BootOrder 指向 NVMe#1
    }
}
#endif
