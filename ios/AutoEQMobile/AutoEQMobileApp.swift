import SwiftUI
import AVFoundation

@main
struct AutoEQMobileApp: App {
    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG && targetEnvironment(simulator)
                if ProcessInfo.processInfo.arguments.contains("--preview-player") {
                    BluetoothStudioRoot(initialTab: .tune)
                } else if ProcessInfo.processInfo.arguments.contains("--preview-report") {
                    NavigationStack { PreviewReportView() }
                } else if ProcessInfo.processInfo.arguments.contains("--preview-large") {
                    BluetoothStudioRoot(initialTab: .tune).environment(\.dynamicTypeSize, .accessibility1)
                } else if ProcessInfo.processInfo.arguments.contains("--preview-apply") {
                    BluetoothStudioRoot(initialTab: .report)
                } else if ProcessInfo.processInfo.arguments.contains("--preview-listen") {
                    BluetoothStudioRoot(initialTab: .listen)
                } else if ProcessInfo.processInfo.arguments.contains("--preview-export") {
                    NavigationStack { PreviewExportView() }
                } else if ProcessInfo.processInfo.arguments.contains("--preview-receiver") {
                    NavigationStack { PreviewExportView(initialTarget: .audiomaxxer) }
                } else if ProcessInfo.processInfo.arguments.contains("--preview-import") {
                    PreviewImportView()
                } else if ProcessInfo.processInfo.arguments.contains("--preview-history") {
                    NavigationStack { PreviewHistoryView() }
                } else {
                    BluetoothStudioRoot(initialTab: .measure)
                }
                #else
                BluetoothStudioRoot(initialTab: .measure)
                #endif
            }
            .preferredColorScheme(.dark)
            .tint(StudioTheme.accent)
        }
    }
}

/// 移动端主入口：以蓝牙音箱独立声学工作台为核心，桌面端扫码伴侣收纳于右上角工具栏。
private struct BluetoothStudioRoot: View {
    let initialTab: PlayerView.Tab
    @State private var showCompanion = false

    var body: some View {
        PlayerView(initialTab: initialTab, onOpenCompanion: { showCompanion = true })
            .sheet(isPresented: $showCompanion) {
                NavigationStack {
                    DesktopCompanionSheet()
                }
                .preferredColorScheme(.dark)
                .tint(StudioTheme.accent)
            }
    }
}

/// 桌面端伴侣工作台（由顶部工具栏二维码图标按需呼出）。
private struct DesktopCompanionSheet: View {
    @StateObject private var session = Session()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var scanning = false
    @State private var showResults = false
    @State private var confirmation: String?
    private let sweeps = ["main", "level", "left", "right", "verify"]
    private let labels = ["main": "测主听位", "level": "检查电平", "left": "补测左侧", "right": "补测右侧",
                          "cancel": "取消测量", "tune": "一键调音", "a": "A 原声", "b": "B 校正",
                          "stop": "停止", "apply": "申请应用到电脑", "verify": "主听位复测"]

