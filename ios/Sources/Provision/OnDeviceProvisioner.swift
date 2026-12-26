// SPDX-License-Identifier: GPL-2.0-or-later
//
// OnDeviceProvisioner.swift
// 目标：不经过任何电脑，在手机上把官方 Windows 11 ARM64 ISO 变成可启动的
// installer 介质（disk1），再由 WinPE 自己分区、DISM 落地、bcdboot 建引导。
//
// 这条链路对应电脑上的 scripts/provision_windows_arm64.py，区别只在
// 「谁来解 ISO、谁来改 boot.wim、谁来写分区表」。手机上需要两个可移植的 C 库：
//
//   libarchive  读 ISO9660 层（EFI 引导文件等小文件；不支持 UDF，见上游 #138）
//   wimlib      校验 install 镜像、把 install.wim 拆成 install*.swm
//
// 磁盘部分不需要任何第三方库：ios/Sources/Provision/imgbuild.c 自己写 GPT + FAT32。
// 之所以只用 FAT32：install.wim 拆成 <4GiB 的 SWM 之后，单文件上限不再是问题，
// 也就省掉了 ExFAT/NTFS 写入器这一整块。

import Foundation
import Darwin
#if canImport(UIKit)
import UIKit
#endif

struct ProvisionStep {
    let title: String
    var state: State = .pending
    enum State { case pending, running, done, failed(String) }
}

/// 从 ISO 雕刻出的一个 WIM/ESD 镜像（含分卷 SWM 的某一卷）。
struct CarvedWim {
    let offset: UInt64
    let bytes: UInt64
    let partNumber: UInt16
    let totalParts: UInt16
    let imageCount: UInt32
    let bootIndex: UInt32
}

private func provisionErr(_ msg: String) -> NSError {
    NSError(domain: "Provision", code: -1,
            userInfo: [NSLocalizedDescriptionKey: msg])
}

private let kProvisionStepTitles: [String] = [
    "读取 ISO（空间预飞 + 扫描镜像）",
    "识别 boot.wim / install.wim（含分卷 SWM）",
    "拆 install 镜像为 <4GiB swm",
    "建安装介质 disk1 + 空白系统盘 disk0",
    "写入引导文件、boot.wim、install*.swm、应答文件",
    "生成首启 vars.fd",
]

struct ProvisionOutcome {
    let imageCount: UInt32
    let note: String?
    let stepStates: [ProvisionStep.State]
}

@MainActor
final class OnDeviceProvisioner: ObservableObject {

    static let shared = OnDeviceProvisioner()

    @Published var steps: [ProvisionStep] = OnDeviceProvisioner.plan
    @Published var running = false
    @Published var overallProgress: Double = 0
    @Published var errorText: String?
    @Published var note: String?

    static let plan: [ProvisionStep] = kProvisionStepTitles.map { ProvisionStep(title: $0) }

    /// 空白系统盘逻辑容量（稀疏，未写块不占空间）。Win11 ARM64 落地约 18–24 GiB。
    static let targetDiskBytes: UInt64 = 64 << 30

    /// 编译期未接入 wimlib 时，UI 直接把这条路标成不可用，避免假装成功。
    static var isCompiledIn: Bool {
        #if WINIOS_HAVE_WIMLIB
        return true
        #else
        return false
        #endif
    }

