import SwiftUI

/// AutoEQ 深海军蓝声学工作台样式系统（对齐桌面端深色主题，保留原生 TabView 与 iOS 17 支持）。
enum StudioTheme {
    // Desktop dark palette alignment:
    // window #0b1727, panel #122339, field #0e1b2d, button #172c43,
    // border #365575, divider #29425d, active #194768, active_border #427fa3,
    // accent #6ee9f3, primary_fill #79f4db -> #4ed5fa, plot bg #091625
    static let canvasTop = Color(red: 0.043, green: 0.090, blue: 0.153)
    static let canvasMid = Color(red: 0.039, green: 0.082, blue: 0.141)
    static let canvasBottom = Color(red: 0.035, green: 0.075, blue: 0.129)

    static let panel = Color(red: 0.071, green: 0.137, blue: 0.224)
    static let field = Color(red: 0.055, green: 0.106, blue: 0.176)
    static let button = Color(red: 0.090, green: 0.173, blue: 0.263)
    static let border = Color(red: 0.212, green: 0.333, blue: 0.459)
    static let divider = Color(red: 0.161, green: 0.259, blue: 0.365)
    static let activeFill = Color(red: 0.098, green: 0.278, blue: 0.408)
    static let activeBorder = Color(red: 0.259, green: 0.498, blue: 0.639)
    static let muted = Color(red: 0.682, green: 0.749, blue: 0.827)

    static let accent = Color(red: 0.431, green: 0.914, blue: 0.953)
    static let primaryStart = Color(red: 0.475, green: 0.957, blue: 0.859)
    static let primaryEnd = Color(red: 0.306, green: 0.835, blue: 0.980)
    static let amber = Color(red: 1.00, green: 0.65, blue: 0.22)
    static let sky = Color(red: 0.529, green: 0.718, blue: 1.00)
    static let inkOnAccent = Color(red: 0.031, green: 0.122, blue: 0.204)
    static let glassTint = panel
    static let plotWell = Color(red: 0.035, green: 0.086, blue: 0.145)
}

/// 深海军蓝画布，克制渐变以保持与桌面工作台一致的清晰对比。
struct StudioCanvas: View {
    var body: some View {
        LinearGradient(
            colors: [StudioTheme.canvasTop, StudioTheme.canvasMid, StudioTheme.canvasBottom],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

/// 细蓝描边紧凑面板卡片（无厚重磨砂层，描边不拦截触控）。
private struct StudioGlassCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(tint, in: shape)
            .overlay(
                shape.strokeBorder(StudioTheme.divider, lineWidth: 1)
                    .allowsHitTesting(false)
            )
    }
}

/// 紧凑次级控件表面（全区域命中热区，细蓝描边，描边不拦截触控）。
private struct StudioGlassPillModifier: ViewModifier {
    let active: Bool
    let tint: Color

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        content
            .background(active ? StudioTheme.activeFill : StudioTheme.button, in: shape)
            .overlay(
                shape
                    .strokeBorder(
                        active ? tint.opacity(0.75) : StudioTheme.border,
                        lineWidth: 1
                    )
                    .allowsHitTesting(false)
            )
            .contentShape(shape)
    }
}

extension View {
    func studioGlassCard(cornerRadius: CGFloat = 12,
                         tint: Color = StudioTheme.glassTint) -> some View {
        modifier(StudioGlassCardModifier(cornerRadius: cornerRadius, tint: tint))
    }

    func studioGlassPill(active: Bool = false, tint: Color = StudioTheme.accent) -> some View {
        modifier(StudioGlassPillModifier(active: active, tint: tint))
    }
}

/// 青色首要操作按钮（44 pt 最小热区，大字号可换行，无遮挡）。
struct StudioPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var fullWidth = true

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        configuration.label
            .font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(isEnabled ? StudioTheme.inkOnAccent : StudioTheme.muted.opacity(0.55))
            .padding(.vertical, 10)
            .padding(.horizontal, 14)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 44)
            .background(
                LinearGradient(
                    colors: isEnabled
                        ? [StudioTheme.primaryStart, StudioTheme.primaryEnd]
                        : [StudioTheme.panel, StudioTheme.panel],
                    startPoint: .leading,
                    endPoint: .trailing
                ),
                in: shape
            )
            .overlay(
                shape
                    .strokeBorder(isEnabled ? StudioTheme.accent : StudioTheme.divider, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.78 : 1.0)
    }
}

/// 细蓝描边次级操作按钮（44 pt 热区，大字号可换行，全区域命中）。
struct StudioGlassButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var tint: Color = StudioTheme.accent
    var active: Bool = false
    var fullWidth: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(active ? .semibold : .medium))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(isEnabled ? (active ? tint : Color.primary) : StudioTheme.muted.opacity(0.55))
            .padding(.vertical, 9)
            .padding(.horizontal, 12)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 44)
            .studioGlassPill(active: active, tint: tint)
            .opacity(configuration.isPressed ? 0.74 : 1.0)
    }
}

/// 轻量无冲突即时触控按钮样式。
struct StudioInstantTapButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.74 : 1.0)
    }
}

/// 紧凑分段选择器（44 pt 热区，大字号自动纵向排列且允许换行）。
struct StudioSegmentedControl<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> String
    var tint: Color = StudioTheme.accent
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let trackShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 4) {
                    ForEach(options) { item in
                        pillButton(for: item)
                    }
                }
            } else {
                HStack(spacing: 4) {
                    ForEach(options) { item in
                        pillButton(for: item)
                    }
                }
            }
        }
        .padding(3)
        .background(StudioTheme.field, in: trackShape)
        .overlay(
            trackShape
                .strokeBorder(StudioTheme.divider, lineWidth: 1)
                .allowsHitTesting(false)
        )
    }

    private func pillButton(for item: Option) -> some View {
        let selected = selection == item
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button {
            selection = item
        } label: {
            Text(label(item))
                .font(.caption.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? tint : StudioTheme.muted)
                .multilineTextAlignment(.center)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .minimumScaleFactor(0.82)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 8)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(selected ? StudioTheme.activeFill : Color.white.opacity(0.001), in: shape)
                .overlay(
                    shape
                        .strokeBorder(selected ? StudioTheme.activeBorder : .clear, lineWidth: 1)
                        .allowsHitTesting(false)
                )
                .contentShape(shape)
        }
        .buttonStyle(StudioInstantTapButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 紧凑卡片标题栏：小图标 + 清晰标题 + 等宽数值标签。
struct StudioCardHeader: View {
    let title: String
    let systemImage: String
    var telemetry: String? = nil
    var telemetryColor: Color = StudioTheme.accent

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                iconAndTitle
                Spacer(minLength: 6)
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
        HStack(spacing: 7) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(StudioTheme.accent)
                .frame(width: 24, height: 24)
                .background(StudioTheme.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(StudioTheme.border, lineWidth: 0.8)
                        .allowsHitTesting(false)
                )
                .accessibilityHidden(true)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func telemetryBadge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(telemetryColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(StudioTheme.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(telemetryColor.opacity(0.45), lineWidth: 0.8)
                    .allowsHitTesting(false)
            )
            .fixedSize(horizontal: true, vertical: false)
    }
}
