// SPDX-License-Identifier: GPL-2.0-or-later
//
// DeviceSetupView.swift
// 手机端「装机向导」。三步：固件 / 磁盘 / 开 JIT，全在设备上完成。

import SwiftUI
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
    @ObservedObject private var provisioner = OnDeviceProvisioner.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        Circle().fill(vm.isJITLive ? .green : .orange).frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(vm.isJITLive ? "JIT 已就绪" : "JIT 未启用")
                                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            Text(vm.jitStatusText)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !vm.isJITLive {
                            Button("启用") { vm.requestStikDebugJIT() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        }
                    }
                } header: {
                    Text("第 1 步 · 执行引擎")
                } footer: {
                    Text("点「启用」会拉起 StikDebug / StikJIT，由它把本进程标成被调试状态并下发 henge-jit.js。没有安装这类工具时，本步无法绕过——iOS 不允许普通 App 自己生成可执行代码。")
                }

                Section {
                    ForEach(SetupArtifact.allCases) { a in
                        artifactRow(a)
                    }
                    Button {
                        try? setup.generateNVRAM()
                    } label: {
                        Label("生成 vars.fd（NVRAM）", systemImage: "doc.badge.plus")
                    }
                } header: {
                    Text("第 2 步 · 系统文件")
                } footer: {
                    Text("放到 Documents/Machines/Win11。也可以在「文件」App 里直接拖进本 App 的文件夹，效果一样。")
                }

                if OnDeviceProvisioner.isCompiledIn { isoProvisionSection }

                Section {
                    Button {
                        vm.startOrRetry()
                        if WinIOSBridge.shared.isVMRunning { dismiss() }
                    } label: {
                        Label("启动 Windows", systemImage: "play.fill")
                    }
                    .disabled(!setup.isReady || !vm.isJITLive)

                    Text("可用空间 \(ByteCountFormatter.string(fromByteCount: setup.freeDiskBytes(), countStyle: .file))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                } header: {
                    Text("第 3 步 · 起飞")
                }

                if !setup.message.isEmpty {
                    Section { Text(setup.message).font(.footnote) }
                }
            }
            .navigationTitle("装机向导")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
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
            .overlay {
                if let busy = setup.busy {
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.large)
                        Text(busy).font(.footnote.monospaced())
                    }
                    .padding(24)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
    }


    @ViewBuilder
    private var isoProvisionSection: some View {
        Section {
            Button {
                pickingISO = true
            } label: {
                Label("从 Windows ISO 安装", systemImage: "opticaldiscdrive")
            }
            .disabled(provisioner.running)

            ForEach(Array(provisioner.steps.enumerated()), id: \.offset) { _, step in
                HStack(spacing: 8) {
                    stepIcon(step.state)
                    Text(step.title).font(.system(size: 12, design: .monospaced))
                    Spacer()
                    if case .failed(let m) = step.state {
                        Text(m).font(.system(size: 10)).foregroundStyle(.red).lineLimit(2)
                    }
                }
            }
            if provisioner.running {
                ProgressView(value: provisioner.overallProgress)
            }
            if let err = provisioner.errorText {
                Text(err).font(.footnote).foregroundStyle(.red)
            }
            if let note = provisioner.note {
                Text(note).font(.footnote).foregroundStyle(.orange)
            }
        } header: {
            Text("或 · 在机内从 ISO 装机")
        } footer: {
            Text("选中官方 Win11 ARM64 ISO 后，本机会雕刻 install.wim、拆成 swm、建 12GB 安装介质和 64GB 空白系统盘；首启 WinPE 按 Autounattend 全自动分区、落地、建管理员账户，中途无需点选。需要约 20GB 空闲，耗时 20–40 分钟。")
        }
    }

    @ViewBuilder
    private func stepIcon(_ st: ProvisionStep.State) -> some View {
        switch st {
        case .pending: Image(systemName: "circle").foregroundStyle(.secondary)
        case .running: ProgressView().controlSize(.mini)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }

    private func artifactRow(_ a: SetupArtifact) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: setup.artifacts[a] != nil ? "checkmark.circle.fill" : "circle.dashed")
                    .foregroundStyle(setup.artifacts[a] != nil ? .green : .secondary)
                Text(a.title).font(.system(size: 14, weight: .medium))
                Spacer()
                Text(setup.sizeText(for: a))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                if a == .disk && setup.artifacts[.disk] == nil && setup.hasInstallerMedia {
                    Text("安装介质与空白系统盘已就绪，首启 WinPE 自动无人值守安装")
                        .font(.caption).foregroundStyle(.orange)
                }
                Button("导入文件") { importing = a }
                Button("从链接") { linkTarget = a; linkText = ""; showLinkPrompt = true }
                if setup.artifacts[a] != nil {
                    Button("删除", role: .destructive) {
                        try? FileManager.default.removeItem(at: setup.machineDir.appendingPathComponent(a.rawValue))
                        setup.refresh()
                    }
                }
                Spacer()
            }
            .font(.caption)
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }
}
