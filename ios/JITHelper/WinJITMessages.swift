// SPDX-License-Identifier: GPL-2.0-or-later
// WinJITMessages.swift
// 主机 App 与内置 JIT 助手插件（WinJITHelper.appex）之间通过 NSExtension 请求条传递的
// JSON 消息。同一份源码同时编进两个 target。
import Foundation

struct WinJITRequest: Codable, Sendable {
    static let itemKey = "win-jit-request"

    enum Operation: String, Codable, Sendable {
        /// 检查 LocalDevVPN 连通性，下载、挂载并验证 Developer Disk Image。
        case prepare
        /// attach 到 targetPID 并执行 JIT 脚本，直到脚本自行 detach。
        case enable
        /// 清掉缓存的 DDI 文件。
        case resetDDI
    }

    let operation: Operation
    let targetPID: Int32?
    let pairingData: Data?
    let scriptBase64: String?
    /// 本机 RemotePairing 服务当前监听的端口（iOS 每次重启会换）。nil 表示让助手自己发现 / 回落默认。
    let rsdPort: UInt16?

    static func prepare(pairingData: Data, rsdPort: UInt16? = nil) -> WinJITRequest {
        WinJITRequest(operation: .prepare, targetPID: nil,
                      pairingData: pairingData, scriptBase64: nil, rsdPort: rsdPort)
    }

    static func enable(targetPID: Int32, pairingData: Data,
                       scriptBase64: String, rsdPort: UInt16? = nil) -> WinJITRequest {
        WinJITRequest(operation: .enable, targetPID: targetPID,
                      pairingData: pairingData, scriptBase64: scriptBase64, rsdPort: rsdPort)
    }

    static var resetDDI: WinJITRequest {
        WinJITRequest(operation: .resetDDI, targetPID: nil,
                      pairingData: nil, scriptBase64: nil, rsdPort: nil)
    }

    struct Response: Codable, Sendable {
        static let itemKey = "win-jit-response"
        let success: Bool
        let message: String
        let txmPresent: Bool?
    }
}