    /// 整条 ISO 流水线放在后台队列执行：solid→LZX 重压动辄数分钟，绝不能堵主线程
    /// （主线程被长时间堵住会被 iOS watchdog 以 0x8badf00d 杀掉，表现就是「没反应然后闪退」）。
    func provision(isoURL: URL, into dir: URL) async {
        guard Self.isCompiledIn else {
            errorText = "本构建未包含 wimlib/libarchive，无法在手机上解析 ISO。请改用「导入已置备镜像」，或按 docs/PHONE_ONLY.md 编译带依赖的版本。"
            return
        }
        guard !running else { return }
        running = true
        defer { running = false }
        #if canImport(UIKit)
        // 装机期间（尤其 solid→LZX 重压可能数分钟）禁止自动锁屏，并申请后台任务断言，
        // 避免用户切到「文件」App 看日志或熄屏时进程被挂起/回收。
        UIApplication.shared.isIdleTimerDisabled = true
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "ProvisionWindows") {
            WinLog.info("PROV", "background task expiring \(WinLog.memorySummary)")
        }
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) }
        }
        #endif
        WinLog.info("PROV", "provision start iso=\(isoURL.lastPathComponent) dir=\(dir.path) \(WinLog.memorySummary)")
        errorText = nil
        note = nil
        // 重试时必须清掉上一轮残留的步骤状态与进度，否则失败标记会一直挂着
        steps = Self.plan
        overallProgress = 0

        #if WINIOS_HAVE_WIMLIB
        // UI 进度节流：后台线程每 ~150ms 或每 0.5% 才往主线程抛一次
        final class ProgressThrottle: @unchecked Sendable {
            private let lock = NSLock()
            private var lastValue: Double = -1
            private var lastTime: UInt64 = 0
            func accept(_ v: Double) -> Bool {
                lock.lock(); defer { lock.unlock() }
                let now = DispatchTime.now().uptimeNanoseconds
                if v >= 0.999 || v - lastValue >= 0.005 || now &- lastTime > 150_000_000 {
                    lastValue = v
                    lastTime = now
                    return true
                }
                return false
            }
        }

        // 5 秒心跳：记录进度、主线程延迟与剩余可用内存。
        // 若进程被系统静默杀掉（无 crash 文件），最后一条 HB 能说明死前内存是否告急、主线程是否卡死。
        final class Heartbeat: @unchecked Sendable {
            private let lock = NSLock()
            private var progressValue: Double = 0
            private var stageText = "init"
            private var mainPingAt: UInt64 = DispatchTime.now().uptimeNanoseconds
            func noteProgress(_ p: Double) { lock.lock(); progressValue = p; lock.unlock() }
            func noteStage(_ s: String) { lock.lock(); stageText = s; lock.unlock() }
            func noteMainPing() { lock.lock(); mainPingAt = DispatchTime.now().uptimeNanoseconds; lock.unlock() }
            func snapshot() -> (Double, String, UInt64) {
                lock.lock(); defer { lock.unlock() }
                return (progressValue, stageText, mainPingAt)
            }
        }
        let heartbeat = Heartbeat()
        let hbTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        hbTimer.schedule(deadline: .now() + 5, repeating: 5)
        hbTimer.setEventHandler {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { heartbeat.noteMainPing() }
            }
            let (p, stage, ping) = heartbeat.snapshot()
            let lagMs = (DispatchTime.now().uptimeNanoseconds &- ping) / 1_000_000
            WinLog.info("HB", "progress=\(Int((p * 100).rounded()))% stage=\(stage) mainLag=\(lagMs)ms \(WinLog.memorySummary)")
        }
        hbTimer.resume()
        defer { hbTimer.cancel() }

        do {
            let outcome: ProvisionOutcome = try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    let throttle = ProgressThrottle()
                    do {
                        let res = try ProvisionEngine.run(
                            isoURL: isoURL,
                            dir: dir,
                            step: { idx, st in
                                heartbeat.noteStage("step\(idx + 1):\(st)")
                                DispatchQueue.main.async {
                                    MainActor.assumeIsolated {
                                        heartbeat.noteMainPing()
                                        self.applyStep(idx, st)
                                    }
                                }
                            },
                            progress: { p in
                                heartbeat.noteProgress(p)
                                guard throttle.accept(p) else { return }
                                DispatchQueue.main.async {
                                    MainActor.assumeIsolated {
                                        heartbeat.noteMainPing()
                                        self.overallProgress = p
                                    }
                                }
                            }
                        )
                        cont.resume(returning: res)
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
            note = outcome.note
            if outcome.stepStates.count == steps.count {
                for i in steps.indices { steps[i].state = outcome.stepStates[i] }
            }
            overallProgress = 1.0
            DeviceSetup.shared.refresh()
            WinLog.info("PROV", "provision finished imageCount=\(outcome.imageCount) \(WinLog.memorySummary)")
        } catch {
            WinLog.info("PROV", "provision FAILED: \(error.localizedDescription) \(WinLog.memorySummary)")
            Self.removeQuiet(dir.appendingPathComponent("installer.img"))
            ProvisionEngine.removeIntermediates(dir)
            errorText = error.localizedDescription
            if let idx = steps.lastIndex(where: { if case .running = $0.state { return true } else { return false } }) {
                WinLog.info("PROV", "step \(idx + 1) failed: \(steps[idx].title) — \(error.localizedDescription)")
                steps[idx].state = .failed(error.localizedDescription)
            }
        }
        #endif
    }

    private func applyStep(_ i: Int, _ st: ProvisionStep.State) {
        guard steps.indices.contains(i) else { return }
        steps[i].state = st
    }

    private static func removeQuiet(_ u: URL) {
        try? FileManager.default.removeItem(at: u)
    }
}

#if WINIOS_HAVE_WIMLIB
/// 非隔离的后台执行引擎：不触碰 @Published / 主线程状态，只通过 step/progress 回调汇报。
enum ProvisionEngine {

    private static let efiCandidates = [
        "efi/boot/bootaa64.efi",
        "boot/bootaa64.efi",
        "efi/microsoft/boot/bootaa64.efi",
    ]

