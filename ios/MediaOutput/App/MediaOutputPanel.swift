import SwiftUI

/// Receiver control panel for routing other apps' media audio through AutoEQ on iOS 27.
/// Presented by `PlayerView` via `fullScreenCover`, passing the current 10-band EQ gains
/// and bound physical Bluetooth A2DP output UID/name.
@MainActor
struct MediaOutputPanel: View {
    let gains: [Float]
    let outputID: String
    let outputName: String

    @StateObject private var engine: MediaOutputEngine
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase

    init(gains: [Float], outputID: String, outputName: String) {
        self.gains = gains
        self.outputID = outputID
        self.outputName = outputName
        _engine = StateObject(
            wrappedValue: MediaOutputEngine(
                gains: gains,
                outputID: outputID,
                outputName: outputName
            )
        )
    }

    var body: some View {
        NavigationStack {
            ZStack {
                PanelCanvas()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        statusCard
                        controlCard
                        eqSummaryCard
                        guideCard
                        footnoteText
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 24)
                }
            }
            .navigationTitle("系统音频接收")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") {
                        engine.stop()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(PanelTheme.accent)
        .onAppear {
            engine.inspectCurrentRoute()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                engine.inspectCurrentRoute()
            }
        }
        .onDisappear {
            engine.stop()
        }
    }

    // MARK: - Status Card

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            cardHeader(
                title: statusHeadline,
                systemImage: statusSymbol,
                badge: statusBadge,
                badgeColor: statusTint
            )

            Text(statusDetail)
                .font(.callout)
                .foregroundStyle(isFailureState ? PanelTheme.amber : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("实验原型 · 未通过真机与分发验证")
                .font(.caption.weight(.semibold))
                .foregroundStyle(PanelTheme.amber)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
                .overlay(Color.white.opacity(0.12))

            boundSpeakerRow

            if engine.isRunning {
                telemetryGrid
            }
        }
        .padding(16)
        .panelGlassCard()
    }

    private var boundSpeakerRow: some View {
        let speakerLabel = engine.boundOutputName.isEmpty ? "未命名蓝牙音箱" : engine.boundOutputName
        let matched = engine.routeStatus.isValid
        let badgeTint = matched ? PanelTheme.accent : PanelTheme.amber

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    Label(speakerLabel, systemImage: "hifispeaker.2.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(engine.routeStatus.badgeText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(badgeTint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(badgeTint.opacity(0.15), in: Capsule())
                }
            } else {
                HStack(spacing: 8) {
                    Label(speakerLabel, systemImage: "hifispeaker.2.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(engine.routeStatus.badgeText)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(badgeTint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(badgeTint.opacity(0.15), in: Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }

    private var telemetryGrid: some View {
        let rateText: String = {
            let hw = Int(engine.hardwareSampleRate.rounded())
            return hw == 48_000 ? "48 kHz" : "48k → \(hw) Hz"
        }()
        let preampText = String(format: "%.1f dB", engine.eqPlan.preampDB)
        let bufferText = "\(engine.bufferedFrames) / \(MDPLinkReceiver.targetFrames)"
        let idleText = "\(engine.idleSecondsRemaining)s"

        let columns: [GridItem] = dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.flexible()), GridItem(.flexible())]

        return LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
            telemetryCell(title: "链路采样率", value: rateText)
            telemetryCell(title: "前级余量", value: preampText)
            telemetryCell(title: "接收帧数", value: "\(engine.receivedFrames)")
            telemetryCell(title: "进入播放引擎", value: "\(engine.consumedFrames) 帧")
            telemetryCell(title: "接收缓冲", value: bufferText)
            telemetryCell(title: "无音频倒计时", value: idleText)
        }
    }

    private func telemetryCell(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.7)
                .allowsHitTesting(false)
        )
    }

    // MARK: - Controls Card

    private var controlCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            cardHeader(
                title: "实时监听控制",
                systemImage: "waveform.path.ecg",
                badge: engine.isBypassingEQ ? "原声对比" : "AutoEQ 校正",
                badgeColor: engine.isBypassingEQ ? PanelTheme.sky : PanelTheme.accent
            )

            if let error = engine.parameterError {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(PanelTheme.amber)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PanelTheme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if engine.isRunning {
                Button {
                    engine.stop()
                } label: {
                    Label("停止接收并释放会话", systemImage: "stop.circle.fill")
                }
                .buttonStyle(PanelSecondaryButtonStyle(tint: PanelTheme.amber, active: true))
            } else {
                Button {
                    engine.start()
                } label: {
                    Label("开启系统音频接收", systemImage: "play.circle.fill")
                }
                .buttonStyle(PanelPrimaryButtonStyle())
                .disabled(engine.parameterError != nil)
            }

            abComparisonRow

            Text(String(format: "原声与校正共享相同前级余量（%.1f dB），切换后听感音量仍可能不同。", engine.eqPlan.preampDB))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .panelGlassCard()
    }

    private var abComparisonRow: some View {
        let content = Group {
            Button {
                engine.setBypassEQ(false)
            } label: {
                Label("AutoEQ 校正", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(PanelSecondaryButtonStyle(tint: PanelTheme.accent, active: !engine.isBypassingEQ))
            .accessibilityAddTraits(!engine.isBypassingEQ ? .isSelected : [])

            Button {
                engine.setBypassEQ(true)
            } label: {
                Label("原声对比", systemImage: "ear")
            }
            .buttonStyle(PanelSecondaryButtonStyle(tint: PanelTheme.sky, active: engine.isBypassingEQ))
            .accessibilityAddTraits(engine.isBypassingEQ ? .isSelected : [])
        }

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 8) { content }
            } else {
                HStack(spacing: 8) { content }
            }
        }
    }

    // MARK: - 10-Band EQ Snapshot Card

    private var eqSummaryCard: some View {
        let columns: [GridItem] = dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible()), GridItem(.flexible())]
            : [GridItem(.adaptive(minimum: 62), spacing: 8)]

        return VStack(alignment: .leading, spacing: 10) {
            cardHeader(
                title: "已绑定十段均衡",
                systemImage: "chart.bar.xaxis",
                badge: String(format: "Preamp %.1f dB", engine.eqPlan.preampDB),
                badgeColor: PanelTheme.accent
            )

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(SpeakerProbe.bands.indices, id: \.self) { idx in
                    bandBadge(index: idx)
                }
            }
        }
        .padding(16)
        .panelGlassCard()
    }

    private func bandBadge(index: Int) -> some View {
        let hz = SpeakerProbe.bands[index]
        let freqLabel = hz >= 1000 ? "\(Int(hz / 1000)) kHz" : "\(Int(hz)) Hz"
        let gain = engine.eqPlan.gains.indices.contains(index) ? engine.eqPlan.gains[index] : 0
        let gainLabel = String(format: "%+.1f", gain)
        let active = !engine.isBypassingEQ && abs(gain) > 1e-5

        return VStack(spacing: 3) {
            Text(freqLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(gainLabel)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(active ? PanelTheme.accent : .primary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .padding(.horizontal, 6)
        .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(active ? PanelTheme.accent.opacity(0.36) : Color.white.opacity(0.08), lineWidth: 0.7)
                .allowsHitTesting(false)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(freqLabel) \(gainLabel) 分贝")
    }

    // MARK: - Numbered Instructions Card

    private var guideCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            cardHeader(
                title: "使用步骤与说明",
                systemImage: "list.number",
                badge: "实验原型",
                badgeColor: PanelTheme.amber
            )

            numberedRow(1, "先在本页点「开启系统音频接收」，再前往音乐 App 播放音频。")
            numberedRow(2, "下拉打开系统控制中心，在音频输出列表中选择「AutoEQ」。")
            numberedRow(3, "结束收听时，先在控制中心切回蓝牙音箱，再回到本页点「停止接收」。")
            numberedRow(4, "请勿与其他外部音频接收器或系统均衡器叠加；并非所有第三方 App、受保护视频与通话都能支持。")
        }
        .padding(16)
        .panelGlassCard()
    }

    private func numberedRow(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(PanelTheme.inkOnAccent)
                .frame(width: 22, height: 22)
                .background(PanelTheme.accent, in: Circle())
                .accessibilityHidden(true)

            Text(text)
                .font(.callout)
                .foregroundStyle(.primary.opacity(0.92))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footnoteText: some View {
        Text("跨 App 播放需要已获授权并正确签名的「AutoEQ 输出组件」。仅处理系统交给 AutoEQ 的媒体音频，同机蓝牙回送还需真机验证。音频只在本机传输，不保存录音。退出面板或连续 90 秒没有音频进入播放引擎时停止。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
    }

    // MARK: - State Presentation Helpers

    private var isFailureState: Bool {
        if case .failed = engine.state { return true }
        return false
    }

    private var statusHeadline: String {
        switch engine.state {
        case .stopped:
            return "未开启接收"
        case .waitingForSelection:
            return "等待选择 AutoEQ"
        case .connectedNoAudio:
            return "已连接，但暂无音频数据"
        case .receiving(let bypass):
            return bypass ? "正在接收（原声对比）" : "正在接收（AutoEQ 校正）"
        case .failed:
            return "已停止"
        }
    }

    private var statusBadge: String {
        switch engine.state {
        case .stopped:
            return "已停止"
        case .waitingForSelection:
            return "待选输出"
        case .connectedNoAudio:
            return "无数据"
        case .receiving(let bypass):
            return bypass ? "原声流" : "校正生效"
        case .failed:
            return "失败"
        }
    }

    private var statusSymbol: String {
        switch engine.state {
        case .stopped:
            return "pause.circle"
        case .waitingForSelection:
            return "dot.radiowaves.left.and.right"
        case .connectedNoAudio:
            return "link"
        case .receiving(let bypass):
            return bypass ? "waveform" : "checkmark.seal.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        }
    }

    private var statusTint: Color {
        switch engine.state {
        case .stopped:
            return .secondary
        case .waitingForSelection:
            return PanelTheme.sky
        case .connectedNoAudio:
            return PanelTheme.amber
        case .receiving(let bypass):
            return bypass ? PanelTheme.sky : PanelTheme.accent
        case .failed:
            return PanelTheme.amber
        }
    }

    private var statusDetail: String {
        switch engine.state {
        case .stopped:
            return "点击下方「开启系统音频接收」后，再在控制中心将播放输出切换为 AutoEQ。均衡尚未生效。"
        case .waitingForSelection:
            return "本地安全通道已就绪并锁定当前蓝牙音箱。尚未检测到控制中心选中 AutoEQ，均衡尚未生效。"
        case .connectedNoAudio:
            return "扩展已连接，尚无持续进入播放引擎的音频。请确认音乐 App 正在播放，并查看缓冲与帧数。"
        case .receiving(let bypass):
            return bypass
                ? "音频已进入播放引擎，当前旁路 EQ，保留相同的前级余量。"
                : "音频已进入十段 EQ 和前级处理。请确认目标音箱有声，切换旁路试听差异。"
        case .failed(let message):
            return message
        }
    }

    private func cardHeader(
        title: String,
        systemImage: String,
        badge: String,
        badgeColor: Color
    ) -> some View {
        let titleView = HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(badgeColor)
                .frame(width: 28, height: 28)
                .background(badgeColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
        }

        let badgeView = Text(badge)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(badgeColor)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(badgeColor.opacity(0.14), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(badgeColor.opacity(0.30), lineWidth: 0.7)
                    .allowsHitTesting(false)
            )
            .fixedSize(horizontal: true, vertical: false)

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                titleView
                Spacer(minLength: 6)
                badgeView
            }
            VStack(alignment: .leading, spacing: 6) {
                titleView
                badgeView
            }
        }
    }
}

// MARK: - Self-Contained AutoEQ Navy & Mint Styling (Standard SwiftUI Only)

private enum PanelTheme {
    static let canvasTop = Color(red: 0.055, green: 0.125, blue: 0.240)
    static let canvasMid = Color(red: 0.036, green: 0.082, blue: 0.168)
    static let canvasBottom = Color(red: 0.026, green: 0.058, blue: 0.125)
    static let accent = Color(red: 0.24, green: 0.92, blue: 0.78)
    static let amber = Color(red: 1.00, green: 0.65, blue: 0.22)
    static let sky = Color(red: 0.30, green: 0.80, blue: 1.00)
    static let inkOnAccent = Color(red: 0.015, green: 0.055, blue: 0.095)
    static let cardTint = Color(red: 0.070, green: 0.145, blue: 0.265).opacity(0.50)
}

private struct PanelCanvas: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [PanelTheme.canvasTop, PanelTheme.canvasMid, PanelTheme.canvasBottom],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [PanelTheme.accent.opacity(0.13), .clear],
                center: UnitPoint(x: 0.14, y: 0.08),
                startRadius: 12,
                endRadius: 300
            )
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

