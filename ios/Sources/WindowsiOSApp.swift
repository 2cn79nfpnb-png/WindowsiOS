// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

@main
struct WindowsiOSApp: App {
    @StateObject private var viewModel: VMViewModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // 先装日志/崩溃处理器，再构造 VMViewModel，确保启动阶段闪退也有 LOG 可查
        WinLog.install()
        let info = Bundle.main.infoDictionary
        let ver = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let dev = UIDevice.current
        WinLog.info("APP", "launch v\(ver)(\(build)) iOS \(dev.systemVersion) \(dev.model) name=\(dev.name)")
        WinLog.info("APP", "LOG dir: \(WinLog.directoryPath)")
        _viewModel = StateObject(wrappedValue: VMViewModel())
        WinLog.info("APP", "VMViewModel created")
    }

    var body: some Scene {
        WindowGroup {
            SessionView(vm: viewModel)
                .preferredColorScheme(.dark)
                .onAppear {
                    WinLog.info("APP", "SessionView appeared")
                    viewModel.onAppBecameActive()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    WinLog.info("APP", "scenePhase -> \(String(describing: newPhase))")
                    if newPhase == .active {
                        viewModel.onAppBecameActive()
                    } else if newPhase == .background {
                        WinIOSBridge.shared.flushDisks()
                    }
                }
        }
    }
}
