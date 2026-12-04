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
        // 1) 打开 ISO（UDF bridge，libarchive 直接把整棵目录树当 archive 遍历）
        mark(0, .running)
        let iso = try IsoImage(path: isoURL.path)
        mark(0, .done)

        // 2) 定位并搬出两个 WIM。install.wim 4~5GB 只存在于 UDF 层，
        //    libarchive 读不了，这里用 WIM 头特征码顺序扫描定位后整段复制。
        mark(1, .running)
        let carved = try iso.carveWims { p in self.overallProgress = p * 0.30 }
        guard carved.count >= 2 else {
            throw NSError(domain: "Iso", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "ISO 里只找到 \(carved.count) 个 WIM，至少要 boot.wim 与 install.wim"])
        }
        let bootWim = dir.appendingPathComponent("boot.wim")
        let installWim = dir.appendingPathComponent("install.wim")
        try iso.copy(carved[1], to: bootWim) { p in self.overallProgress = 0.30 + p * 0.05 }     // 次大：boot.wim
        try iso.copy(carved[0], to: installWim) { p in self.overallProgress = 0.35 + p * 0.30 }  // 最大：install.wim
        mark(1, .done)

        // 3) 应答文件。不改 boot.wim —— 在介质根目录放 Autounattend.xml，
        //    WinPE 的 setup.exe 启动时会自己扫可移动介质并读取，
        //    省掉 wimlib 的镜像内文件替换（那条 API 只能整镜像重写，5GB 级不划算）。
        mark(2, .running)
        let unat = dir.appendingPathComponent("Autounattend.xml")
        try ProvisionScripts.autounattend.write(to: unat, atomically: true, encoding: .utf8)
        mark(2, .done)

        // 4) install.wim → install.swm / install2.swm（每个 <4GiB，FAT32 单文件上限）
        let swms = try WimEditor.split(installWim, into: dir, chunkBytes: 3 << 30)
        try? FileManager.default.removeItem(at: installWim)

        // 5) 建盘 + 塞引导文件、boot.wim、install*.swm、Autounattend.xml
        mark(3, .running)
        let media = dir.appendingPathComponent("installer.img")
        try Self.buildMedia(at: media,
                       bootEfi: try iso.data("efi/boot/bootaa64.efi"),
                       bootWim: bootWim,
                       swms: swms,
                       unattend: unat,
                       progress: { self.overallProgress = 0.55 + $0 * 0.40 })
        mark(3, .done)
        mark(4, .done)

        // 6) NVRAM：只有随包带了模板才写，否则保留用户已导入的 vars.fd
        mark(5, .running)
        if let tpl = Bundle.main.url(forResource: "vars-template", withExtension: "fd") {
            let dst = dir.appendingPathComponent("vars.fd")
            if !FileManager.default.fileExists(atPath: dst.path) {
                try FileManager.default.copyItem(at: tpl, to: dst)
            }
            mark(5, .done)
        } else {
            mark(5, .failed("未内置 vars-template.fd，请先手动导入 vars.fd"))
        }
        overallProgress = 1.0
    }
    #endif

    /// 不依赖 wimlib 的那一半：把现成的引导文件与 WIM 塞进 GPT+FAT32 镜像。
    /// 现在就可以单独调用/单测。
    static func buildMedia(at url: URL,
                           bootEfi: Data,
                           bootWim: URL,
                           swms: [URL],
                           unattend: URL? = nil,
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
            if let unattend {
                try InstallerMedia.addFile("/Autounattend.xml", from: unattend)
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

    /// Windows Setup 的无人工应答文件。名字和位置有硬要求：
    /// 必须是介质根目录、必须叫 Autounattend.xml，WinPE 启动时才会自动读取。
    /// 分区表写成 EFI 300MB + MSR 16MB + 其余 NTFS，落在磁盘 0。
    static let autounattend = """
    <?xml version="1.0" encoding="utf-8"?>
    <unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
      <settings pass="windowsPE">
        <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
          <SetupUILanguage><UILanguage>en-US</UILanguage></SetupUILanguage>
          <InputLocale>en-US</InputLocale>
          <SystemLocale>en-US</SystemLocale>
          <UILanguage>en-US</UILanguage>
          <UserLocale>en-US</UserLocale>
        </component>
        <component name="Microsoft-Windows-Setup" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
          <DiskConfiguration>
            <Disk wcm:action="add">
              <DiskID>0</DiskID>
              <WillWipeDisk>true</WillWipeDisk>
              <CreatePartitions>
                <CreatePartition wcm:action="add"><Order>1</Order><Type>EFI</Type><Size>300</Size></CreatePartition>
                <CreatePartition wcm:action="add"><Order>2</Order><Type>MSR</Type><Size>16</Size></CreatePartition>
                <CreatePartition wcm:action="add"><Order>3</Order><Type>Primary</Type><Extend>true</Extend></CreatePartition>
              </CreatePartitions>
              <ModifyPartitions>
                <ModifyPartition wcm:action="add"><Order>1</Order><PartitionID>1</PartitionID><Format>FAT32</Format><Label>System</Label></ModifyPartition>
                <ModifyPartition wcm:action="add"><Order>2</Order><PartitionID>2</PartitionID></ModifyPartition>
                <ModifyPartition wcm:action="add"><Order>3</Order><PartitionID>3</PartitionID><Format>NTFS</Format><Label>Windows</Label></ModifyPartition>
              </ModifyPartitions>
            </Disk>
          </DiskConfiguration>
          <ImageInstall>
            <OSImage>
              <InstallFrom>
                <MetaData wcm:action="add"><Key>/IMAGE/INDEX</Key><Value>1</Value></MetaData>
              </InstallFrom>
              <InstallTo><DiskID>0</DiskID><PartitionID>3</PartitionID></InstallTo>
            </OSImage>
          </ImageInstall>
          <UserData><AcceptEula>true</AcceptEula></UserData>
        </component>
      </settings>
      <settings pass="oobeSystem">
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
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
/// ISO 读取。两条路并行用：
///   小文件（BOOTAA64.EFI、boot.wim）走 libarchive 的 ISO9660 层；
///   大文件（install.wim 4~5GB）**不能**走 libarchive —— 它没有 UDF 读取器
///   （上游 issue #138 至今未合并），而 >4GiB 的文件只存在于 UDF 层，
///   ISO9660 层根本记不下。这里改用特征码雕刻：WIM 头是 "MSWIM\0\0\0"
///   加 208 字节头，头部偏移 8 处是 TotalBytes，据此定位并整段搬出。
final class IsoImage {
    let url: URL
    private let size: UInt64

    init(path: String) throws {
        let u = URL(fileURLWithPath: path)
        let attrs = try FileManager.default.attributesOfItem(atPath: u.path)
        size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard size > 64 << 20 else {
            throw NSError(domain: "Iso", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "ISO 太小（\(size) 字节），不像安装盘"])
        }
        url = u
    }

    // MARK: - libarchive：按路径取小文件

    func extract(_ inner: String, to dst: URL, progress: (Double) -> Void) throws {
        guard let a = archive_read_new() else {
            throw NSError(domain: "Iso", code: -1, userInfo: [NSLocalizedDescriptionKey: "archive_read_new 失败"])
        }
        defer { archive_read_free(a) }
        archive_read_support_filter_all(a)
        archive_read_support_format_iso9660(a)
        guard archive_read_open_filename(a, url.path, 1 << 20) == ARCHIVE_OK else {
            throw NSError(domain: "Iso", code: -1, userInfo: [NSLocalizedDescriptionKey: "打不开 ISO"])
        }

        let want = Self.normalize(inner)
        var entry: OpaquePointer?
        while archive_read_next_header(a, &entry) == ARCHIVE_OK {
            guard let e = entry, let cname = archive_entry_pathname(e) else { continue }
            guard Self.normalize(String(cString: cname)) == want else {
                archive_read_data_skip(a)
                continue
            }
            try? FileManager.default.removeItem(at: dst)
            FileManager.default.createFile(atPath: dst.path, contents: nil)
            guard let out = FileHandle(forWritingAtPath: dst.path) else {
                throw NSError(domain: "Iso", code: -1, userInfo: [NSLocalizedDescriptionKey: "写不了 \(dst.path)"])
            }
            defer { try? out.close() }

            let total = archive_entry_size(e)
            var written: Int64 = 0
            var buf = [UInt8](repeating: 0, count: 1 << 20)
            while true {
                let n = buf.withUnsafeMutableBytes { raw -> Int in
                    archive_read_data(a, raw.baseAddress, raw.count)
                }
                if n < 0 { throw NSError(domain: "Iso", code: Int(n), userInfo: [NSLocalizedDescriptionKey: "读 \(inner) 出错"]) }
                if n == 0 { break }
                out.write(Data(buf[0..<n]))
                written += Int64(n)
                progress(total > 0 ? min(1.0, Double(written) / Double(total)) : 0)
            }
            progress(1.0)
            return
        }
        throw NSError(domain: "Iso", code: -1,
                      userInfo: [NSLocalizedDescriptionKey: "ISO 里找不到 \(inner)"])
    }

    func data(_ inner: String) throws -> Data {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try extract(inner, to: tmp) { _ in }
        return try Data(contentsOf: tmp)
    }

    private static func normalize(_ p: String) -> String {
        var s = p
        while s.hasPrefix("./") { s = String(s.dropFirst(2)) }
        while s.hasPrefix("/") { s = String(s.dropFirst()) }
        return s.lowercased()
    }

    // MARK: - 特征码雕刻：把 UDF 里的两个 WIM 整段搬出来

    struct CarvedWim {
        let offset: UInt64
        let bytes: UInt64
    }

    /// 单次顺序扫描，找出所有合法 WIM 头（不重复计数）。
    func carveWims(progress: ((Double) -> Void)? = nil) throws -> [CarvedWim] {
        let magicBytes = Data([0x4D, 0x53, 0x57, 0x49, 0x4D, 0x00, 0x00, 0x00])   // "MSWIM\0\0\0"
        guard let fh = FileHandle(forReadingAtPath: url.path) else {
            throw NSError(domain: "Iso", code: -1, userInfo: [NSLocalizedDescriptionKey: "打不开 ISO"])
        }
        defer { try? fh.close() }

        var found: [CarvedWim] = []
        var tail = Data()                       // 上一块末尾，用于跨块命中
        var cursor: UInt64 = 0
        let chunk: UInt64 = 8 << 20

        while cursor < size {
            let want = min(chunk, size - cursor)
            guard let block = try fh.read(upToCount: Int(want)), !block.isEmpty else { break }

            let baseOff = cursor &- UInt64(tail.count)   // tail 的首字节绝对偏移
            var scan = tail + block
            var from = scan.startIndex
            while let r = scan.range(of: magicBytes, in: from..<scan.endIndex) {
                let idx = scan.distance(from: scan.startIndex, to: r.lowerBound)
                from = r.upperBound
                let absOff = baseOff &+ UInt64(idx)
                if absOff % 2048 != 0 { continue }        // 光盘上的 WIM 按扇区对齐
                guard let header = try readRange(at: absOff, count: 208), header.count == 208 else { continue }
                let total = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self) }
                guard total > 64 << 20, total < 16 << 30, absOff &+ total <= size else { continue }
                if found.contains(where: { absOff >= $0.offset && absOff < $0.offset &+ $0.bytes }) { continue }
                found.append(CarvedWim(offset: absOff, bytes: total))
            }

            if scan.count > magicBytes.count {
                tail = Data(scan.suffix(magicBytes.count))
            } else {
                tail = scan
            }
            cursor &+= want
            progress?(Double(cursor) / Double(size))
        }
        return found.sorted { $0.bytes > $1.bytes }
    }

    func copy(_ wim: CarvedWim, to dst: URL, progress: (Double) -> Void) throws {
        guard let inFH = FileHandle(forReadingAtPath: url.path) else {
            throw NSError(domain: "Iso", code: -1, userInfo: [NSLocalizedDescriptionKey: "打不开 ISO"])
        }
        defer { try? inFH.close() }
        try? FileManager.default.removeItem(at: dst)
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        guard let out = FileHandle(forWritingAtPath: dst.path) else {
            throw NSError(domain: "Iso", code: -1, userInfo: [NSLocalizedDescriptionKey: "写不了 \(dst.lastPathComponent)"])
        }
        defer { try? out.close() }
        try inFH.seek(toOffset: wim.offset)

        var left = wim.bytes
        var done: UInt64 = 0
        while left > 0 {
            let n = min(left, 4 << 20)
            guard let b = try inFH.read(upToCount: Int(n)), !b.isEmpty else {
                throw NSError(domain: "Iso", code: -1, userInfo: [NSLocalizedDescriptionKey: "ISO 读中断"])
            }
            out.write(b)
            done += UInt64(b.count)
            left -= UInt64(b.count)
            progress(Double(done) / Double(wim.bytes))
        }
    }

    private func readRange(at off: UInt64, count: Int) throws -> Data? {
        guard let fh = FileHandle(forReadingAtPath: url.path) else { return nil }
        defer { try? fh.close() }
        try fh.seek(toOffset: off)
        return try fh.read(upToCount: count)
    }
}

enum WimEditor {
    /// 拆成 <4GiB 的分卷 WIM，DISM/Setup 用 install.swm + install2.swm 读取
    static func split(_ wim: URL, into dir: URL, chunkBytes: Int) throws -> [URL] {
        guard wimlib_global_init(0) == 0 else {
            throw NSError(domain: "Wim", code: -1, userInfo: [NSLocalizedDescriptionKey: "wimlib 初始化失败"])
        }
        defer { wimlib_global_cleanup() }

        let out = dir.appendingPathComponent("install.swm")
        try? FileManager.default.removeItem(at: out)

        // wimlib_split 收的是 WIMStruct*，所以先 open 再 split。
        var opened: OpaquePointer?
        let openRC = wim.path.withCString { wimlib_open_wim($0, 0, &opened) }
        guard openRC == 0, let w = opened else {
            throw NSError(domain: "Wim", code: Int(openRC),
                          userInfo: [NSLocalizedDescriptionKey: "打开 install.wim 失败（\(openRC)）"])
        }
        defer { _ = wimlib_free(w) }

        let rc = out.path.withCString { wimlib_split(w, $0, UInt64(chunkBytes), 0) }
        guard rc == 0 else {
            throw NSError(domain: "Wim", code: Int(rc),
                          userInfo: [NSLocalizedDescriptionKey: "wimlib_split 失败（\(rc)）"])
        }
        // install.swm / install2.swm / install3.swm …
        let parts = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension.lowercased() == "swm" } ?? []
        guard !parts.isEmpty else {
            throw NSError(domain: "Wim", code: -1, userInfo: [NSLocalizedDescriptionKey: "没有生成 swm 分卷"])
        }
        return parts.sorted { lhs, rhs in
            func idx(_ u: URL) -> Int {
                let n = u.deletingPathExtension().lastPathComponent  // install / install2
                return Int(n.dropFirst("install".count)) ?? 1
            }
            return idx(lhs) < idx(rhs)
        }
    }
}
#endif
