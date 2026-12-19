// SPDX-License-Identifier: GPL-2.0-or-later
//
// SlabControlsView.swift
// 直板 iPhone 的 Windows 操作层：
//   1. 底部悬浮工具条（Esc / Tab / Win / Ctrl+Alt+Del / 旋转 / 键盘）
//   2. 可召唤的紧凑 QWERTY（带粘滞修饰键）
// 屏幕本身直接当触摸屏用（MetalDisplayView 已经把坐标 aspect-fit 过了），不再做触控板。

import SwiftUI
import UIKit

private struct SlabKey: Identifiable {
    let id = UUID()
    let label: String
    let usage: UInt8
    var units: CGFloat = 1.0
    var modifier: UInt8 = 0     // 非 0 表示这是修饰键
    var systemImage: String? = nil
    var accent: Bool = false
}

struct SlabKeyboardView: View {
    @State private var shiftOn = false
    @State private var ctrlOn = false
    @State private var altOn = false
    @State private var winOn = false
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    private static func K(_ label: String, _ usage: UInt8, _ units: CGFloat = 1.0) -> SlabKey {
        SlabKey(label: label, usage: usage, units: units)
    }

    private var rows: [[SlabKey]] {
        [
            [
                SlabKey(label: "Esc", usage: 0x29, units: 1.1),
                Self.K("1", 0x1E), Self.K("2", 0x1F), Self.K("3", 0x20), Self.K("4", 0x21),
                Self.K("5", 0x22), Self.K("6", 0x23), Self.K("7", 0x24), Self.K("8", 0x25),
                Self.K("9", 0x26), Self.K("0", 0x27),
                Self.K("-", 0x2D), Self.K("=", 0x2E),
                SlabKey(label: "⌫", usage: 0x2A, units: 1.4, systemImage: "delete.left")
            ],
            [
                SlabKey(label: "Tab", usage: 0x2B, units: 1.3),
                Self.K("q", 0x14), Self.K("w", 0x1A), Self.K("e", 0x08), Self.K("r", 0x15),
                Self.K("t", 0x17), Self.K("y", 0x1C), Self.K("u", 0x18), Self.K("i", 0x0C),
                Self.K("o", 0x12), Self.K("p", 0x13),
                Self.K("[", 0x2F), Self.K("]", 0x30), Self.K("\\", 0x31)
            ],
            [
                SlabKey(label: "Caps", usage: 0x39, units: 1.5, systemImage: "capslock"),
                Self.K("a", 0x04), Self.K("s", 0x16), Self.K("d", 0x07), Self.K("f", 0x09),
                Self.K("g", 0x0A), Self.K("h", 0x0B), Self.K("j", 0x0D), Self.K("k", 0x0E),
                Self.K("l", 0x0F),
                Self.K(";", 0x33), Self.K("'", 0x34),
                SlabKey(label: "Enter", usage: 0x28, units: 1.7, systemImage: "return")
            ],
            [
                SlabKey(label: "Shift", usage: 0xE1, units: 1.9, modifier: 0xE1, systemImage: "shift.fill"),
                Self.K("z", 0x1D), Self.K("x", 0x1B), Self.K("c", 0x06), Self.K("v", 0x19),
                Self.K("b", 0x05), Self.K("n", 0x11), Self.K("m", 0x10),
                Self.K(",", 0x36), Self.K(".", 0x37), Self.K("/", 0x38),
                Self.K("`", 0x35),
                SlabKey(label: "Shift", usage: 0xE1, units: 1.9, modifier: 0xE1, systemImage: "shift.fill")
            ],
            [
                SlabKey(label: "Ctrl", usage: 0xE0, units: 1.3, modifier: 0xE0),
                SlabKey(label: "Alt", usage: 0xE2, units: 1.2, modifier: 0xE2),
                SlabKey(label: "Win", usage: 0xE3, units: 1.3, modifier: 0xE3, systemImage: "square.grid.2x2"),
                SlabKey(label: "Space", usage: 0x2C, units: 4.2),
                SlabKey(label: "←", usage: 0x50, units: 1.0, systemImage: "arrow.left"),
                SlabKey(label: "↑", usage: 0x52, units: 1.0, systemImage: "arrow.up"),
                SlabKey(label: "↓", usage: 0x51, units: 1.0, systemImage: "arrow.down"),
                SlabKey(label: "→", usage: 0x4F, units: 1.0, systemImage: "arrow.right"),
                SlabKey(label: "Del", usage: 0x4C, units: 1.1, accent: true)
            ]
        ]
    }

