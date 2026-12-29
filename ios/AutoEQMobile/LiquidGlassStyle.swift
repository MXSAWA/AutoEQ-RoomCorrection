import SwiftUI

/// iOS 26/27 Liquid Glass Pro-Audio 设计系统。
/// 深邃蓝曜石底色 + 原生 Liquid Glass 折射材质（iOS 26+）+ 高对比声学青绿 / 暖琥珀指示。
enum StudioTheme {
    static let canvasTop = Color(red: 0.055, green: 0.125, blue: 0.240)
    static let canvasMid = Color(red: 0.036, green: 0.082, blue: 0.168)
    static let canvasBottom = Color(red: 0.026, green: 0.058, blue: 0.125)
    static let accent = Color(red: 0.24, green: 0.92, blue: 0.78)
    static let amber = Color(red: 1.00, green: 0.65, blue: 0.22)
    static let sky = Color(red: 0.30, green: 0.80, blue: 1.00)
    static let inkOnAccent = Color(red: 0.015, green: 0.055, blue: 0.095)
    static let glassTint = Color(red: 0.070, green: 0.145, blue: 0.265).opacity(0.42)
    static let plotWell = Color(red: 0.022, green: 0.052, blue: 0.110).opacity(0.86)
}

/// 具备光学环境微光的深邃声学画布，为 Liquid Glass 材质提供柔和通透的折射层次。
struct StudioCanvas: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [StudioTheme.canvasTop, StudioTheme.canvasMid, StudioTheme.canvasBottom],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [StudioTheme.accent.opacity(0.13), .clear],
                center: UnitPoint(x: 0.12, y: 0.06),
                startRadius: 12,
                endRadius: 310
            )
            RadialGradient(
                colors: [Color(red: 0.15, green: 0.36, blue: 0.72).opacity(0.18), .clear],
                center: UnitPoint(x: 0.88, y: 0.82),
                startRadius: 18,
                endRadius: 340
            )
        }
        .ignoresSafeArea()
    }
}

/// iOS 26+ 原生 Liquid Glass 卡片表面（iOS 17–25 自动优雅回退为高光磨砂玻璃）。
private struct StudioGlassCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color
    let interactive: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            content
                .glassEffect(
                    interactive ? .regular.tint(tint).interactive() : .regular.tint(tint),
                    in: shape
                )
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.24), .white.opacity(0.06), .white.opacity(0.02)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
                )
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .background(tint, in: shape)
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.22), .white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.9
                    )
                )
        }
    }
}

/// 胶囊形态 Liquid Glass 控件（用于底部悬浮导航条、音源选择胶囊、顶部设备胶囊）。
private struct StudioGlassPillModifier: ViewModifier {
    let active: Bool
    let tint: Color

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .glassEffect(
                    active
                        ? .regular.tint(tint.opacity(0.32)).interactive()
                        : .regular.tint(StudioTheme.glassTint).interactive(),
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(
                        active ? tint.opacity(0.58) : .white.opacity(0.14),
                        lineWidth: 0.8
                    )
                )
        } else {
            content
                .background(active ? tint.opacity(0.18) : Color.white.opacity(0.07), in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        active ? tint.opacity(0.65) : .white.opacity(0.14),
                        lineWidth: 0.9
                    )
                )
        }
    }
}

extension View {
    func studioGlassCard(cornerRadius: CGFloat = 22,
                         tint: Color = StudioTheme.glassTint,
                         interactive: Bool = false) -> some View {
        modifier(StudioGlassCardModifier(cornerRadius: cornerRadius, tint: tint, interactive: interactive))
    }

    func studioGlassPill(active: Bool = false, tint: Color = StudioTheme.accent) -> some View {
        modifier(StudioGlassPillModifier(active: active, tint: tint))
    }
}

/// 精密声学主操作按钮（高对比青绿玻璃胶囊 + 触感按压缩放）。
struct StudioPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var fullWidth = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(isEnabled ? StudioTheme.inkOnAccent : Color.secondary)
            .padding(.vertical, 12)
            .padding(.horizontal, 18)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 46)
            .background(
                LinearGradient(
                    colors: isEnabled
                        ? [StudioTheme.accent, Color(red: 0.16, green: 0.78, blue: 0.70)]
                        : [Color.white.opacity(0.10), Color.white.opacity(0.08)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(.white.opacity(isEnabled ? 0.38 : 0.08), lineWidth: 0.8)
            )
            .shadow(color: isEnabled ? StudioTheme.accent.opacity(0.24) : .clear, radius: 12, y: 4)
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

/// 液态玻璃次级按钮（取代粗糙的默认灰框 bordered 按钮）。
struct StudioGlassButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var tint: Color = StudioTheme.accent
    var active: Bool = false
    var fullWidth: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(active ? .semibold : .medium))
            .multilineTextAlignment(.center)
            .foregroundStyle(isEnabled ? (active ? tint : Color.primary) : Color.secondary.opacity(0.6))
            .padding(.vertical, 10)
            .padding(.horizontal, 14)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 40)
            .studioGlassPill(active: active, tint: tint)
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .opacity(configuration.isPressed ? 0.82 : 1.0)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

/// iOS 26/27 液态玻璃胶囊分段选择器（大字号自动换行，替代平庸系统灰框分段条）。
struct StudioSegmentedControl<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> String
    var tint: Color = StudioTheme.accent
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 6) {
                    ForEach(options) { item in
                        pillButton(for: item)
                    }
                }
            } else {
                HStack(spacing: 6) {
                    ForEach(options) { item in
                        pillButton(for: item)
                    }
                }
            }
        }
        .padding(4)
        .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.10), lineWidth: 0.8)
        )
    }

    private func pillButton(for item: Option) -> some View {
        let selected = selection == item
        return Button {
            selection = item
        } label: {
            Text(label(item))
                .font(.caption.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? StudioTheme.inkOnAccent : Color.white.opacity(0.82))
                .multilineTextAlignment(.center)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .minimumScaleFactor(0.82)
                .padding(.vertical, 8)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(
                    Group {
                        if selected {
                            LinearGradient(
                                colors: [tint, tint.opacity(0.78)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        } else {
                            Color.clear
                        }
                    },
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(selected ? .white.opacity(0.32) : .clear, lineWidth: 0.7)
                )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 专业声学卡片标题栏：发光玻璃图标 + 标题 + 等宽遥测角标。
struct StudioCardHeader: View {
    let title: String
    let systemImage: String
    var telemetry: String? = nil
    var telemetryColor: Color = StudioTheme.accent

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                iconAndTitle
                Spacer(minLength: 8)
                if let telemetry, !telemetry.isEmpty {
                    telemetryBadge(telemetry)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                iconAndTitle
                if let telemetry, !telemetry.isEmpty {
                    telemetryBadge(telemetry)
                }
            }
        }
    }

    private var iconAndTitle: some View {
        HStack(spacing: 9) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(StudioTheme.accent)
                .frame(width: 28, height: 28)
                .background(StudioTheme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(StudioTheme.accent.opacity(0.32), lineWidth: 0.7)
                )
                .accessibilityHidden(true)
            Text(title).font(.headline)
        }
    }

    private func telemetryBadge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(telemetryColor)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(telemetryColor.opacity(0.13), in: Capsule())
            .overlay(Capsule().strokeBorder(telemetryColor.opacity(0.28), lineWidth: 0.7))
            .fixedSize(horizontal: true, vertical: false)
    }
}
