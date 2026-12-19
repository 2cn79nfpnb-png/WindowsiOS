// SPDX-License-Identifier: GPL-2.0-or-later
//
// Theme.swift
// 「Obsidian Sapphire」统一视觉主题：深空曜石底 + 冰蓝极光 + 毛玻璃卡片。

import SwiftUI

enum WinTheme {
    // 底色
    static let ink = Color(red: 0.014, green: 0.018, blue: 0.034)
    static let inkMid = Color(red: 0.028, green: 0.036, blue: 0.062)
    static let surface = Color(red: 0.052, green: 0.066, blue: 0.110)
    static let surfaceHi = Color(red: 0.086, green: 0.108, blue: 0.172)

    // 线条与文字
    static let ice = Color(red: 0.90, green: 0.94, blue: 1.0)
    static let iceDim = Color(red: 0.66, green: 0.77, blue: 0.97)

    // 强调色
    static let blue = Color(red: 0.34, green: 0.60, blue: 1.0)
    static let cyan = Color(red: 0.30, green: 0.84, blue: 0.98)
    static let violet = Color(red: 0.62, green: 0.52, blue: 1.0)
    static let ok = Color(red: 0.34, green: 0.88, blue: 0.62)
    static let warn = Color(red: 1.0, green: 0.68, blue: 0.30)
    static let danger = Color(red: 1.0, green: 0.42, blue: 0.46)

    // 渐变
    static let aurora = LinearGradient(colors: [blue, cyan], startPoint: .topLeading, endPoint: .bottomTrailing)
    static let iceFill = LinearGradient(
        colors: [Color(red: 0.96, green: 0.98, blue: 1.0), Color(red: 0.80, green: 0.88, blue: 1.0)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
    static let cardFill = LinearGradient(
        colors: [surface.opacity(0.94), inkMid.opacity(0.90)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

enum WinStepState {
    case waiting
    case active
    case done
}

/// 全屏曜石极光底：深空渐变 + 三团柔光。
struct WinBackdrop: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [WinTheme.inkMid, WinTheme.ink, Color(red: 0.020, green: 0.028, blue: 0.052)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            GeometryReader { geo in
                ZStack {
                    Circle()
                        .fill(RadialGradient(colors: [WinTheme.blue.opacity(0.32), Color.clear], center: .center, startRadius: 0, endRadius: geo.size.width * 0.42))
                        .frame(width: geo.size.width * 0.84, height: geo.size.width * 0.84)
                        .position(x: geo.size.width * 0.12, y: geo.size.height * 0.04)
                    Circle()
                        .fill(RadialGradient(colors: [WinTheme.cyan.opacity(0.18), Color.clear], center: .center, startRadius: 0, endRadius: geo.size.width * 0.38))
                        .frame(width: geo.size.width * 0.76, height: geo.size.width * 0.76)
                        .position(x: geo.size.width * 0.94, y: geo.size.height * 0.90)
                    Circle()
                        .fill(RadialGradient(colors: [WinTheme.violet.opacity(0.16), Color.clear], center: .center, startRadius: 0, endRadius: geo.size.width * 0.30))
                        .frame(width: geo.size.width * 0.60, height: geo.size.width * 0.60)
                        .position(x: geo.size.width * 0.56, y: geo.size.height * 0.50)
                }
            }
        }
        .ignoresSafeArea()
    }
}

struct GlassCardModifier: ViewModifier {
    var corner: CGFloat = 20
    var tint: Color = WinTheme.blue

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .fill(WinTheme.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [tint.opacity(0.55), Color.white.opacity(0.07), Color.black.opacity(0.40)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
            )
            .shadow(color: Color.black.opacity(0.42), radius: 16, x: 0, y: 8)
    }
}

extension View {
    func glassCard(corner: CGFloat = 20, tint: Color = WinTheme.blue) -> some View {
        modifier(GlassCardModifier(corner: corner, tint: tint))
    }
}

/// 小号状态胶囊。
struct WinStatusPill: View {
    var text: String
    var tint: Color
    var filled: Bool = false

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .tracking(0.5)
            .lineLimit(1)
            .foregroundStyle(filled ? Color(red: 0.03, green: 0.05, blue: 0.09) : tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(Capsule().fill(filled ? tint : tint.opacity(0.14)))
            .overlay(Capsule().strokeBorder(tint.opacity(filled ? 0.0 : 0.36), lineWidth: 0.6))
    }
}

/// 渐变进度条。
struct WinProgressBar: View {
    var value: Double
    var tint: Color = WinTheme.cyan

    var body: some View {
        GeometryReader { geo in
            let v = max(0, min(1, value))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.08))
                Capsule()
                    .fill(LinearGradient(colors: [WinTheme.blue, tint], startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(6, geo.size.width * v))
                    .shadow(color: tint.opacity(0.6), radius: 5)
            }
        }
        .frame(height: 5)
    }
}

/// 主题按钮：primary 冰蓝填充 / secondary 玻璃 / ghost 弱化 / danger 警示。
struct WinActionButton: View {
    enum Kind {
        case primary
        case secondary
        case ghost
        case danger
    }

    var title: String
    var icon: String? = nil
    var kind: Kind = .secondary
    var action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon).font(.system(size: 11.5, weight: .semibold))
                }
                if !title.isEmpty {
                    Text(title).font(.system(size: 12.5, weight: .semibold))
                }
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous).fill(background)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(stroke, lineWidth: 0.7)
            )
            .shadow(color: shadow, radius: 8, x: 0, y: 3)
            .opacity(isEnabled ? 1.0 : 0.42)
        }
        .buttonStyle(.plain)
    }

    private var foreground: Color {
        switch kind {
        case .primary: return Color(red: 0.03, green: 0.05, blue: 0.10)
        case .secondary: return WinTheme.ice
        case .ghost: return WinTheme.iceDim
        case .danger: return WinTheme.danger
        }
    }

    private var background: AnyShapeStyle {
        switch kind {
        case .primary: return AnyShapeStyle(WinTheme.iceFill)
        case .secondary: return AnyShapeStyle(Color.white.opacity(0.09))
        case .ghost: return AnyShapeStyle(Color.white.opacity(0.045))
        case .danger: return AnyShapeStyle(WinTheme.danger.opacity(0.14))
        }
    }

    private var stroke: Color {
        switch kind {
        case .primary: return Color.white.opacity(0.55)
        case .secondary: return WinTheme.iceDim.opacity(0.28)
        case .ghost: return Color.white.opacity(0.10)
        case .danger: return WinTheme.danger.opacity(0.38)
        }
    }

    private var shadow: Color {
        switch kind {
        case .primary: return WinTheme.cyan.opacity(0.28)
        default: return Color.black.opacity(0.20)
        }
    }
}

/// 圆形图标按钮。
struct WinIconButton: View {
    var icon: String
    var tint: Color = WinTheme.ice
    var help: String = ""
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Color.white.opacity(0.07)))
                .overlay(Circle().strokeBorder(tint.opacity(0.28), lineWidth: 0.6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(help)
    }
}