private struct PanelGlassCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        content
            .background(.ultraThinMaterial, in: shape)
            .background(PanelTheme.cardTint, in: shape)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.22), .white.opacity(0.06), .white.opacity(0.02)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.85
                )
                .allowsHitTesting(false)
            )
    }
}

private extension View {
    func panelGlassCard() -> some View {
        modifier(PanelGlassCardModifier())
    }
}

private struct PanelPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(isEnabled ? PanelTheme.inkOnAccent : Color.secondary)
            .padding(.vertical, 12)
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(
                LinearGradient(
                    colors: isEnabled
                        ? [PanelTheme.accent, Color(red: 0.16, green: 0.78, blue: 0.70)]
                        : [Color.white.opacity(0.10), Color.white.opacity(0.08)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(.white.opacity(isEnabled ? 0.36 : 0.08), lineWidth: 0.8)
                    .allowsHitTesting(false)
            )
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.78 : 1.0)
    }
}

private struct PanelSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    let tint: Color
    let active: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(active ? .semibold : .medium))
            .multilineTextAlignment(.center)
            .foregroundStyle(isEnabled ? (active ? tint : Color.primary) : Color.secondary.opacity(0.6))
            .padding(.vertical, 10)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(active ? tint.opacity(0.20) : Color.white.opacity(0.08), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(active ? tint.opacity(0.65) : .white.opacity(0.16), lineWidth: 0.9)
                    .allowsHitTesting(false)
            )
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.72 : 1.0)
    }
}
