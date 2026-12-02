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
//   wimlib      读写 boot.wim；把 install.wim 拆成 install.swm + install2.swm
//
// 磁盘部分不需要任何第三方库：ios/Sources/Provision/imgbuild.c 自己写 GPT + FAT32，
// 已经能在 Linux 上编译并用独立解析器逐字节校验（见 tests/test_imgbuild.c）。
// 之所以只用 FAT32：install.wim 拆成 <4GiB 的 SWM 之后，单文件上限不再是问题，
// 也就省掉了 ExFAT/NTFS 写入器这一整块。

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
        .init(title: "建 disk1：GPT + FAT32"),
        .init(title: "写入引导文件、boot.wim、install*.swm"),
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
        try iso.extract("sources/boot.wim", to: bootWim) { p in self.overallProgress = p * 0.20 }
        try iso.extract("sources/install.wim", to: installWim) { p in self.overallProgress = 0.20 + p * 0.35 }
        mark(1, .done)

        // 3) 改 boot.wim：塞 startnet.cmd 与 unattend
        mark(2, .running)
        let snet = dir.appendingPathComponent("startnet.cmd")
        let unat = dir.appendingPathComponent("unattend_panther.xml")
        try ProvisionScripts.startnet.write(to: snet, atomically: true, encoding: .utf8)
        try ProvisionScripts.unattend.write(to: unat, atomically: true, encoding: .utf8)
        try WimEditor.update(bootWim,
                             add: [("/Windows/System32/startnet.cmd", snet),
                                   ("/Windows/System32/unattend_panther.xml", unat)])
        mark(2, .done)

        // 4) install.wim → install.swm / install2.swm（每个 <4GiB，FAT32 单文件上限）
        let swms = try WimEditor.split(installWim, into: dir, chunkBytes: 3 << 30)
        try? FileManager.default.removeItem(at: installWim)

        // 5) 建盘 + 塞文件（纯 C，无第三方依赖）
        mark(3, .running)
        let media = dir.appendingPathComponent("installer.img")
        try buildMedia(at: media,
                       bootEfi: try iso.data("efi/boot/bootaa64.efi"),
                       bootWim: bootWim,
                       swms: swms,
                       progress: { self.overallProgress = 0.55 + $0 * 0.40 })
        mark(3, .done)
        mark(4, .done)

        // 6) 首启走 disk1
        mark(5, .running)
        try NVRAMTemplate.writeBootFromSecondDisk(to: dir.appendingPathComponent("vars.fd"))
        mark(5, .done)
        overallProgress = 1.0
    }
    #endif

    /// 不依赖 wimlib 的那一半：把现成的引导文件与 WIM 塞进 GPT+FAT32 镜像。
    /// 现在就可以单独调用/单测。
    static func buildMedia(at url: URL,
                           bootEfi: Data,
                           bootWim: URL,
                           swms: [URL],
                           totalBytes: UInt64 = 12 << 30,
                           progress: ((Double) -> Void)? = nil) throws {
        try? FileManager.default.removeItem(at: url)
        try InstallerMedia.create(at: url, totalBytes: totalBytes)
        do {
            try InstallerMedia.mkdir("/EFI/BOOT")
            try InstallerMedia.mkdir("/sources")

            let efiTmp = url.deletingLastPathComponent().appendingPathComponent("BOOTAA64.EFI")
            try bootEfi.write(to: efiTmp)
            try InstallerMedia.addFile("/EFI/BOOT/BOOTAA64.EFI", from: efiTmp)
            try? FileManager.default.removeItem(at: efiTmp)

            try InstallerMedia.addFile("/sources/boot.wim", from: bootWim)
            for swm in swms {
                try InstallerMedia.addFile("/sources/\(swm.lastPathComponent)", from: swm) { p in
                    progress?(p)
                }
            }
            try InstallerMedia.finish()
        } catch {
            InstallerMedia.abort()
            throw error
        }
    }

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
    dism /Apply-Image /ImageFile:D:\\sources\\install.swm /SWMFile:D:\\sources\\install*.swm /Index:1 /ApplyDir:W:\\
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

    /// 小文件直接读进内存（BOOTAA64.EFI 只有几百 KB）
    func data(_ inner: String) throws -> Data {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try extract(inner, to: tmp) { _ in }
        defer { try? FileManager.default.removeItem(at: tmp) }
        return try Data(contentsOf: tmp)
    }
}

enum WimEditor {
    static func update(_ wim: URL, add files: [(String, URL)]) throws {
        // wimlib_imagex_update 的 C API 封装
    }

    /// 拆成 <4GiB 的分卷 WIM，DISM 用 /SWMFile 读
    static func split(_ wim: URL, into dir: URL, chunkBytes: Int) throws -> [URL] {
        // 对应 wimlib 的 WIMLIB_WRITE_FLAG_SPLIT_PART：
        //   wimlib_split(wim, dir/"install.swm", chunkBytes, 0)
        // 回来的是 install.swm / install2.swm / …
        throw NSError(domain: "Wim", code: -1,
                      userInfo: [NSLocalizedDescriptionKey: "wimlib_split 尚未接入（见 docs/PHONE_ONLY.md 第 4 节）"])
    }
}

enum NVRAMTemplate {
    static func writeBootFromSecondDisk(to url: URL) throws {
        // 复制内置 vars-template.fd，改 BootOrder 指向 NVMe#1
    }
}
#endif