    var body: some View {
        ZStack {
            StudioCanvas()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !session.message.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(session.message)
                                .font(.callout)
                                .foregroundStyle(StudioTheme.amber)
                            AdaptiveActionRow(spacing: 8) {
                                if session.phase == .idle && session.lastRetryQR != nil {
                                    Button {
                                        session.retryLastPair()
                                    } label: {
                                        Label("重试当前连接", systemImage: "arrow.clockwise")
                                    }
                                    .buttonStyle(StudioPrimaryButtonStyle())
                                }
                                PermissionShortcut(networkIssue: session.networkIssue)
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(StudioTheme.amber.opacity(0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(StudioTheme.amber.opacity(0.30), lineWidth: 0.8)
                        )
                    }

                    switch session.phase {
                    case .idle: companionIntro
                    case .pairing:
                        HStack(spacing: 10) {
                            ProgressView().tint(StudioTheme.accent)
                            Text("正在核对电脑证书与局域网通道…").font(.subheadline)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .studioGlassCard()
                    case .paired, .starting, .listening:
                        if !session.approved { pairing }
                        if session.phase == .listening { meter }
                        if session.approved { workspace }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .navigationTitle("连接电脑测量")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("关闭") {
                    if session.phase != .idle { session.disconnect() }
                    dismiss()
                }
            }
            if session.phase != .idle {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("断开") { session.disconnect(); showResults = false }
                }
            }
        }
        .sheet(isPresented: $scanning) {
            ZStack(alignment: .bottom) {
                QRScanner { code in
                    scanning = false
                    showResults = false
                    session.pair(code)
                } onError: { error in
                    scanning = false
                    session.message = error
                }
                Button("取消扫码") { scanning = false }
                    .buttonStyle(StudioPrimaryButtonStyle(fullWidth: false))
                    .padding()
            }
        }
        .alert(confirmation == "apply" ? "申请应用到电脑？" : "准备播放测试音？",
               isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { action in
            Button(action == "apply" ? "申请应用" : "3 秒后开始") { session.perform(action) }
            Button("取消", role: .cancel) {}
        } message: { action in
            Text(action == "apply" ? "请在配对电脑上确认。断开手机不会关闭已应用的系统 EQ。" :
                    (action == "main" && session.points > 0 ? "重测成功会替换已有测点。" : "") +
                    (action == "verify" ? "请将 iPhone 放回主听位。" : "") +
                    "电脑将外放测试音，请先降低音量，保持手机静止。")
        }
        .onChange(of: phase) { _, value in
            if value == .background {
                scanning = false
                confirmation = nil
                if session.phase != .idle { session.disconnect("已停止录音，请重新配对。", cause: "background") }
            }
        }
        .onDisappear {
            if session.phase != .idle { session.disconnect() }
        }
    }

    @ViewBuilder private var companionIntro: some View {
        VStack(alignment: .leading, spacing: 14) {
            StudioCardHeader(
                title: "局域网测量电脑音箱",
                systemImage: "desktopcomputer",
                telemetry: "TLS 证书钉扎"
            )
            Text("将电脑与 iPhone 接入同一可信局域网，在 Windows AutoEQ 1.20+ 中点「连接手机」，扫描页面上的临时二维码即可将 iPhone 用作无线测量麦克风与遥控端。")
                .font(.callout)
                .foregroundStyle(.secondary)
            Button { scanning = true } label: {
                Label("扫描电脑二维码", systemImage: "qrcode.viewfinder")
            }
            .buttonStyle(StudioPrimaryButtonStyle())
        }
        .padding(16)
        .studioGlassCard()

        Text("提示：Windows 防火墙默认拦截未放行的局域网入站连接（尤其在公用 Wi-Fi 下）。请先在 Windows AutoEQ「连接手机」窗口点「临时放行手机」，或在可信家庭专用网络中为 AutoEQ.exe 开启入站放行。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }

    private var pairing: some View {
        VStack(alignment: .leading, spacing: 12) {
            StudioCardHeader(title: session.status?.output ?? "核对两端配对码", systemImage: "lock.shield")
            Text(session.number)
                .font(.largeTitle.monospacedDigit().bold())
                .tracking(5)
                .foregroundStyle(StudioTheme.accent)
            if session.phase == .paired {
                Text("仅在配对码一致时启用。测量期间，单声道录音将经局域网加密传至这台电脑。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("启用 iPhone 麦克风") { session.enable() }
                    .buttonStyle(StudioPrimaryButtonStyle())
            } else if session.phase == .starting {
                ProgressView("正在检查输入…").tint(StudioTheme.accent)
            } else {
                Text("请在电脑上点「允许测量与遥控」。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .studioGlassCard()
    }

    private var meter: some View {
        VStack(alignment: .leading, spacing: 8) {
            StudioCardHeader(
                title: "内置麦克风电平",
                systemImage: "mic.fill",
                telemetry: String(format: "%.1f kHz", Double(session.rate) / 1000)
            )
            Text(String(format: "%.1f dBFS", session.peak))
                .font(.title.monospacedDigit().bold())
            ProgressView(value: max(0, min(60, session.peak + 60)), total: 60)
                .tint(session.peak > -3 ? StudioTheme.amber : StudioTheme.accent)
        }
        .padding(16)
        .studioGlassCard()
    }

    @ViewBuilder private var workspace: some View {
        let live = session.status
        VStack(alignment: .leading, spacing: 12) {
            if session.countdown > 0 {
                Text("请放稳手机　\(session.countdown)")
                    .font(.title.bold())
                    .foregroundStyle(StudioTheme.accent)
                Button("取消倒计时") { session.cancelCountdown() }
                    .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.amber))
            } else if live?.measuring == true {
                Text([live?.point, live?.channel].compactMap { $0 }.joined(separator: " · "))
                    .font(.headline)
                diagram
                ProgressView(value: Double(live?.progress ?? 0), total: 100)
                    .tint(StudioTheme.accent)
                command("cancel")
            } else {
                Picker("工作台", selection: $showResults) {
                    Text("测量").tag(false)
                    Text("方案与复测").tag(true)
                }
                .pickerStyle(.segmented)

                if showResults {
                    if let curve = live?.curve { FrequencyChart(curve: curve) }
                    else { Text("完成主听位测量后可查看频响。").font(.caption).foregroundStyle(.secondary) }
                    command("tune")
                    AdaptiveActionRow(spacing: 8) { command("a"); command("b"); command("stop") }
                    command("apply")
                    command("verify")
                } else {
                    diagram
                    if session.points == 0 {
                        Text("将 iPhone 固定在耳朵高度，保持麦克风无遮挡。首次扫频自动检查电平。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button("查看频响并调音") { showResults = true }
                            .buttonStyle(StudioPrimaryButtonStyle())
                        if session.points < 3 {
                            Text(session.points == 1 ? "可选补测。面向音箱向左平移 15–20 cm。" : "从左侧回到中心，再向右平移 15–20 cm。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            command(session.points == 1 ? "left" : "right")
                        }
                    }
                    AdaptiveActionRow(spacing: 8) { command("main"); command("level") }
                    if let level = live?.level, !level.isEmpty {
                        Text(level).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let statusText = live?.status, !statusText.isEmpty {
                Text(statusText).font(.callout).foregroundStyle(.secondary)
            }
            if let outputText = live?.output, !outputText.isEmpty {
                Text(outputText).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .studioGlassCard()
    }

    private var diagram: some View {
        PositionView(point: session.position,
                     channel: session.status?.channel ?? "",
                     completed: session.points,
                     mode: .stereoChannels)
    }

    private func command(_ key: String) -> some View {
        Button {
            if sweeps.contains(key) || key == "apply" { confirmation = key }
            else { session.perform(key) }
        } label: {
            Text(key == "main" && session.points > 0 ? "重测主听位" : labels[key] ?? key)
        }
        .buttonStyle(StudioGlassButtonStyle())
        .disabled(!session.available(key))
    }
}

struct PrimaryActionButtonStyle: ButtonStyle {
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
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}

struct AdaptiveActionRow<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var spacing: CGFloat = 10
    @ViewBuilder var content: () -> Content

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: spacing, content: content)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: spacing, content: content)
                VStack(spacing: spacing, content: content)
            }
        }
    }
}

struct PermissionShortcut: View {
    var networkIssue = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        if networkIssue || AVCaptureDevice.authorizationStatus(for: .video) == .denied ||
            AVAudioApplication.shared.recordPermission == .denied {
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            } label: {
                Label("查看 AutoEQ 权限", systemImage: "gearshape")
            }
            .buttonStyle(StudioGlassButtonStyle())
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Simulator-only screenshot page: synthetic data, no audio, permissions, network or preset saving.
private struct PreviewReportView: View {
    // Synthetic absolute levels (dB) fed through the real target/gain step; 31 Hz is low-confidence.
    private static let poor = [true, false, false, false, false, false, false, false, false, false]
    private static let before = SpeakerTake(
        report: SpeakerProbe.makeReport(measured: [-34, -36, -28, -25, -29, -30, -30, -33, -35, -39], poor: poor),
        systemVolume: 0.5, rate: 48000)
    private static let after = SpeakerTake(
        report: SpeakerProbe.makeReport(measured: [-34, -33, -29, -28, -29.4, -30, -30.4, -31.8, -32.4, -39], poor: poor),
        systemVolume: 0.5, rate: 48000)
    var body: some View {
        ZStack {
            StudioCanvas()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: "testtube.2")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(StudioTheme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("模拟数据预览").font(.subheadline.weight(.semibold)).foregroundStyle(StudioTheme.accent)
                            Text("仅用于检验声学报告与复测界面，不代表真实测量结果。")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .studioGlassCard(cornerRadius: 16, tint: StudioTheme.accent.opacity(0.14))

                    MeasurementCard(report: Self.before.report,
                                    verification: Verification(reference: Self.before, measured: Self.after),
                                    speakerName: "桌面参考蓝牙音箱",
                                    profile: .default)
                }
                .padding(16)
            }
        }
        .navigationTitle("测量报告")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Simulator-only screenshot page: synthetic non-zero 10-band gains rendered by the real ExternalEQCard.
/// Does not modify real state, read/write clipboard, play audio, or trigger real export.
private struct PreviewExportView: View {
    var initialTarget: ExternalEQTarget = .genericFile

    // Synthetic finite 10-band gains (31 Hz–16 kHz, dB) containing both boosts and cuts.
    private static let sampleGains: [Float] = [0, 2.2, -3.4, -1.8, 0.5, 0, 1.2, 1.8, -1.5, 0]

    var body: some View {
        ZStack {
            StudioCanvas()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: "testtube.2")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(StudioTheme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("模拟数据预览")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(StudioTheme.accent)
                            Text(initialTarget == .audiomaxxer
                                 ? "仅用于检验 Audiomaxxer 接收器导出界面，不修改真实状态，也不触发剪贴板写入。"
                                 : "仅用于检验非空参量 EQ 导出界面，不修改真实状态，也不触发文件导出或剪贴板写入。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .studioGlassCard(cornerRadius: 16, tint: StudioTheme.accent.opacity(0.14))

                    ExternalEQCard(
                        gains: Self.sampleGains,
                        referenceSampleRate: 48_000,
                        canExport: true,
                        initialTarget: initialTarget,
                        onOpenTune: nil
                    )
                    .allowsHitTesting(false)
                }
                .padding(16)
            }
        }
        .navigationTitle(initialTarget == .audiomaxxer ? "Audiomaxxer 导出" : "导出参量 EQ")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Simulator-only screenshot page: parses a synthetic ParametricEQ.txt and renders the real import preview view.
/// Uses a synthetic speaker display name via LocalPlayer.outputProvider; no real files, output, identifiers, saving, or playback.
private struct PreviewImportView: View {
    private static let sampleText = """
    Preamp: -3.8 dB
    Filter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41
    Filter 2: ON PK Fc 125 Hz Gain -3.4 dB Q 1.41
    Filter 3: ON PK Fc 250 Hz Gain -1.8 dB Q 1.41
    Filter 4: ON PK Fc 500 Hz Gain 0.5 dB Q 1.41
    Filter 5: ON PK Fc 2000 Hz Gain 1.2 dB Q 1.41
    Filter 6: ON PK Fc 4000 Hz Gain 1.8 dB Q 1.41
    Filter 7: ON PK Fc 8000 Hz Gain -1.5 dB Q 1.41
    """
    private static let parsedSample: ParametricEQImport = {
        do {
            return try ParametricEQImport.parse(text: sampleText, fileName: "ParametricEQ.txt")
        } catch {
            preconditionFailure("Synthetic import sample must parse cleanly: \(error)")
        }
    }()

    @StateObject private var player = LocalPlayer(outputProvider: {
        LocalPlayer.Output(id: "preview-speaker", name: "桌面参考蓝牙音箱", isBluetooth: true)
    })

    var body: some View {
        PresetView.previewImportSheet(player: player, imported: Self.parsedSample)
            .allowsHitTesting(false)
    }
}

/// Simulator-only screenshot page: synthetic 3-point measurement record with verification rendered by the real history detail view.
/// Never writes to default storage, activates audio, or includes real device metadata.
private struct PreviewHistoryView: View {
    private static let sampleRecord: MeasurementRecord = {
        let profile = TargetProfile(slope: .standard, bassShelf: .mild, strength: .standard)
        let poorMain = [true, false, false, false, false, false, false, false, false, false]
        let poorRepeat = [true, false, false, false, false, false, false, false, false, false]
        let poorLeft = [true, false, false, false, false, false, false, false, false, true]
        let poorRight = [Bool](repeating: false, count: 10)
        let poorVerify = [true, false, false, false, false, false, false, false, false, false]

        let main = SpeakerTake(
            report: SpeakerProbe.makeReport(
                measured: [-35, -34, -26, -27, -30, -30, -30.5, -33, -35, -38],
                poor: poorMain,
                profile: profile,
                sampleRate: 48_000
            ),
            systemVolume: 0.5,
            rate: 48_000
        )
        let repeatMain = SpeakerTake(
            report: SpeakerProbe.makeReport(
                measured: [-35, -34.2, -25.8, -27.2, -29.9, -30.1, -30.4, -33.2, -34.8, -38],
                poor: poorRepeat,
                profile: profile,
                sampleRate: 48_000
            ),
            systemVolume: 0.5,
            rate: 48_000
        )
        let left = SpeakerTake(
            report: SpeakerProbe.makeReport(
                measured: [-36, -34.5, -26.5, -33, -30.2, -30, -30.8, -32.6, -34.6, -39],
                poor: poorLeft,
                profile: profile,
                sampleRate: 48_000
            ),
            systemVolume: 0.5,
            rate: 48_000
        )
        let right = SpeakerTake(
            report: SpeakerProbe.makeReport(
                measured: [-34, -33.6, -25.8, -26.8, -29.8, -30, -30.2, -33.2, -35.2, -37.8],
                poor: poorRight,
                profile: profile,
                sampleRate: 48_000
            ),
            systemVolume: 0.5,
            rate: 48_000
        )
        let after = SpeakerTake(
            report: SpeakerProbe.makeReport(
                measured: [-35, -31.8, -28.8, -28.6, -29.9, -30.0, -30.6, -31.8, -33.2, -38],
                poor: poorVerify,
                profile: profile,
                sampleRate: 48_000
            ),
            systemVolume: 0.5,
            rate: 48_000
        )

        guard let spatial = SpeakerProbe.combine(takes: [main, left, right], profile: profile),
              let verification = Verification(
                reference: main,
                measured: after,
                targetDB: spatial.report.targetDB,
                repeated: repeatMain
              ) else {
            preconditionFailure("Synthetic history sample must combine and verify cleanly")
        }
        do {
            return try MeasurementRecord.make(
                takes: [main, left, right],
                spatial: spatial,
                report: spatial.report,
                targetProfile: profile,
                gains: spatial.report.gains,
                verification: verification,
                repeatMeasurement: repeatMain,
                name: "合成样例 · 3 点对照复测",
                savedAt: Date(timeIntervalSince1970: 1_760_100_000)
            )
        } catch {
            preconditionFailure("Synthetic history record must validate cleanly: \(error)")
        }
    }()

    @StateObject private var player = LocalPlayer(outputProvider: {
        LocalPlayer.Output(id: "preview-speaker", name: "示例蓝牙输出", isBluetooth: true)
    })

    var body: some View {
        MeasurementHistoryView.previewDetail(record: Self.sampleRecord, player: player)
            .allowsHitTesting(false)
    }
}
#endif
