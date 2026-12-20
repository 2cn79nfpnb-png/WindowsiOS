// SPDX-License-Identifier: GPL-2.0-or-later
// WinJITBuiltIn.swift
// 主机 App 这一侧的「内置 StikJIT 引擎」调度：用 ExtensionFoundation 的私有 NSExtension
// 接口拉起自家 PlugIns/WinJITHelper.appex（独立进程），每个请求一个扩展请求，
// enable 期间该请求一直存活到调试器 detach。实现参照 Leviidev/Henge（GPL-2.0-or-later）。
import Foundation

@objc private protocol WinNSExtensionClassShim {
    @objc(extensionWithIdentifier:error:)
    func `extension`(withIdentifier identifier: String) throws -> AnyObject
}

@objc private protocol WinNSExtensionShim {
    @objc(beginExtensionRequestWithInputItems:completion:)
    func beginExtensionRequest(withInputItems items: [Any], completion: @escaping (NSUUID?) -> Void)
    @objc(pidForRequestIdentifier:)
    func pid(forRequestIdentifier identifier: NSUUID) -> Int32
    @objc(setRequestCompletionBlock:)
    func setRequestCompletionBlock(_ block: @escaping (NSUUID?, [Any]?) -> Void)
    @objc(setRequestCancellationBlock:)
    func setRequestCancellationBlock(_ block: @escaping (NSUUID?, NSError?) -> Void)
    @objc(setRequestInterruptionBlock:)
    func setRequestInterruptionBlock(_ block: @escaping (NSUUID?) -> Void)
}

@MainActor
enum WinBuiltInJIT {
    static let helperFile = "WinJITHelper.appex"

    /// 已启动尚未结束的请求，必须保活到回调。
    private static var running: [WinHelperRequest] = []

    static var unavailableReason: String? {
#if targetEnvironment(simulator)
        return "Built-in JIT is available only on a physical device."
#else
        guard #available(iOS 17.4, *) else {
            return "Built-in JIT needs iOS 17.4 or later. Use StikDebug instead."
        }
        if getenv("LC_HOME_PATH") != nil {
            return "Built-in JIT is unavailable inside LiveContainer. Use StikDebug instead."
        }
        return nil
#endif
    }

    static var isAvailable: Bool { unavailableReason == nil }

    /// 本安装里助手插件的 bundle id；侧载器会给主 App 和插件同时追加 Team ID，这样查找仍然有效。
    static var helperIdentifier: String? {
        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent(helperFile) else { return nil }
        return Bundle(url: url)?.bundleIdentifier
    }

    static func send(_ request: WinJITRequest,
                     started: @escaping () -> Void = {},
                     completion: @escaping (Result<WinJITRequest.Response, Error>) -> Void) {
        func fail(_ code: Int, _ message: String) {
            completion(.failure(WinHelperRequest.error(code, message)))
        }
        guard unavailableReason == nil else {
            fail(1, unavailableReason ?? "Built-in JIT is unavailable.")
            return
        }
        guard let identifier = helperIdentifier else {
            fail(2, "The built-in JIT helper (PlugIns/\(helperFile)) is missing from this installation. "
                  + "Reinstall the app and keep its app extensions if your sideloader asks, or use StikDebug.")
            return
        }
        WinLog.info("JIT", "helper bundle id=\(identifier) op=\(request.operation.rawValue)")
        if NSClassFromString("NSExtension") == nil {
            let h = dlopen("/System/Library/Frameworks/ExtensionFoundation.framework/ExtensionFoundation", RTLD_NOW)
            WinLog.info("JIT", "dlopen ExtensionFoundation -> \(h == nil ? "nil" : "ok")")
        }
        guard let extensionClass = NSClassFromString("NSExtension") else {
            fail(3, "iOS did not provide the extension API the built-in JIT helper needs.")
            return
        }
        let factory = unsafeBitCast(extensionClass as AnyObject, to: WinNSExtensionClassShim.self)
        let found: AnyObject
        do {
            found = try factory.extension(withIdentifier: identifier)
        } catch {
            WinLog.info("JIT", "extension(withIdentifier:) threw: \(error.localizedDescription)")
            fail(2, "The built-in JIT helper (\(identifier)) could not be found: \(error.localizedDescription) "
                  + "Reinstall the app.")
            return
        }
        WinLog.info("JIT", "NSExtension instance acquired")
        guard let data = try? JSONEncoder().encode(request) else {
            fail(4, "The request for the built-in JIT helper could not be encoded.")
            return
        }
        let helper = WinHelperRequest(extension: found, operation: request.operation.rawValue, completion: completion)
        running.append(helper)
        helper.begin(data: data, identifier: identifier, started: started)
    }

    fileprivate static func finished(_ helper: WinHelperRequest) {
        running.removeAll { $0 === helper }
    }
}

@MainActor
private final class WinHelperRequest {
    private let shim: WinNSExtensionShim
    private let `extension`: AnyObject   // NSExtension 实例，请求期间必须保活
    private let operation: String
    private var completion: ((Result<WinJITRequest.Response, Error>) -> Void)?

    init(extension found: AnyObject, operation: String,
         completion: @escaping (Result<WinJITRequest.Response, Error>) -> Void) {
        self.extension = found
        self.shim = unsafeBitCast(found, to: WinNSExtensionShim.self)
        self.operation = operation
        self.completion = completion
    }

    func begin(data: Data, identifier: String, started: @escaping () -> Void) {
        shim.setRequestCompletionBlock { [weak self] _, items in
            let info = (items?.first as? NSExtensionItem)?.userInfo
            let payload = info?[WinJITRequest.Response.itemKey] as? Data
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.returned(payload) } }
        }
        shim.setRequestCancellationBlock { [weak self] _, error in
            let message = error?.localizedDescription ?? "the request was cancelled"
            DispatchQueue.main.async { MainActor.assumeIsolated {
                self?.end(.failure(Self.error(5, "The built-in JIT helper stopped: \(message)")))
            } }
        }
        shim.setRequestInterruptionBlock { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                self?.end(.failure(Self.error(6, "The built-in JIT helper stopped unexpectedly. Try again.")))
            } }
        }
        let item = NSExtensionItem()
        item.userInfo = [WinJITRequest.itemKey: data]
        shim.beginExtensionRequest(withInputItems: [item]) { [weak self] uuid in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self else { return }
                guard let uuid else {
                    self.end(.failure(Self.error(7, "The built-in JIT helper did not start. Reinstall the app and keep "
                                                  + "its app extensions if your sideloader asks.")))
                    return
                }
                NSLog("[WinJIT] %@: started %@ as pid %d", self.operation, identifier,
                      self.shim.pid(forRequestIdentifier: uuid))
                started()
            } }
        }
    }

    private func returned(_ payload: Data?) {
        guard let payload,
              let response = try? JSONDecoder().decode(WinJITRequest.Response.self, from: payload) else {
            end(.failure(Self.error(8, "The built-in JIT helper finished without an answer.")))
            return
        }
        NSLog("[WinJIT] %@: finished success=%d", operation, response.success ? 1 : 0)
        end(.success(response))
    }

    private func end(_ result: Result<WinJITRequest.Response, Error>) {
        guard let completion else { return }   // 只认第一个结果
        self.completion = nil
        if case .failure(let error) = result {
            NSLog("[WinJIT] %@: %@", operation, error.localizedDescription)
        }
        WinBuiltInJIT.finished(self)
        completion(result)
    }

    nonisolated static func error(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "WinBuiltInJIT", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}