    static func run(isoURL: URL, dir: URL,
                    step: @escaping (Int, ProvisionStep.State) -> Void,
                    progress: @escaping (Double) -> Void) throws -> ProvisionOutcome {
        var stepStates = [ProvisionStep.State](repeating: .pending, count: kProvisionStepTitles.count)
        func mark(_ i: Int, _ s: ProvisionStep.State) {
            guard stepStates.indices.contains(i) else { return }
            stepStates[i] = s
            let title = kProvisionStepTitles[i]
            switch s {
            case .running: WinLog.info("PROV", "step \(i + 1) running: \(title) \(WinLog.memorySummary)")
            case .done: WinLog.info("PROV", "step \(i + 1) done: \(title) \(WinLog.memorySummary)")
            case .failed(let msg): WinLog.info("PROV", "step \(i + 1) failed: \(title) — \(msg) \(WinLog.memorySummary)")
            case .pending: break
            }
            step(i, s)
        }
        /// 阶段内进度（例如 carve 子百分数）折算到总进度区间
        func subProgress(_ base: Double, _ span: Double) -> (Double) -> Void {
            { p in progress(base + p * span) }
        }

        // 上一次失败/被系统杀掉可能留下半截 install.wim / swm / installer.img，先清掉再开工。
        removeIntermediates(dir)
        removeQuiet(dir.appendingPathComponent("installer.img"))
        WinLog.info("PROV", "stale intermediates cleaned \(WinLog.memorySummary)")

        // 预飞：磁盘空间。安装介质 12 GiB，外加 install 镜像暂存与余量。
        let free = availableFreeBytes(dir)
        let need: UInt64 = (12 << 30) + (1 << 30)
        guard free >= need else {
            throw provisionErr("磁盘空间不足：需要约 \(mib(need)) MiB，本机剩余 \(mib(free)) MiB。请先清理机器目录。")
        }

        // 1) 打开 ISO 并扫描其中所有 WIM/ESD 镜像
        mark(0, .running)
        let iso = try IsoImage(path: isoURL.path)
        mark(0, .done)

        // 2) 雕刻定位（按 MSWIM 头 + reshdr 资源表算字节跨度）
        mark(1, .running)
        let carved = try iso.carveWims { p in progress(p * 0.25) }
        guard !carved.isEmpty else {
            throw provisionErr("ISO 内没扫到任何 WIM/ESD 镜像（MSWIM 头）。这通常不是标准 Windows 安装 ISO：第三方重打包、改成 ESD 之外的容器、或镜像被切碎时，手机侧无法解析，请改用已置备的磁盘镜像。")
        }

        let (installWims, bootWim) = classify(carved: carved)
        guard let installFirst = installWims.first else {
            throw provisionErr("没找到 install 镜像。候选：\(describe(carved))")
        }
        guard installFirst.bytes >= 80 << 20 else {
            throw provisionErr("最大镜像只有 \(mib(installFirst.bytes)) MiB，不像 install.wim。候选：\(describe(carved))")
        }
        guard let boot = bootWim else {
            throw provisionErr("ISO 里没识别到 boot.wim（WinPE 引导镜像）。候选：\(describe(carved))")
        }
        if boot.bytes < 20 << 20 || boot.bytes > 2 << 30 {
            throw provisionErr("boot.wim 候选大小异常（\(mib(boot.bytes)) MiB）。候选：\(describe(carved))")
        }

        // 按真实镜像大小复核峰值占用：
        //   建介质峰值 = 12 GiB 安装介质 + swm + boot.wim
        //   固态压缩转换峰值 = 源 install.wim + 重压后的标准 WIM（约同量级）
        let installTotal = installWims.reduce(UInt64(0)) { $0 + $1.bytes }
        let mediaPeak = (12 << 30) + installTotal + boot.bytes + (512 << 20)
        let convertPeak = installTotal * 2 + boot.bytes + (512 << 20)
        let peakNeed = max(mediaPeak, convertPeak)
        let freeNow = availableFreeBytes(dir)
        guard freeNow >= peakNeed else {
            throw provisionErr("磁盘空间不足：这条镜像在装机峰值需要约 \(mib(peakNeed)) MiB（含 12 GiB 安装介质），本机剩余 \(mib(freeNow)) MiB。请先清理机器目录。")
        }
        WinLog.info("PROV", "carved install=\(mib(installTotal))MiB boot=\(mib(boot.bytes))MiB free=\(mib(freeNow))MiB peakNeed=\(mib(peakNeed))MiB \(WinLog.memorySummary)")

        // 3) 搬出文件：单文件 → install.wim；原 ISO 已是分卷 → 直接落成 install*.swm
        let bootDst = dir.appendingPathComponent("boot.wim")
        let installDst = dir.appendingPathComponent("install.wim")
        var swms: [URL] = []

        if installWims.count == 1 {
            WinLog.info("PROV", "copy install.wim start offset=\(installWims[0].offset) bytes=\(mib(installWims[0].bytes))MiB \(WinLog.memorySummary)")
            try iso.copy(installWims[0], to: installDst, progress: subProgress(0.25, 0.20))
            WinLog.info("PROV", "copy install.wim done \(WinLog.memorySummary)")
        } else {
            for (i, w) in installWims.enumerated() {
                let name = i == 0 ? "install.swm" : "install\(i + 1).swm"
                let dst = dir.appendingPathComponent(name)
                try iso.copy(w, to: dst) { p in
                    progress(0.25 + (Double(i) + p) / Double(installWims.count) * 0.20)
                }
                swms.append(dst)
            }
        }
        WinLog.info("PROV", "copy boot.wim start bytes=\(mib(boot.bytes))MiB \(WinLog.memorySummary)")
        try iso.copy(boot, to: bootDst, progress: subProgress(0.45, 0.05))
        WinLog.info("PROV", "copy boot.wim done \(WinLog.memorySummary)")
        mark(1, .done)

        // 4) 单文件 install.wim → swm 分卷；已分卷的直接校验非空
        mark(2, .running)
        let imageCount = installFirst.imageCount
        if swms.isEmpty {
            // 固态压缩转换阶段没有细粒度进度；先推到 0.50，并定期由 WinLog 心跳记录
            progress(0.50)
            do {
                swms = try WimEditor.split(installDst, into: dir, chunkBytes: 3 << 30,
                                           progress: { p in progress(0.50 + p * 0.05) })
            } catch {
                removeQuiet(installDst)
                throw error
            }
            removeQuiet(installDst)
        } else {
            for s in swms {
                guard let attr = try? FileManager.default.attributesOfItem(atPath: s.path),
                      let n = attr[.size] as? NSNumber, n.uint64Value > 0 else {
                    throw provisionErr("分卷 \(s.lastPathComponent) 为空，ISO 镜像布局不完整")
                }
            }
        }
        mark(2, .done)

        // 5) 应答文件。不改 boot.wim —— 在介质根目录放 Autounattend.xml，
        //    WinPE 的 setup.exe 启动时会自己扫可移动介质并读取。
        let unat = dir.appendingPathComponent("Autounattend.xml")
        try ProvisionScripts.autounattend.write(to: unat, atomically: true, encoding: .utf8)

        // 6) 取 EFI 引导文件，多路径兜底；找不到时把 ISO 内可见条目带进错误信息
        let efiData: Data
        do {
            efiData = try iso.data(candidates: efiCandidates)
        } catch {
            let entries = (try? iso.listEntries()) ?? []
            throw provisionErr("找不到 BOOTAA64.EFI。尝试路径：\(efiCandidates.joined(separator: "、"))；ISO 可见条目（前 20）：\(entries.prefix(20).joined(separator: ", "))")
        }

        // 7) 空白系统盘 disk0：Setup 把 Windows 分到这块盘；已存在则绝不覆盖。
        mark(3, .running)
        let targetDisk = dir.appendingPathComponent("windows11.img")
        if !FileManager.default.fileExists(atPath: targetDisk.path) {
            try InstallerMedia.createBlank(at: targetDisk, totalBytes: 64 << 30)
        }
        mark(3, .done)

        // 8) 建盘 + 塞引导文件、boot.wim、install*.swm、Autounattend.xml
        mark(4, .running)
        let media = dir.appendingPathComponent("installer.img")
        try buildMedia(at: media,
                       bootEfi: efiData,
                       bootWim: bootDst,
                       swms: swms,
                       unattend: unat,
                       progress: { p in progress(0.55 + p * 0.40) })
        mark(4, .done)
        // 中间产物（boot.wim / install*.swm / 应答文件）已打进 installer.img，删掉释放约 10GiB
        removeIntermediates(dir)

        // 9) NVRAM：只有随包带了模板才写，否则保留用户已导入的 vars.fd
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
        progress(1.0)

        let note: String? = imageCount > 1
            ? "注意：install 镜像含 \(imageCount) 个版本，已按 INDEX=1 安装。"
            : nil
        return ProvisionOutcome(imageCount: imageCount, note: note, stepStates: stepStates)
    }

