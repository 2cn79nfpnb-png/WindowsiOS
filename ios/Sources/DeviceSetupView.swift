// SPDX-License-Identifier: GPL-2.0-or-later
//
// DeviceSetupView.swift
// 手机端「装机向导」。三步：固件 / 磁盘 / 开 JIT，全在设备上完成。
// 视觉：「Obsidian Sapphire」——深空曜石底 + 冰蓝极光 + 毛玻璃步骤卡。

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct DeviceSetupView: View {
    @ObservedObject var setup: DeviceSetup
    @ObservedObject var vm: VMViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var importing: SetupArtifact? = nil
    @State private var showLinkPrompt = false
    @State private var linkTarget: SetupArtifact = .disk
    @State private var linkText = ""
    @State private var showFilesHelp = false
    @State private var pickingISO = false
    @State private var pickingPairing = false
    @ObservedObject private var provisioner = OnDeviceProvisioner.shared
    @ObservedObject private var jitStore = WinJITStore.shared

    private let haptic = UIImpactFeedbackGenerator(style: .light)

    // MARK: - 进度

    private var hasFirmware: Bool { setup.artifacts[.codeFD] != nil }
    private var hasVars: Bool { setup.artifacts[.varsFD] != nil }
    private var hasDisk: Bool { setup.artifacts[.disk] != nil || setup.hasInstallerMedia }

    private var doneCount: Int {
        var n = 0
        if vm.isJITLive { n += 1 }
        if hasFirmware { n += 1 }
        if hasVars { n += 1 }
        if hasDisk { n += 1 }
        return n
    }

    private var progress: Double { Double(doneCount) / 4.0 }

    private var missingText: String {
        var items: [String] = []
        if !vm.isJITLive { items.append("JIT") }
        if !hasFirmware { items.append("code.fd") }
        if !hasVars { items.append("vars.fd") }
        if !hasDisk { items.append("系统盘 / 安装介质") }
        return items.isEmpty ? "全部就绪，可以起飞" : "还差：" + items.joined(separator: "、")
    }

    // MARK: - Body

    var body: some View {
        ZStack {
            WinBackdrop()

            ScrollView {
                VStack(spacing: 14) {
                    heroCard
                    jitCard
                    filesCard
                    if OnDeviceProvisioner.isCompiledIn { isoCard }
                    launchCard
                    if !setup.message.isEmpty { messageBanner }
                    Color.clear.frame(height: 18)
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
        }
        .safeAreaInset(edge: .top, spacing: 0) { topBar }
        .overlay { busyOverlay }
        .preferredColorScheme(.dark)
        .fileImporter(
            isPresented: $pickingISO,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            // 安全作用域必须一直持有到装机结束：defer 在这里会被立刻执行，
            // 而真正读盘发生在异步 Task 里，提前释放就会报 "don't have permission to view it"。
            let scoped = url.startAccessingSecurityScopedResource()
            Task {
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                await provisioner.provision(isoURL: url, into: setup.machineDir)
            }
        }
        .fileImporter(
            isPresented: $pickingPairing,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            Task { @MainActor in _ = jitStore.importPairing(from: url) }
        }
        .fileImporter(
            isPresented: Binding(get: { importing != nil },
                                 set: { if !$0 { importing = nil } }),
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            defer { importing = nil }
            guard let artifact = importing, case .success(let urls) = result, let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                try setup.importFile(from: url, as: artifact)
            } catch {
                setup.message = "导入失败：\(error.localizedDescription)"
            }
        }
        .alert("从链接下载", isPresented: $showLinkPrompt) {
            TextField("https://…/文件", text: $linkText)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
            Button("下载") {
                guard let u = URL(string: linkText) else { return }
                Task { await setup.download(u, as: linkTarget) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(linkTarget.hint)
        }
        .alert("用「文件」App 放文件", isPresented: $showFilesHelp) {
            Button("好", role: .cancel) {}
        } message: {
            Text("「文件」→ 我的 iPhone → Windows 11 → Machines/Win11\n把 code.fd、vars.fd、windows11.hvsparse 拖进去即可。")
        }
    }

    // MARK: - 顶栏

    private var topBar: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(WinTheme.aurora)
                    .frame(width: 34, height: 34)
                    .shadow(color: WinTheme.blue.opacity(0.55), radius: 9, x: 0, y: 3)
                WindowsLogoMark(size: 16, color: Color(red: 0.02, green: 0.04, blue: 0.09))
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("装机向导")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                Text("ON-DEVICE PROVISIONER")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .tracking(1.8)
                    .foregroundStyle(WinTheme.iceDim.opacity(0.62))
            }
            Spacer()
            Button {
                haptic.impactOccurred(intensity: 0.5)
                dismiss()
            } label: {
                Text("完成")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WinTheme.ice)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                    .overlay(Capsule().strokeBorder(WinTheme.iceDim.opacity(0.32), lineWidth: 0.7))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(
            LinearGradient(
                colors: [WinTheme.ink.opacity(0.94), WinTheme.ink.opacity(0.62), WinTheme.ink.opacity(0.0)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    // MARK: - 英雄进度卡

    private var heroCard: some View {
        HStack(spacing: 16) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.08), lineWidth: 7)
                Circle()
                    .trim(from: 0, to: max(0.001, progress))
                    .stroke(
                        AngularGradient(
                            colors: [WinTheme.blue, WinTheme.cyan, WinTheme.ice, WinTheme.blue],
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: 7, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .shadow(color: WinTheme.cyan.opacity(0.55), radius: 6)
                VStack(spacing: 0) {
                    Text("\(doneCount)")
                        .font(.system(size: 24, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                    Text("/ 4")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(WinTheme.iceDim.opacity(0.7))
                }
            }
            .frame(width: 76, height: 76)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    WindowsLogoMark(size: 11, color: WinTheme.ice)
                    Text("WINDOWS 11 ARM64")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .tracking(1.6)
                        .foregroundStyle(WinTheme.ice)
                }
                Text("在这台 iPhone 上直接装机")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(missingText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(doneCount == 4 ? WinTheme.ok : WinTheme.iceDim.opacity(0.82))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 6) {
                    WinStatusPill(text: vm.isJITLive ? "TXM JIT LIVE" : "JIT OFF", tint: vm.isJITLive ? WinTheme.ok : WinTheme.warn)
                    WinStatusPill(
                        text: ByteCountFormatter.string(fromByteCount: setup.freeDiskBytes(), countStyle: .file) + " FREE",
                        tint: WinTheme.cyan
                    )
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .glassCard(corner: 24, tint: WinTheme.cyan)
    }

    // MARK: - 通用步骤卡

    private func stepCard<Content: View>(
        index: Int,
        title: String,
        subtitle: String,
        tint: Color,
        state: WinStepState,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 11) {
                ZStack {
                    Circle()
                        .fill(state == .done ? tint.opacity(0.22) : Color.white.opacity(0.06))
                        .frame(width: 34, height: 34)
                        .overlay(
                            Circle().strokeBorder(state == .done ? tint.opacity(0.7) : Color.white.opacity(0.16), lineWidth: 0.9)
                        )
                    if state == .done {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .heavy))
                            .foregroundStyle(tint)
                    } else {
                        Text("\(index)")
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(subtitle)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .tracking(1.4)
                        .foregroundStyle(WinTheme.iceDim.opacity(0.55))
                }
                Spacer(minLength: 6)
                WinStatusPill(text: pillText(state), tint: pillTint(state, tint), filled: state == .done)
            }
            content()
        }
        .padding(14)
        .glassCard(corner: 20, tint: tint)
    }

    private func pillText(_ state: WinStepState) -> String {
        switch state {
        case .done: return "就绪"
        case .active: return "进行中"
        case .waiting: return "待完成"
        }
    }

    private func pillTint(_ state: WinStepState, _ tint: Color) -> Color {
        switch state {
        case .done: return WinTheme.ok
        case .active: return tint
        case .waiting: return WinTheme.iceDim
        }
    }

    // MARK: - 第 1 步 · 执行引擎

    private var jitCard: some View {
        stepCard(
            index: 1,
            title: "执行引擎",
            subtitle: "TXM JIT · STEP 01",
            tint: WinTheme.violet,
            state: vm.isJITLive ? .done : .active
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill((vm.isJITLive ? WinTheme.ok : WinTheme.warn).opacity(0.18))
                            .frame(width: 24, height: 24)
                        Circle()
                            .fill(vm.isJITLive ? WinTheme.ok : WinTheme.warn)
                            .frame(width: 8, height: 8)
                            .shadow(color: (vm.isJITLive ? WinTheme.ok : WinTheme.warn).opacity(0.8), radius: 4)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(vm.isJITLive ? "JIT 已就绪" : "JIT 未启用")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                        Text(vm.jitStatusText)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(WinTheme.iceDim.opacity(0.72))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 6)
                    if !vm.isJITLive {
                        WinActionButton(title: "启用 JIT", icon: "bolt.fill", kind: .primary) {
                            haptic.impactOccurred(intensity: 0.6)
                            vm.requestStikDebugJIT()
                        }
                    }
                }
                HStack(spacing: 8) {
                    WinStatusPill(
                        text: jitStore.builtInAvailable
                            ? (jitStore.pairingReady ? "内置引擎 · 配对就绪" : "内置引擎 · 待导入配对文件")
                            : "内置引擎不可用",
                        tint: jitStore.builtInAvailable ? (jitStore.pairingReady ? WinTheme.ok : WinTheme.warn) : WinTheme.iceDim
                    )
                    Spacer(minLength: 6)
                    if jitStore.builtInAvailable {
                        WinActionButton(title: "导入配对文件", icon: "doc.badge.arrow.up", kind: .ghost) {
                            pickingPairing = true
                        }
                        .disabled(jitStore.busy)
                        WinActionButton(title: "重置 DDI", icon: "arrow.counterclockwise", kind: .ghost) {
                            jitStore.resetDDI()
                        }
                        .disabled(jitStore.busy)
                    }
                }
                if !jitStore.statusText.isEmpty {
                    Text(jitStore.statusText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle((jitStore.lastError == nil ? WinTheme.cyan : WinTheme.danger).opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("点「启用 JIT」优先走内置 StikJIT 引擎：App 自带的助手插件（PlugIns/WinJITHelper.appex）读取「文件」→ 本 App → StikJIT/pairingFile.plist 的配对文件，准备 DDI 后 attach 本进程并下发 henge-jit.js。没导入配对文件或系统低于 iOS 17.4 时自动回落到外部 StikDebug / StikJIT。内置引擎需要 LocalDevVPN 在线与开发者模式。")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 第 2 步 · 系统文件

    private var filesState: WinStepState {
        if hasFirmware && hasVars && hasDisk { return .done }
        if hasFirmware || hasVars || hasDisk || setup.hasInstallerMedia { return .active }
        return .waiting
    }

    private var filesCard: some View {
        stepCard(
            index: 2,
            title: "系统文件",
            subtitle: "FIRMWARE · NVRAM · DISK",
            tint: WinTheme.blue,
            state: filesState
        ) {
            VStack(spacing: 8) {
                ForEach(SetupArtifact.allCases) { a in
                    artifactRow(a)
                }
                if let ib = setup.installerBytes {
                    installerRow(bytes: ib)
                }
                Divider().overlay(Color.white.opacity(0.08))
                HStack(spacing: 8) {
                    WinActionButton(title: "生成 vars.fd（NVRAM）", icon: "doc.badge.plus", kind: .secondary) {
                        haptic.impactOccurred(intensity: 0.5)
                        try? setup.generateNVRAM()
                    }
                    Spacer(minLength: 6)
                    Text("Documents/Machines/Win11")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(WinTheme.iceDim.opacity(0.5))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
        }
    }

    private func artifactIcon(_ a: SetupArtifact) -> String {
        switch a {
        case .codeFD: return "memorychip"
        case .varsFD: return "externaldrive"
        case .disk: return "internaldrive"
        }
    }

    private func artifactRow(_ a: SetupArtifact) -> some View {
        let present = setup.artifacts[a] != nil
        return HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(present ? AnyShapeStyle(WinTheme.aurora) : AnyShapeStyle(Color.white.opacity(0.06)))
                    .frame(width: 38, height: 38)
                Image(systemName: artifactIcon(a))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(present ? Color(red: 0.02, green: 0.05, blue: 0.10) : WinTheme.iceDim.opacity(0.7))
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(a.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if present {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(WinTheme.ok)
                    }
                }
                if present {
                    Text(setup.sizeText(for: a))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(WinTheme.iceDim.opacity(0.75))
                } else if a == .disk && setup.hasInstallerMedia {
                    Text("安装介质与空白系统盘已就绪，首启 WinPE 自动无人值守安装")
                        .font(.system(size: 11))
                        .foregroundStyle(WinTheme.warn)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(a.hint)
                        .font(.system(size: 11))
                        .foregroundStyle(WinTheme.iceDim.opacity(0.6))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            HStack(spacing: 6) {
                WinIconButton(icon: "square.and.arrow.down", tint: WinTheme.ice, help: "导入 \(a.rawValue)") {
                    importing = a
                }
                WinIconButton(icon: "link", tint: WinTheme.ice, help: "从链接下载 \(a.rawValue)") {
                    linkTarget = a
                    linkText = ""
                    showLinkPrompt = true
                }
                if present {
                    WinIconButton(icon: "trash", tint: WinTheme.danger, help: "删除 \(a.rawValue)") {
                        try? FileManager.default.removeItem(at: setup.machineDir.appendingPathComponent(a.rawValue))
                        setup.refresh()
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.white.opacity(present ? 0.055 : 0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.white.opacity(present ? 0.10 : 0.06), lineWidth: 0.6)
        )
    }

    private func installerRow(bytes: Int64) -> some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(WinTheme.aurora)
                    .frame(width: 38, height: 38)
                Image(systemName: "opticaldrive")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(red: 0.02, green: 0.05, blue: 0.10))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("安装介质 installer.img")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) + " · WinPE 无人值守")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(WinTheme.iceDim.opacity(0.75))
            }
            Spacer(minLength: 6)
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 13))
                .foregroundStyle(WinTheme.ok)
            WinIconButton(icon: "trash", tint: WinTheme.danger, help: "移除 installer.img（装完后可清掉，释放 12GB）") {
                try? FileManager.default.removeItem(at: setup.machineDir.appendingPathComponent("installer.img"))
                setup.refresh()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.white.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6)
        )
    }

    // MARK: - 第 3 步 · 机内 ISO 装机

    private var isoState: WinStepState {
        if provisioner.running { return .active }
        if provisioner.overallProgress >= 1.0 { return .done }
        // 失败后保留高亮，配合红色报错条定位问题
        if provisioner.errorText != nil { return .active }
        return .waiting
    }

    private var isoCard: some View {
        stepCard(
            index: 3,
            title: "机内 ISO 装机",
            subtitle: "WIM CARVE · SWM · UNATTENDED",
            tint: WinTheme.cyan,
            state: isoState
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("选中官方 Win11 ARM64 ISO 后，本机会雕刻 install.wim、拆成 swm、建 12GB 安装介质和 64GB 空白系统盘；首启 WinPE 按 Autounattend 全自动分区、落地、建管理员账户，中途无需点选。需要约 20GB 空闲，耗时 20–40 分钟。")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.52))
                    .fixedSize(horizontal: false, vertical: true)

                Text("日志目录：文件 App → 我的 iPhone → Windows 11 → LOG（app.log / crash-*.txt）。遇到闪退或报错时把整个 LOG 文件夹发回即可定位。")
                    .font(.system(size: 11))
                    .foregroundStyle(WinTheme.cyan.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    WinActionButton(
                        title: provisioner.running ? "装机进行中…" : "从 Windows ISO 安装",
                        icon: "opticaldiscdrive",
                        kind: provisioner.running ? .ghost : .primary
                    ) {
                        haptic.impactOccurred(intensity: 0.6)
                        pickingISO = true
                    }
                    .disabled(provisioner.running)

                    if provisioner.running {
                        Text("\(Int((provisioner.overallProgress * 100).rounded()))%")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(WinTheme.cyan)
                    }
                    Spacer(minLength: 0)
                }

                if provisioner.running || provisioner.overallProgress > 0 {
                    WinProgressBar(value: provisioner.overallProgress, tint: WinTheme.cyan)
                }

                if !provisioner.steps.isEmpty {
                    VStack(spacing: 5) {
                        ForEach(Array(provisioner.steps.enumerated()), id: \.offset) { entry in
                            provisionStepRow(step: entry.element)
                        }
                    }
                }

                if let err = provisioner.errorText { errorBanner(err) }
                if let note = provisioner.note { noteBanner(note) }
            }
        }
    }

    private func provisionStepRow(step: ProvisionStep) -> some View {
        HStack(alignment: .top, spacing: 9) {
            stepIcon(step.state)
                .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.title)
                    .font(.system(size: 12.5, weight: stepWeight(step.state), design: .monospaced))
                    .foregroundStyle(stepColor(step.state))
                    .fixedSize(horizontal: false, vertical: true)
                if case .failed(let m) = step.state {
                    Text(m)
                        .font(.system(size: 10.5))
                        .foregroundStyle(WinTheme.danger.opacity(0.92))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(stepFill(step.state))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(stepStroke(step.state), lineWidth: 0.6)
        )
    }

    @ViewBuilder
    private func stepIcon(_ st: ProvisionStep.State) -> some View {
        switch st {
        case .pending:
            Image(systemName: "circle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(WinTheme.iceDim.opacity(0.45))
        case .running:
            ProgressView()
                .controlSize(.mini)
                .tint(WinTheme.cyan)
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(WinTheme.ok)
        case .failed:
            Image(systemName: "xmark.octagon.fill")
                .font(.system(size: 13))
                .foregroundStyle(WinTheme.danger)
        }
    }

    private func stepColor(_ st: ProvisionStep.State) -> Color {
        switch st {
        case .pending: return WinTheme.iceDim.opacity(0.55)
        case .running: return .white
        case .done: return WinTheme.ice.opacity(0.92)
        case .failed: return WinTheme.danger
        }
    }

    private func stepWeight(_ st: ProvisionStep.State) -> Font.Weight {
        switch st {
        case .running: return .semibold
        case .failed: return .semibold
        default: return .regular
        }
    }

    private func stepFill(_ st: ProvisionStep.State) -> Color {
        switch st {
        case .running: return WinTheme.cyan.opacity(0.12)
        case .failed: return WinTheme.danger.opacity(0.10)
        case .done: return Color.white.opacity(0.045)
        case .pending: return Color.white.opacity(0.025)
        }
    }

    private func stepStroke(_ st: ProvisionStep.State) -> Color {
        switch st {
        case .running: return WinTheme.cyan.opacity(0.45)
        case .failed: return WinTheme.danger.opacity(0.40)
        default: return Color.white.opacity(0.07)
        }
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.octagon.fill")
                .font(.system(size: 12))
                .foregroundStyle(WinTheme.danger)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(WinTheme.danger.opacity(0.95))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(WinTheme.danger.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(WinTheme.danger.opacity(0.36), lineWidth: 0.7)
        )
    }

    private func noteBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(WinTheme.warn)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(WinTheme.warn.opacity(0.95))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(WinTheme.warn.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(WinTheme.warn.opacity(0.36), lineWidth: 0.7)
        )
    }

    // MARK: - 第 4 步 · 起飞

    private var launchReady: Bool { setup.isReady && vm.isJITLive }
    private var launchIndex: Int { OnDeviceProvisioner.isCompiledIn ? 4 : 3 }

    private var launchCard: some View {
        stepCard(
            index: launchIndex,
            title: "起飞",
            subtitle: "BOOT WINDOWS 11 ARM64",
            tint: WinTheme.ok,
            state: vm.isVMRunning ? .active : .waiting
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    WinActionButton(
                        title: vm.isVMRunning ? "返回 Windows" : "启动 Windows",
                        icon: "play.fill",
                        kind: .primary
                    ) {
                        haptic.impactOccurred(intensity: 0.7)
                        vm.startOrRetry()
                        if WinIOSBridge.shared.isVMRunning { dismiss() }
                    }
                    .disabled(!launchReady)

                    Spacer(minLength: 6)

                    VStack(alignment: .trailing, spacing: 2) {
                        Text(launchReady ? "READY TO BOOT" : "LOCKED")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .tracking(1.0)
                            .foregroundStyle(launchReady ? WinTheme.ok : WinTheme.warn)
                        Text("可用空间 " + ByteCountFormatter.string(fromByteCount: setup.freeDiskBytes(), countStyle: .file))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(WinTheme.iceDim.opacity(0.6))
                    }
                }

                if !launchReady {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(WinTheme.warn)
                        Text(missingText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(WinTheme.warn.opacity(0.9))
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    // MARK: - 杂项

    private var messageBanner: some View {
        HStack(spacing: 9) {
            Image(systemName: "text.bubble.fill")
                .font(.system(size: 12))
                .foregroundStyle(WinTheme.cyan)
            Text(setup.message)
                .font(.system(size: 12))
                .foregroundStyle(WinTheme.ice.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(11)
        .glassCard(corner: 14, tint: WinTheme.cyan)
    }

    @ViewBuilder
    private var busyOverlay: some View {
        if let busy = setup.busy {
            ZStack {
                Color.black.opacity(0.55).ignoresSafeArea()
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(WinTheme.cyan)
                    Text(busy)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(WinTheme.ice)
                    if setup.progress > 0 {
                        WinProgressBar(value: setup.progress, tint: WinTheme.cyan)
                            .frame(width: 150)
                    }
                }
                .padding(22)
                .glassCard(corner: 18, tint: WinTheme.cyan)
            }
            .transition(.opacity)
        }
    }
}