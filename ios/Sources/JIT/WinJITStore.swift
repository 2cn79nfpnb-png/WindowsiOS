// SPDX-License-Identifier: GPL-2.0-or-later
// WinJITStore.swift
// 内置 JIT 引擎的宿主侧状态与入口：
//   - 配对文件固定放 Documents/StikJIT/pairingFile.plist（可从「文件」App 拖入或点「导入配对文件」）
//   - enableBuiltIn() 拉起 WinJITHelper.appex 完成 DDI 准备 + attach 本进程 + 执行 henge-jit.js
//   - prepareDevice() / resetDDI() 对应准备与缓存重置
import Combine
import Darwin
import Foundation

@MainActor
final class WinJITStore: ObservableObject {
    static let shared = WinJITStore()

    @Published private(set) var pairingBytes: Int = 0
    @Published private(set) var busy: Bool = false
    @Published private(set) var txmPresent: Bool? = nil
    @Published var statusText: String = ""
    @Published private(set) var lastError: String? = nil

    let pairingURL: URL

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        pairingURL = docs.appendingPathComponent("StikJIT/pairingFile.plist")
        refresh()
    }

    var unavailableReason: String? { WinBuiltInJIT.unavailableReason }
    var builtInAvailable: Bool { unavailableReason == nil }
    var pairingReady: Bool { pairingBytes > 0 }

    func refresh() {
        let attrs = try? FileManager.default.attributesOfItem(atPath: pairingURL.path)
        pairingBytes = (attrs?[.size] as? NSNumber)?.intValue ?? 0
    }

    /// 调用方负责安全作用域（这里自己 start/stop，fileImporter 的 URL 可直接传入）。
    @discardableResult
    func importPairing(from url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard !data.isEmpty else {
                lastError = "配对文件为空"
                statusText = "配对文件为空，未导入"
                return false
            }
            try FileManager.default.createDirectory(at: pairingURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: pairingURL, options: .atomic)
            lastError = nil
            txmPresent = nil
            refresh()
            statusText = "配对文件已导入（\(data.count) 字节）"
            return true
        } catch {
            lastError = error.localizedDescription
            statusText = "导入配对文件失败：\(error.localizedDescription)"
            return false
        }
    }

    func removePairing() {
        try? FileManager.default.removeItem(at: pairingURL)
        refresh()
        statusText = "已移除配对文件"
    }

    func scriptBase64() -> String? {
        guard let p = Bundle.main.path(forResource: "henge-jit", ofType: "js"),
              let d = try? Data(contentsOf: URL(fileURLWithPath: p)), !d.isEmpty else { return nil }
        return d.base64EncodedString()
    }

    private func pairingData() -> Data? {
        guard let d = try? Data(contentsOf: pairingURL), !d.isEmpty else { return nil }
        return d
    }

    /// 内置引擎：拉起插件进程，由它准备 DDI 并 attach 本进程、执行 henge-jit.js。
    /// 成功后由 App 内的 JIT 轮询器（vm.startJITPoller）接住 CS_DEBUGGED 并真正取得 JIT 权限。
    func enableBuiltIn() {
        guard !busy else { return }
        if let reason = unavailableReason {
            lastError = reason
            statusText = "内置 JIT 不可用：\(reason)"
            return
        }
        guard let pd = pairingData() else {
            lastError = "缺少配对文件"
            statusText = "内置 JIT 需要先导入配对文件（Documents/StikJIT/pairingFile.plist）"
            return
        }
        guard let b64 = scriptBase64() else {
            lastError = "缺少 henge-jit.js"
            statusText = "内置 JIT 失败：安装包内没有 henge-jit.js"
            return
        }
        busy = true
        lastError = nil
        WinLog.info("JIT", "enableBuiltIn start pid=\(getpid()) pairingBytes=\(pd.count) scriptB64=\(b64.count)")
        statusText = "内置引擎：准备 DDI 并 attach 本进程…"
        let request = WinJITRequest.enable(targetPID: getpid(), pairingData: pd, scriptBase64: b64, rsdPort: nil)
        WinBuiltInJIT.send(request, started: { [weak self] in
            self?.statusText = "内置引擎已启动：正在准备 DDI / 附着调试器…"
        }) { [weak self] result in
            guard let self else { return }
            self.busy = false
            switch result {
            case .success(let r):
                WinLog.info("JIT", "enableBuiltIn result success=\(r.success) txm=\(String(describing: r.txmPresent)) msg=\(r.message)")
                self.txmPresent = r.txmPresent
                self.lastError = r.success ? nil : r.message
                self.statusText = r.success ? "内置 JIT 已注入：\(r.message)" : "内置 JIT 失败：\(r.message)"
            case .failure(let e):
                WinLog.info("JIT", "enableBuiltIn failure: \(e.localizedDescription)")
                self.lastError = e.localizedDescription
                self.statusText = "内置 JIT 失败：\(e.localizedDescription)"
            }
        }
    }

    func prepareDevice() {
        guard !busy else { return }
        if let reason = unavailableReason {
            lastError = reason
            statusText = "内置 JIT 不可用：\(reason)"
            return
        }
        guard let pd = pairingData() else {
            lastError = "缺少配对文件"
            statusText = "准备前请先导入配对文件"
            return
        }
        busy = true
        lastError = nil
        statusText = "正在检查 LocalDevVPN / 下载挂载 DDI…"
        WinLog.info("JIT", "prepareDevice start pairingBytes=\(pd.count)")
        WinBuiltInJIT.send(.prepare(pairingData: pd, rsdPort: nil), started: { [weak self] in
            self?.statusText = "助手插件已启动：准备 DDI…"
        }) { [weak self] result in
            guard let self else { return }
            self.busy = false
            switch result {
            case .success(let r):
                WinLog.info("JIT", "prepareDevice result success=\(r.success) msg=\(r.message)")
                self.txmPresent = r.txmPresent
                self.lastError = r.success ? nil : r.message
                self.statusText = r.success ? "DDI 就绪，可以启用 JIT" : "准备失败：\(r.message)"
            case .failure(let e):
                WinLog.info("JIT", "prepareDevice failure: \(e.localizedDescription)")
                self.lastError = e.localizedDescription
                self.statusText = "准备失败：\(e.localizedDescription)"
            }
        }
    }

    func resetDDI() {
        guard !busy else { return }
        if let reason = unavailableReason {
            lastError = reason
            statusText = "内置 JIT 不可用：\(reason)"
            return
        }
        busy = true
        lastError = nil
        statusText = "正在重置 DDI 缓存…"
        WinBuiltInJIT.send(.resetDDI, started: {}, completion: { [weak self] result in
            guard let self else { return }
            self.busy = false
            switch result {
            case .success(let r):
                self.lastError = r.success ? nil : r.message
                self.statusText = r.success ? "DDI 缓存已重置" : "重置失败：\(r.message)"
            case .failure(let e):
                self.lastError = e.localizedDescription
                self.statusText = "重置失败：\(e.localizedDescription)"
            }
        })
    }
}