    /// 不依赖 wimlib 的那一半：把现成的引导文件与 WIM 塞进 GPT+FAT32 镜像。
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

    private static func classify(carved: [CarvedWim]) -> (install: [CarvedWim], boot: CarvedWim?) {
        let split = carved.filter { $0.totalParts > 1 }.sorted { $0.partNumber < $1.partNumber }
        let singles = carved.filter { $0.totalParts == 1 }.sorted { $0.bytes > $1.bytes }
        if !split.isEmpty && split.count == carved.count {
            return (split, nil)
        }
        guard let biggest = singles.first else { return ([], nil) }
        let boot = singles.count > 1 ? singles[1] : nil
        return ([biggest], boot)
    }

    private static func describe(_ list: [CarvedWim]) -> String {
        list.map { w in
            "part \(w.partNumber)/\(w.totalParts)，\(mib(w.bytes)) MiB，\(w.imageCount) 镜像"
        }.joined(separator: "；")
    }

    private static func mib(_ b: UInt64) -> String {
        String(format: "%.0f", Double(b) / (1024 * 1024))
    }

    private static func availableFreeBytes(_ dir: URL) -> UInt64 {
        let vals = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let n = vals?.volumeAvailableCapacityForImportantUsage ?? 0
        return UInt64(max(0, n))
    }

    static func removeQuiet(_ u: URL) {
        try? FileManager.default.removeItem(at: u)
    }

    /// 清理装机中间产物：已搬出/拆好的 WIM、SWM、应答文件、临时引导文件。
    /// 不碰 installer.img / windows11.img / code.fd / vars.fd。
    static func removeIntermediates(_ dir: URL) {
        let fm = FileManager.default
        for name in ["boot.wim", "install.wim", "install.nonsolid.wim", "Autounattend.xml", "BOOTAA64.EFI"] {
            removeQuiet(dir.appendingPathComponent(name))
        }
        let swms = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension.lowercased() == "swm" } ?? []
        swms.forEach { removeQuiet($0) }
    }
}
#endif