    var body: some View {
        GeometryReader { geo in
            let rows = self.rows
            VStack(spacing: 5) {
                ForEach(Array(rows.enumerated()), id: \.offset) { entry in
                    keyRow(entry.element, width: geo.size.width)
                }
            }
            .padding(.horizontal, 6)
        }
        .frame(height: 202)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.078, green: 0.094, blue: 0.145).opacity(0.97),
                            Color(red: 0.030, green: 0.038, blue: 0.066).opacity(0.97),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [WinTheme.iceDim.opacity(0.36), Color.white.opacity(0.05)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                )
                .shadow(color: .black.opacity(0.55), radius: 18, x: 0, y: 8)
        )
    }

    private func keyRow(_ row: [SlabKey], width: CGFloat) -> some View {
        let spacing: CGFloat = 4
        let totalUnits = row.reduce(CGFloat(0)) { $0 + $1.units }
        let unit = max(18, (width - spacing * CGFloat(row.count - 1)) / totalUnits)
        return HStack(spacing: spacing) {
            ForEach(row) { key in
                keyCap(key)
                    .frame(width: unit * key.units, height: 33)
            }
        }
    }

    private func keyCap(_ key: SlabKey) -> some View {
        let active = isLatched(key)
        return Button {
            haptic.impactOccurred(intensity: 0.5)
            send(key)
        } label: {
            Group {
                if let img = key.systemImage {
                    Image(systemName: img).font(.system(size: 13, weight: .semibold))
                } else {
                    Text(key.label).font(.system(size: 15, weight: .medium))
                }
            }
            .foregroundStyle(active ? Color(red: 0.06, green: 0.10, blue: 0.16) : (key.accent ? WinTheme.danger : Color.white.opacity(0.92)))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(keyFill(active: active, accent: key.accent))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(active ? Color.white.opacity(0.55) : Color.white.opacity(0.10), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(0.35), radius: 1.5, x: 0, y: 1)
        }
        .buttonStyle(.plain)
    }

    private func keyFill(active: Bool, accent: Bool) -> AnyShapeStyle {
        if active { return AnyShapeStyle(WinTheme.iceFill) }
        if accent {
            return AnyShapeStyle(LinearGradient(
                colors: [WinTheme.danger.opacity(0.36), WinTheme.danger.opacity(0.18)],
                startPoint: .top,
                endPoint: .bottom
            ))
        }
        return AnyShapeStyle(LinearGradient(
            colors: [Color(red: 0.20, green: 0.235, blue: 0.32), Color(red: 0.115, green: 0.135, blue: 0.195)],
            startPoint: .top,
            endPoint: .bottom
        ))
    }

    private func isLatched(_ key: SlabKey) -> Bool {
        switch key.modifier {
        case 0xE1: return shiftOn
        case 0xE0: return ctrlOn
        case 0xE2: return altOn
        case 0xE3: return winOn
        default: return false
        }
    }

    private func send(_ key: SlabKey) {
        switch key.modifier {
        case 0xE1: shiftOn.toggle(); return
        case 0xE0: ctrlOn.toggle(); return
        case 0xE2: altOn.toggle(); return
        case 0xE3: winOn.toggle(); return
        default: break
        }

        var held: [UInt8] = []
        if ctrlOn { held.append(0xE0) }
        if altOn { held.append(0xE2) }
        if winOn { held.append(0xE3) }
        if shiftOn { held.append(0xE1) }
        held.forEach { WinIOSBridge.shared.sendKeyHid($0, down: true) }
        WinIOSBridge.shared.sendKeyHid(key.usage, down: true)

        let bridge = WinIOSBridge.shared
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            bridge.sendKeyHid(key.usage, down: false)
            held.forEach { bridge.sendKeyHid($0, down: false) }
        }
        // Shift 是单次修饰；Ctrl/Alt/Win 保持粘滞直到再点一次
        if shiftOn { shiftOn = false }
    }
}

