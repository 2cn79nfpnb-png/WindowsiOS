// SPDX-License-Identifier: GPL-2.0-or-later
// WinJITHelper.swift
// 内置 JIT 引擎的「调试器那一半」：进程无法同步调试自己，所以由这个独立扩展进程加载
// StikJIT.xcframework，接收主机 App 的 PID、配对文件与 henge-jit.js，经 LocalDevVPN 的
// RemotePairing 隧道 attach 回去，执行脚本里的断点协议直到脚本自行 detach。
import Foundation
import StikJIT

private enum WinJITWork {
    /// 串行队列：enable 期间调试器一直挂着，同一时刻只处理一个请求。
    static let queue = DispatchQueue(label: "me.ammaar.windowsios.jit-helper.work")

    static func handle(_ request: WinJITRequest) -> WinJITRequest.Response {
        let manager = FileManager.default
        let root = manager.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StikJIT", isDirectory: true)
        let paths = DDIPaths.default(in: root)
        var configuration = StikJIT.Configuration.default
        var portNote = ""
        var needsScan = false

        if let rsdPort = request.rsdPort {
            configuration.rsdPort = rsdPort
        } else if request.operation != .resetDDI {
            let lookup = WinRSDPortResolver.resolve()
            NSLog("[WinJIT] RemotePairing port: %@", lookup.detail)
            if let port = lookup.port { configuration.rsdPort = port } else { needsScan = true }
            portNote = " [helper port lookup: \(lookup.detail); using \(configuration.rsdPort)]"
        }

        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            if request.operation == .resetDDI {
                try StikJIT.resetCachedDDI(at: paths)
                return .init(success: true, message: "Developer Disk Image cache reset.",
                             txmPresent: StikJIT.isTXMPresent)
            }

            guard let pairingData = request.pairingData, !pairingData.isEmpty else {
                throw NSError(domain: "WinJITHelper", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "The pairing file was not provided."])
            }
            let pairingURL = root.appendingPathComponent("pairingFile-\(UUID().uuidString).plist")
            try pairingData.write(to: pairingURL, options: .atomic)
            defer { try? manager.removeItem(at: pairingURL) }

            if needsScan {
                if let port = findRSDPort(pairingFile: pairingURL, base: configuration) {
                    configuration.rsdPort = port
                    portNote += " [port scan: using \(port)]"
                } else {
                    portNote += " [port scan: no RemotePairing port found]"
                }
            }

            switch request.operation {
            case .prepare:
                let readiness = StikJIT.prepareDevice(
                    pairingFile: pairingURL, paths: paths, configuration: configuration,
                    progress: { NSLog("[WinJIT] prepare: %@", String(describing: $0)) })
                switch readiness {
                case .ready(let security):
                    return .init(success: true,
                                 message: "LocalDevVPN is reachable and the Developer Disk Image is ready." + portNote,
                                 txmPresent: security.isTXMPresent)
                case .unreachable(let reason), .preparationFailed(let reason):
                    return .init(success: false, message: reason + portNote, txmPresent: StikJIT.isTXMPresent)
                @unknown default:
                    return .init(success: false, message: "StikJIT returned an unknown preparation state.",
                                 txmPresent: StikJIT.isTXMPresent)
                }
            case .enable:
                guard let targetPID = request.targetPID,
                      let scriptBase64 = request.scriptBase64, !scriptBase64.isEmpty else {
                    throw NSError(domain: "WinJITHelper", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey:
                                    "The target process or the JIT script was not provided."])
                }
                guard let scriptData = Data(base64Encoded: scriptBase64), !scriptData.isEmpty else {
                    throw NSError(domain: "WinJITHelper", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "The JIT script is not valid base64."])
                }
                // StikJIT 1.6.0 没有 customBase64，脚本要从助手进程可读的临时文件加载。
                let scriptURL = root.appendingPathComponent("henge-jit-\(UUID().uuidString).js")
                try scriptData.write(to: scriptURL, options: .atomic)
                defer { try? manager.removeItem(at: scriptURL) }
                try StikJIT.enableJIT(
                    targetPID: targetPID,
                    pairingFile: pairingURL,
                    ddiPaths: paths,
                    configuration: configuration,
                    script: .custom(scriptURL),
                    forceScript: true,
                    preparationProgress: { NSLog("[WinJIT] prepare: %@", String(describing: $0)) },
                    progress: { NSLog("[WinJIT] %@", $0) })
                return .init(success: true, message: "JIT engine attached and the script detached cleanly." + portNote,
                             txmPresent: StikJIT.isTXMPresent)
            case .resetDDI:
                preconditionFailure("Handled above")
            }
        } catch {
            return .init(success: false, message: error.localizedDescription + portNote,
                         txmPresent: StikJIT.isTXMPresent)
        }
    }

    private static let lastPortKey = "winios.jitHelper.lastRSDPort"

    /// 上次成功的端口 → 扫开放端口逐个用真实的 StikJIT 调用验证。
    private static func findRSDPort(pairingFile: URL, base: StikJIT.Configuration) -> UInt16? {
        func works(_ port: UInt16) -> Bool {
            var probe = base
            probe.rsdPort = port
            probe.connectionTimeout = 2
            return (try? StikJIT.isDDIMounted(pairingFile: pairingFile, configuration: probe)) != nil
        }
        let last = UInt16(exactly: UserDefaults.standard.integer(forKey: lastPortKey)) ?? 0
        if last != 0, works(last) { return last }
        let open = WinRSDPortScanner.openPorts(host: base.deviceAddress)
        NSLog("[WinJIT] open ports: %@", open.map(String.init).joined(separator: ","))
        guard let port = open.first(where: works) else { return nil }
        UserDefaults.standard.set(Int(port), forKey: lastPortKey)
        return port
    }
}

/// NSExtensionPrincipalClass（Info.plist 里登记）。请求以 JSON 放在第一个 input item 的
/// userInfo 里，结果以 JSON 放在 completeRequest 返回的 item 里。enable 要等到脚本 detach
/// 才返回，所以这个请求 / 这个进程会存活到调试器断开为止。
@objc(WinJITHelperHandler)
final class WinJITHelperHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let info = (context.inputItems.first as? NSExtensionItem)?.userInfo
        let data = info?[WinJITRequest.itemKey] as? Data
        WinJITWork.queue.async {
            let response: WinJITRequest.Response
            if let data, let request = try? JSONDecoder().decode(WinJITRequest.self, from: data) {
                response = WinJITWork.handle(request)
            } else {
                response = .init(success: false, message: "The JIT helper received no request.", txmPresent: nil)
            }
            let item = NSExtensionItem()
            item.userInfo = [WinJITRequest.Response.itemKey: (try? JSONEncoder().encode(response)) ?? Data()]
            context.completeRequest(returningItems: [item], completionHandler: nil)
        }
    }
}