enum ProvisionScripts {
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
          <DynamicUpdate>
            <Enable>false</Enable>
            <WillShowUI>Never</WillShowUI>
            <InstallUpdates>false</InstallUpdates>
          </DynamicUpdate>
          <ImageInstall>
            <OSImage>
              <InstallFrom>
                <MetaData wcm:action="add"><Key>/IMAGE/INDEX</Key><Value>1</Value></MetaData>
              </InstallFrom>
              <InstallTo><DiskID>0</DiskID><PartitionID>3</PartitionID></InstallTo>
            </OSImage>
          </ImageInstall>
          <UserData>
            <AcceptEula>true</AcceptEula>
            <ProductKey><WillShowUI>OnError</WillShowUI></ProductKey>
          </UserData>
        </component>
      </settings>
      <settings pass="oobeSystem">
        <component name="Microsoft-Windows-International-Core" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
          <InputLocale>en-US</InputLocale>
          <SystemLocale>en-US</SystemLocale>
          <UILanguage>en-US</UILanguage>
          <UserLocale>en-US</UserLocale>
        </component>
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
          <RegisteredOwner>User</RegisteredOwner>
          <RegisteredOrganization>WindowsiOS</RegisteredOrganization>
          <TimeZone>China Standard Time</TimeZone>
          <AutoLogon>
            <Enabled>true</Enabled>
            <Username>User</Username>
            <Password><Value></Value><PlainText>true</PlainText></Password>
            <LogonCount>1</LogonCount>
          </AutoLogon>
          <UserAccounts>
            <LocalAccounts>
              <LocalAccount wcm:action="add">
                <Name>User</Name>
                <DisplayName>User</DisplayName>
                <Group>Administrators</Group>
                <Description>Local administrator</Description>
                <Password><Value></Value><PlainText>true</PlainText></Password>
              </LocalAccount>
            </LocalAccounts>
          </UserAccounts>
          <OOBE>
            <HideEULAPage>true</HideEULAPage>
            <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
            <HideLocalAccountScreen>true</HideLocalAccountScreen>
            <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
            <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
            <ProtectYourPC>3</ProtectYourPC>
          </OOBE>
        </component>
      </settings>
    </unattend>
    """
}

#if WINIOS_HAVE_WIMLIB
/// ISO 读取。两条路并行用：
///   小文件（BOOTAA64.EFI）走 libarchive 的 ISO9660 层；
///   大文件（install.wim 4~5GB）**不能**走 libarchive —— 它没有 UDF 读取器
///   （上游 issue #138 至今未合并），而 >4GiB 的文件只存在于 UDF 层，
///   ISO9660 层根本记不下。这里改用特征码雕刻：WIM 头是 "MSWIM\0\0\0"，
///   头内资源表（reshdr）给出每个资源的偏移与压缩后大小，取最大资源末端作为
///   镜像字节跨度。头布局严格对齐 wimlib 1.14 的 `wim_header_disk`。
final class IsoImage {
    let url: URL
    private let size: UInt64

    init(path: String) throws {
        let u = URL(fileURLWithPath: path)
        let attrs = try FileManager.default.attributesOfItem(atPath: u.path)
        size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard size > 64 << 20 else {
            throw provisionErr("ISO 太小（\(size) 字节），不像安装盘")
        }
        url = u
    }

    // MARK: - libarchive：按路径取小文件

    func extract(_ inner: String, to dst: URL, progress: (Double) -> Void) throws {
        let data = try extractData(inner, progress: progress)
        try data.write(to: dst, options: .atomic)
    }

    func data(candidates: [String]) throws -> Data {
        for c in candidates {
            if let d = try? extractData(c) { return d }
        }
        throw provisionErr("找不到候选 EFI")
    }

    func listEntries() throws -> [String] {
        guard let a = archive_read_new() else {
            throw provisionErr("archive_read_new 失败")
        }
        defer { archive_read_free(a) }
        archive_read_support_filter_all(a)
        archive_read_support_format_iso9660(a)
        guard archive_read_open_filename(a, url.path, 1 << 20) == ARCHIVE_OK else {
            throw provisionErr("打不开 ISO")
        }
        var entries: [String] = []
        var entry: OpaquePointer?
        while archive_read_next_header(a, &entry) == ARCHIVE_OK {
            guard let e = entry, let cname = archive_entry_pathname(e) else { continue }
            entries.append(String(cString: cname))
            archive_read_data_skip(a)
        }
        return entries
    }

    private func extractData(_ inner: String, progress: (Double) -> Void = { _ in }) throws -> Data {
        guard let a = archive_read_new() else {
            throw provisionErr("archive_read_new 失败")
        }
        defer { archive_read_free(a) }
        archive_read_support_filter_all(a)
        archive_read_support_format_iso9660(a)
        guard archive_read_open_filename(a, url.path, 1 << 20) == ARCHIVE_OK else {
            throw provisionErr("打不开 ISO")
        }

        let want = Self.normalize(inner)
        var entry: OpaquePointer?
        while archive_read_next_header(a, &entry) == ARCHIVE_OK {
            guard let e = entry, let cname = archive_entry_pathname(e) else { continue }
            guard Self.normalize(String(cString: cname)) == want else {
                archive_read_data_skip(a)
                continue
            }
            let total = archive_entry_size(e)
            var out = Data()
            out.reserveCapacity(total > 0 ? Int(total) : 0)
            var buf = [UInt8](repeating: 0, count: 1 << 20)
            var written: Int64 = 0
            while true {
                let n = buf.withUnsafeMutableBytes { raw -> Int in
                    archive_read_data(a, raw.baseAddress, raw.count)
                }
                if n < 0 { throw provisionErr("读 \(inner) 出错（\(n)）") }
                if n == 0 { break }
                out.append(contentsOf: buf[0..<n])
                written += Int64(n)
                progress(total > 0 ? min(1.0, Double(written) / Double(total)) : 0)
            }
            progress(1.0)
            return out
        }
        throw provisionErr("ISO 里找不到 \(inner)")
    }

    private static func normalize(_ p: String) -> String {
        var s = p
        while s.hasPrefix("./") { s = String(s.dropFirst(2)) }
        while s.hasPrefix("/") { s = String(s.dropFirst()) }
        return s.lowercased()
    }

    // MARK: - 特征码雕刻：把 UDF 里的 WIM/ESD 整段搬出来

    /// 单次顺序扫描，找出所有合法 WIM 头（不重复计数）。
    /// 头布局（wimlib `wim_header_disk`，packed 208 字节）：
    ///   0x00 magic[8]；0x08 hdr_size(u32)；0x0C wim_version(u32)；
    ///   0x10 flags(u32)；0x14 chunk_size(u32)；0x18 guid[16]；
    ///   0x28 part_number(u16)；0x2A total_parts(u16)；0x2C image_count(u32)；
    ///   0x30/0x48/0x60 reshdr（blob/xml/boot 元数据）；0x78 boot_idx(u32)；
    ///   0x7C integrity reshdr。
    /// 每个 reshdr：0x00 size_in_wim[7]，0x07 flags(u8)，0x08 offset(u64)，0x10 解压后大小(u64)。
    func carveWims(progress: ((Double) -> Void)? = nil) throws -> [CarvedWim] {
        let magic = Data([0x4D, 0x53, 0x57, 0x49, 0x4D, 0x00, 0x00, 0x00])   // "MSWIM\0\0\0"
        guard let fh = FileHandle(forReadingAtPath: url.path) else {
            throw provisionErr("打不开 ISO")
        }
        defer { try? fh.close() }

        var found: [CarvedWim] = []
        var tail = Data()                       // 上一块末尾，用于跨块命中
        var cursor: UInt64 = 0
        let chunk: UInt64 = 8 << 20

        while cursor < size {
            let want = min(chunk, size - cursor)
            guard let block = try fh.read(upToCount: Int(want)), !block.isEmpty else { break }

            let baseOff = cursor &- UInt64(tail.count)
            var scan = tail + block
            var from = scan.startIndex
            while let r = scan.range(of: magic, in: from..<scan.endIndex) {
                let idx = scan.distance(from: scan.startIndex, to: r.lowerBound)
                from = r.upperBound
                let absOff = baseOff &+ UInt64(idx)
                guard absOff % 2048 == 0 else { continue }        // 光盘上的镜像按扇区对齐
                guard let header = try readRange(at: absOff, count: 208), header.count == 208,
                      let parsed = Self.parseHeader(header) else { continue }
                let span = min(parsed.bytes, size - absOff)
                guard span >= 64 << 20 else { continue }
                if found.contains(where: { absOff >= $0.offset && absOff < $0.offset &+ $0.bytes }) { continue }
                found.append(CarvedWim(offset: absOff, bytes: span,
                                       partNumber: parsed.partNumber,
                                       totalParts: parsed.totalParts,
                                       imageCount: parsed.imageCount,
                                       bootIndex: parsed.bootIndex))
            }

            if scan.count > magic.count {
                tail = Data(scan.suffix(magic.count))
            } else {
                tail = scan
            }
            cursor &+= want
            progress?(Double(cursor) / Double(size))
        }
        return found.sorted { $0.bytes > $1.bytes }
    }

    /// 解析 208 字节 WIM 头；返回镜像字节跨度与元信息。布局见 wimlib/header.h。
    private static func parseHeader(_ h: Data) -> (bytes: UInt64, partNumber: UInt16, totalParts: UInt16, imageCount: UInt32, bootIndex: UInt32)? {
        let magic = Data([0x4D, 0x53, 0x57, 0x49, 0x4D, 0x00, 0x00, 0x00])
        guard h.prefix(8) == magic else { return nil }

        let hdrSize = h.le32(8)
        guard hdrSize >= 136 && hdrSize <= 208 else { return nil }
        let version = h.le32(12)
        // WIM_VERSION_DEFAULT=0x10d00，WIM_VERSION_SOLID=0xe00（wimlib/header.h）
        guard version == 0x10d00 || version == 0xe00 else { return nil }

        let partNumber = h.le16(0x28)
        let totalParts = h.le16(0x2A)
        let imageCount = h.le32(0x2C)
        let bootIndex = h.le32(0x78)
        guard totalParts >= 1, partNumber >= 1, partNumber <= totalParts else { return nil }
        guard imageCount <= 65535 else { return nil }

        // 资源表末端 = 各非空资源 (offset + size_in_wim) 的最大值。
        var end: UInt64 = 0
        for reshdrOff in [0x30, 0x48, 0x60, 0x7C] {
            let (size, off) = reshdr(at: reshdrOff, in: h)
            guard size > 0, off > 0 else { continue }
            end = max(end, off + size)
        }
        if end == 0 { return nil }
        // 按扇区向上取整，避免尾部资源被截断。
        let bytes = (end + 2047) / 2048 * 2048
        return (bytes, partNumber, totalParts, imageCount, bootIndex)
    }

    private static func reshdr(at o: Int, in h: Data) -> (size: UInt64, offset: UInt64) {
        guard h.count >= o + 16 else { return (0, 0) }
        var size: UInt64 = 0
        for i in 0..<7 { size |= UInt64(h[o + i]) << (8 * i) }
        let off = h.le64(o + 8)
        return (size, off)
    }

    func copy(_ wim: CarvedWim, to dst: URL, progress: (Double) -> Void) throws {
        // 用 POSIX read/write + 复用缓冲区搬运整段 WIM：不经过 FileHandle/Data 包装，
        // 避免大循环里临时对象堆积和 NSException，且可精确报 errno。
        // 同时对源/目标开 F_NOCACHE，并每 128MiB fdatasync 一次，避免几千 MiB 脏页
        // 同时压在统一缓冲池里把 App 推到 jetsam 边缘。
        let inFD = open(url.path, O_RDONLY)
        guard inFD >= 0 else { throw provisionErr("打不开 ISO（errno \(errno)）") }
        defer { close(inFD) }
        _ = fcntl(inFD, F_NOCACHE, 1)
        try? FileManager.default.removeItem(at: dst)
        // O_RDWR：复制完用 pread 校验目的文件头
        let outFD = open(dst.path, O_RDWR | O_CREAT | O_TRUNC, 0644)
        guard outFD >= 0 else { throw provisionErr("写不了 \(dst.lastPathComponent)（errno \(errno)）") }
        defer { close(outFD) }
        _ = fcntl(outFD, F_NOCACHE, 1)
        guard lseek(inFD, off_t(wim.offset), SEEK_SET) == off_t(wim.offset) else {
            throw provisionErr("ISO 定位失败（offset \(wim.offset)）")
        }

        let chunkSize = 4 << 20
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 4096)
        defer { buf.deallocate() }

        var left = wim.bytes
        var done: UInt64 = 0
        var nextLog: UInt64 = 0
        while left > 0 {
            let want = Int(min(UInt64(chunkSize), left))
            let n = read(inFD, buf, want)
            if n <= 0 { throw provisionErr("ISO 读中断（已读 \(String(format: "%.1f", Double(done) / 1_048_576)) MiB，errno \(errno)）") }
            var off = 0
            while off < n {
                let w = write(outFD, buf + off, n - off)
                if w <= 0 { throw provisionErr("写 \(dst.lastPathComponent) 失败（已写 \(String(format: "%.1f", Double(done) / 1_048_576)) MiB，errno \(errno)）") }
                off += w
            }
            done += UInt64(n)
            left -= UInt64(n)
            if done >= nextLog || left == 0 {
                // 刷新脏页并记录内存水位；每 128MiB 一条，崩溃前最后一行即精确水位。
                fsync(outFD)
                WinLog.info("IO", "copy \(dst.lastPathComponent) \(String(format: "%.1f", Double(done) / 1_048_576))/\(String(format: "%.1f", Double(wim.bytes) / 1_048_576)) MiB \(WinLog.memorySummary)")
                nextLog = done + (128 << 20)
            }
            progress(Double(done) / Double(wim.bytes))
        }
        fsync(outFD)

        // 完成后校验：大小与 WIM 魔数都对才算拷贝成功，避免半截文件被拿去 split。
        var st = stat()
        guard fstat(outFD, &st) == 0, UInt64(st.st_size) == wim.bytes else {
            throw provisionErr("\(dst.lastPathComponent) 写入不完整（期望 \(wim.bytes) 字节）")
        }
        var magic = [UInt8](repeating: 0, count: 8)
        guard pread(outFD, &magic, 8, 0) == 8,
              magic == [0x4D, 0x53, 0x57, 0x49, 0x4D, 0, 0, 0] else {
            throw provisionErr("\(dst.lastPathComponent) 头部校验失败（不是 MSWIM）")
        }
        var pst = stat()
        errno = 0
        let pathOK = stat(dst.path, &pst) == 0
        let pathErr = errno
        WinLog.info("IO", "copy \(dst.lastPathComponent) verified \(wim.bytes >> 20) MiB pathStat=\(pathOK) pathSize=\(pathOK ? pst.st_size : -1) errno=\(pathOK ? 0 : pathErr) \(WinLog.memorySummary)")
    }

    private func readRange(at off: UInt64, count: Int) throws -> Data? {
        guard let fh = FileHandle(forReadingAtPath: url.path) else { return nil }
        defer { try? fh.close() }
        try fh.seek(toOffset: off)
        return try fh.read(upToCount: count)
    }
}

private extension Data {
    func le16(_ o: Int) -> UInt16 {
        guard count >= o + 2 else { return 0 }
        return UInt16(self[o]) | (UInt16(self[o + 1]) << 8)
    }
    func le32(_ o: Int) -> UInt32 {
        guard count >= o + 4 else { return 0 }
        return UInt32(self[o]) | (UInt32(self[o + 1]) << 8) |
               (UInt32(self[o + 2]) << 16) | (UInt32(self[o + 3]) << 24)
    }
    func le64(_ o: Int) -> UInt64 {
        guard count >= o + 8 else { return 0 }
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(self[o + i]) << (8 * i) }
        return v
    }
}

enum WimEditor {
    /// wimlib 1.14.4 的 `WIMLIB_ERR_UNSUPPORTED`：源 WIM 带 solid（ESD 固态压缩）资源时，
    /// `wimlib_split` 拒绝拆分并返回这个码。
    private static let errUnsupported: Int32 = 68

    /// 拆成 <4GiB 的分卷 WIM，DISM/Setup 用 install.swm + install2.swm 读取。
    /// 拆分前清掉旧 swm；失败时回滚半成品，避免下次重试被脏文件干扰。
    /// 源镜像是 solid/ESD 固态压缩（如第三方精简 ISO 把 install.wim 重新压成 solid）时，
    /// 先导出成标准 LZX 非 solid WIM，再拆分（转换临时文件用完即删）。
    static func split(_ wim: URL, into dir: URL, chunkBytes: Int,
                      progress: ((Double) -> Void)? = nil) throws -> [URL] {
        let fm = FileManager.default
        func cleanSwms() {
            let swm = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
                .filter { $0.pathExtension.lowercased() == "swm" } ?? []
            swm.forEach { Self.removeQuiet($0) }
        }
        cleanSwms()

        guard wimlib_global_init(0) == 0 else {
            throw provisionErr("wimlib 初始化失败")
        }
        wimlib_set_print_errors(true)
        defer { wimlib_global_cleanup() }

        let out = dir.appendingPathComponent("install.swm")
        var converted: URL?

        do {
            var rc = try splitOnce(wim, to: out, chunkBytes: chunkBytes)
            WinLog.info("WIM", "split attempt 1 rc=\(rc) \(WinLog.memorySummary)")
            if rc == Self.errUnsupported {
                // solid WIM 不能直接 split：导出为普通 LZX WIM
                cleanSwms()
                WinLog.info("WIM", "solid/ESD WIM detected (rc=68): 开始把全部镜像导出重压为标准 LZX WIM（耗时较长，后台执行）")
                let tmp = dir.appendingPathComponent("install.nonsolid.wim")
                Self.removeQuiet(tmp)
                try convertSolidToLZX(from: wim, to: tmp)
                progress?(0.7)
                converted = tmp
                // 转换出的标准 WIM 先校验文件存在/魔数，再拆；源镜像等拆分成功后再删，
                // 避免第二次打开失败时把唯一的源镜像也弄丢。
                logFileProbe(tmp)
                WinLog.info("WIM", "converted WIM ready; splitting to swm; \(WinLog.memorySummary)")
                rc = try splitOnce(tmp, to: out, chunkBytes: chunkBytes)
                WinLog.info("WIM", "split attempt 2 rc=\(rc) \(WinLog.memorySummary)")
                if rc == 0 {
                    Self.removeQuiet(wim)
                }
            }
            guard rc == 0 else {
                cleanSwms()
                if let converted { Self.removeQuiet(converted) }
                if rc == Self.errUnsupported {
                    throw provisionErr("拆分 install 镜像失败（错误码 68 = WIMLIB_ERR_UNSUPPORTED）：已尝试把固态压缩（ESD/solid）镜像重压为标准 WIM 仍失败，请换用标准 install.wim 的 ISO 或在电脑端置备。")
                }
                throw provisionErr("拆分 install 镜像失败（错误码 \(rc)）。请换用标准 install.wim 的 ISO 或在电脑端置备。")
            }
            progress?(1.0)
        } catch {
            cleanSwms()
            if let converted { Self.removeQuiet(converted) }
            throw error
        }
        if let converted { Self.removeQuiet(converted) }

        let parts = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension.lowercased() == "swm" } ?? []
        guard !parts.isEmpty else {
            throw provisionErr("没有生成 swm 分卷")
        }
        for p in parts {
            guard let n = (try? fm.attributesOfItem(atPath: p.path))?[.size] as? NSNumber,
                  n.uint64Value > 0 else {
                Self.removeQuiet(p)
                throw provisionErr("分卷 \(p.lastPathComponent) 为空，拆分不完整")
            }
        }
        return parts.sorted { lhs, rhs in
            func idx(_ u: URL) -> Int {
                let n = u.deletingPathExtension().lastPathComponent  // install / install2
                return Int(n.dropFirst("install".count)) ?? 1
            }
            return idx(lhs) < idx(rhs)
        }
    }

    /// 打开并拆一次；返回 wimlib 错误码（0 成功）。open 失败时带 errno/诊断信息抛错。
    private static func splitOnce(_ src: URL, to out: URL, chunkBytes: Int) throws -> Int32 {
        WinLog.info("WIM", "open for split: \(src.lastPathComponent) \(logFileProbe(src))")
        let w = try openWimWithFallback(src)
        defer { wimlib_free(w) }
        return out.path.withCString { wimlib_split(w, $0, UInt64(chunkBytes), 0) }
    }

    /// 文件探针：路径 stat 大小 + 直接 POSIX open 是否可行 + 前 8 字节魔数 + errno。
    @discardableResult
    private static func logFileProbe(_ url: URL) -> String {
        let p = url.path
        var st = stat()
        errno = 0
        let stOK = stat(p, &st) == 0
        let stErr = errno
        errno = 0
        let fd = open(p, O_RDONLY)
        let openErr = errno
        var magic = "-"
        if fd >= 0 {
            var b = [UInt8](repeating: 0, count: 8)
            let n = pread(fd, &b, 8, 0)
            if n == 8 {
                magic = String(format: "%02x%02x%02x%02x%02x%02x%02x%02x", b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7])
            }
            close(fd)
        }
        let s = "path=\(p) statOK=\(stOK) size=\(stOK ? st.st_size : -1) statErrno=\(stErr) openOK=\(fd >= 0) openErrno=\(openErr) magic=\(magic)"
        WinLog.info("WIM", "probe \(s)")
        return "statOK=\(stOK) size=\(stOK ? st.st_size : -1) openOK=\(fd >= 0) errno=\(openErr) magic=\(magic)"
    }

    /// 尝试打开 WIM：直接路径 → realpath → 硬链接/复制到浅临时目录重试。
    /// 每次失败都记录 wimlib 错误码、errno 与文件探针，便于定位是文件消失、权限还是路径问题。
    private static func openWimWithFallback(_ src: URL) throws -> OpaquePointer {
        func tryOpen(_ path: String, tag: String) -> (OpaquePointer?, Int32, Int32) {
            var opened: OpaquePointer?
            errno = 0
            let rc = path.withCString { wimlib_open_wim($0, 0, &opened) }
            let e = errno
            if rc == 0, let w = opened { return (w, rc, e) }
            WinLog.info("WIM", "open \(src.lastPathComponent) [\(tag)] rc=\(rc) errno=\(e)(\(String(cString: strerror(e)))) \(logFileProbe(URL(fileURLWithPath: path)))")
            return (nil, rc, e)
        }

        let first = tryOpen(src.path, tag: "direct")
        if let w = first.0 { return w }
        let firstErr = first.2

        // A. 解析 symlink 后的真实路径
        let real = src.resolvingSymlinksInPath()
        if real.path != src.path {
            let r = tryOpen(real.path, tag: "realpath")
            if let w = r.0 { return w }
        }

        // B. 硬链接（同卷瞬间完成），失败则复制到短临时路径再试
        let alt = FileManager.default.temporaryDirectory
            .appendingPathComponent("winios-open-\(UUID().uuidString.prefix(8)).wim")
        try? FileManager.default.removeItem(at: alt)
        let linked = src.path.withCString { s in alt.path.withCString { d in link(s, d) } } == 0
        if !linked {
            try? FileManager.default.copyItem(at: src, to: alt)
        }
        if FileManager.default.fileExists(atPath: alt.path) {
            WinLog.info("WIM", "retry open via alt path linked=\(linked) alt=\(alt.path)")
            let r = tryOpen(alt.path, tag: linked ? "hardlink" : "copy")
            if let w = r.0 {
                try? FileManager.default.removeItem(at: alt)
                WinLog.info("WIM", "open succeeded via \(linked ? "hardlink" : "copy") alt=\(alt.path)")
                return w
            }
            try? FileManager.default.removeItem(at: alt)
        }

        let msg = "打开 \(src.lastPathComponent) 失败（错误码 47，errno \(firstErr)：\(String(cString: strerror(firstErr)))）；详细探针已写入 LOG/app.log"
        throw provisionErr(msg)
    }

    /// 把 solid（ESD 固态压缩）WIM 的全部镜像导出重压为标准 LZX 非 solid WIM。
    /// wimlib 能读 solid 资源、但不能写 solid；写普通 WIM 时会解压源数据再按 LZX 压缩。
    private static func convertSolidToLZX(from src: URL, to dst: URL) throws {
        // 心跳：重压期间每 10 秒往 app.log 写一行，便于判断是卡住还是被系统杀
        let hb = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        hb.schedule(deadline: .now() + 10, repeating: 10)
        hb.setEventHandler {
            WinLog.info("WIM", "converting solid->LZX ... \(WinLog.memorySummary)")
        }
        hb.resume()
        defer { hb.cancel() }

        var srcWim: OpaquePointer?
        let openRC = src.path.withCString { wimlib_open_wim($0, 0, &srcWim) }
        guard openRC == 0, let sw = srcWim else {
            throw provisionErr("打开固态压缩 install.wim 失败（错误码 \(openRC)）")
        }
        defer { wimlib_free(sw) }
        WinLog.info("WIM", "solid open ok \(WinLog.memorySummary)")

        var dstWim: OpaquePointer?
        let createRC = wimlib_create_new_wim(WIMLIB_COMPRESSION_TYPE_LZX, &dstWim)
        guard createRC == 0, let dw = dstWim else {
            throw provisionErr("创建标准 install.wim 容器失败（错误码 \(createRC)）")
        }
        defer { wimlib_free(dw) }

        let exportRC = wimlib_export_image(sw, WIMLIB_ALL_IMAGES, dw, nil, nil, WIMLIB_EXPORT_FLAG_BOOT)
        guard exportRC == 0 else {
            throw provisionErr("导出 install 镜像失败（错误码 \(exportRC)）")
        }
        WinLog.info("WIM", "export ok, writing LZX WIM... \(WinLog.memorySummary)")

        // 自己创建/关闭输出 fd 再交给 wimlib_write_to_fd：避免 wimlib 内部建文件后
        // 立即按路径重开出现 OPEN(47) 的问题，同时显式 fsync。
        try? FileManager.default.removeItem(at: dst)
        let outFD = open(dst.path, O_RDWR | O_CREAT | O_TRUNC, 0644)
        guard outFD >= 0 else {
            throw provisionErr("创建标准 install.wim 失败（errno \(errno)：\(String(cString: strerror(errno)))）")
        }
        _ = fcntl(outFD, F_NOCACHE, 1)
        let writeRC = wimlib_write_to_fd(dw, outFD, WIMLIB_ALL_IMAGES, 0, 0)
        fsync(outFD)
        var st = stat()
        let stOK = fstat(outFD, &st) == 0
        let outSize = stOK ? st.st_size : -1
        close(outFD)
        WinLog.info("WIM", "write_to_fd rc=\(writeRC) outSize=\(outSize) \(WinLog.memorySummary)")
        guard writeRC == 0 else {
            Self.removeQuiet(dst)
            throw provisionErr("写入标准 install.wim 失败（错误码 \(writeRC)）")
        }
        // 校验写出的标准 WIM 可被路径 stat/open 并带 MSWIM 头
        let probe = logFileProbe(dst)
        guard outSize > (1 << 20) else {
            throw provisionErr("转换出的标准 install.wim 大小为 \(outSize) 字节，异常（\(probe)）")
        }
    }

    private static func removeQuiet(_ u: URL) {
        try? FileManager.default.removeItem(at: u)
    }
}
#endif