/// 直板机底部悬浮工具条。VM 未启动时也显示（可以先进装机向导再回来）。
struct SlabControlsView: View {
    @ObservedObject var vm: VMViewModel
    @State private var keyboardUp = false
    private let haptic = UIImpactFeedbackGenerator(style: .rigid)

    var body: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)

            if keyboardUp {
                SlabKeyboardView()
                    .padding(.horizontal, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            HStack(spacing: 8) {
                chip("Esc", icon: "escape") { key(0x29) }
                chip("Tab", icon: "arrow.right.to.line") { key(0x2B) }
                chip("Win", icon: "square.grid.2x2") { key(0xE3) }
                chip("Ctrl+Alt+Del", icon: "power") { ctrlAltDel() }
                chip("旋转", icon: "rotate.right") {
                    SceneOrientationController.rotateDeckOrientation()
                }
                chip(keyboardUp ? "收起" : "键盘",
                     icon: keyboardUp ? "keyboard.chevron.compact.down" : "keyboard",
                     prominent: keyboardUp) {
                    withAnimation(.snappy(duration: 0.22)) { keyboardUp.toggle() }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(.ultraThinMaterial, in: Capsule())
            .background(Capsule().fill(Color(red: 0.040, green: 0.052, blue: 0.090).opacity(0.72)))
            .overlay(
                Capsule().strokeBorder(
                    LinearGradient(
                        colors: [WinTheme.iceDim.opacity(0.38), Color.white.opacity(0.06)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.7
                )
            )
            .shadow(color: .black.opacity(0.50), radius: 14, x: 0, y: 6)
            .padding(.bottom, keyboardUp ? 6 : 22)
        }
        .animation(.snappy(duration: 0.22), value: keyboardUp)
    }

    private func chip(_ title: String, icon: String, prominent: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button {
            haptic.impactOccurred(intensity: 0.55)
            action()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                Text(title).font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(prominent ? Color(red: 0.04, green: 0.06, blue: 0.11) : .white.opacity(0.94))
            .padding(.horizontal, 11)
            .padding(.vertical, 8.5)
            .background(
                Capsule().fill(prominent
                               ? AnyShapeStyle(WinTheme.iceFill)
                               : AnyShapeStyle(Color.white.opacity(0.075)))
            )
            .overlay(
                Capsule().strokeBorder(prominent ? Color.white.opacity(0.55) : WinTheme.iceDim.opacity(0.20), lineWidth: 0.6)
            )
            .shadow(color: prominent ? WinTheme.cyan.opacity(0.28) : Color.clear, radius: 8, x: 0, y: 3)
        }
        .buttonStyle(.plain)
    }

    private func key(_ usage: UInt8) {
        let b = WinIOSBridge.shared
        b.sendKeyHid(usage, down: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            b.sendKeyHid(usage, down: false)
        }
    }

    private func ctrlAltDel() {
        let b = WinIOSBridge.shared
        let mods: [UInt8] = [0xE0, 0xE2]
        mods.forEach { b.sendKeyHid($0, down: true) }
        b.sendKeyHid(0x4C, down: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            b.sendKeyHid(0x4C, down: false)
            mods.forEach { b.sendKeyHid($0, down: false) }
        }
    }
}
