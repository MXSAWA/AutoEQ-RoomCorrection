import SwiftUI
import AVFoundation

@main
struct AutoEQMobileApp: App {
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                #if DEBUG && targetEnvironment(simulator)
                if ProcessInfo.processInfo.arguments.contains("--preview-player") {
                    PlayerView()
                } else if ProcessInfo.processInfo.arguments.contains("--preview-report") {
                    PreviewReportView()
                } else if ProcessInfo.processInfo.arguments.contains("--preview-large") {
                    PlayerView().environment(\.dynamicTypeSize, .accessibility1)
                } else {
                    Studio()
                }
                #else
                Studio()
                #endif
            }
                .preferredColorScheme(.dark)
                .tint(.mint)
        }
    }
}

private struct Studio: View {
    @StateObject private var session = Session()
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
            LinearGradient(colors: [Color(red: 0.08, green: 0.19, blue: 0.30),
                                    Color(red: 0.02, green: 0.05, blue: 0.10)],
                           startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !session.message.isEmpty {
                        Text(session.message).font(.callout).foregroundStyle(.orange)
                        AdaptiveActionRow {
                            if session.phase == .idle && session.lastRetryQR != nil {
                                Button {
                                    session.retryLastPair()
                                } label: {
                                    Label("重试当前连接", systemImage: "arrow.clockwise")
                                        .foregroundStyle(Color(red: 0.02, green: 0.07, blue: 0.12))
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            PermissionShortcut(networkIssue: session.networkIssue)
                        }
                    }
                    switch session.phase {
                    case .idle: home
                    case .pairing: ProgressView("正在核对电脑证书…")
                    case .paired, .starting, .listening:
                        if !session.approved { pairing }
                        if session.phase == .listening { meter }
                        if session.approved { workspace }
                    }
                }.padding().frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .navigationTitle("AutoEQ")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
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
                    .buttonStyle(PrimaryActionButtonStyle(fullWidth: false))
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
    }

    @ViewBuilder private var home: some View {
        VStack(alignment: .leading, spacing: 14) {
            homeHeader(title: "测量电脑音箱", systemImage: "waveform.circle.fill")
            Text("电脑与 iPhone 接入同一可信局域网，在 Windows AutoEQ 1.20+ 中点「连接手机」后扫码。")
                .font(.callout)
            Button { scanning = true } label: {
                Label("扫描电脑二维码", systemImage: "qrcode.viewfinder")
            }.buttonStyle(PrimaryActionButtonStyle())
        }.card()
        VStack(alignment: .leading, spacing: 14) {
            homeHeader(title: "蓝牙音箱独立校准", systemImage: "hifispeaker.2.fill")
            Text("无需连接电脑，支持 1–3 点空间测量、室内目标曲线调节、十段参量均衡、参考信号三态监听与三轮盲听校验，并可导出通用 EQ 配置。")
                .font(.callout)
            NavigationLink {
                PlayerView()
            } label: {
                Label("进入蓝牙音箱工作台", systemImage: "slider.horizontal.3")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }.card()
        Text("手机麦克风未单独标定，频响用于相对比较。").font(.footnote).foregroundStyle(.secondary)
    }

    private func homeHeader(title: String, systemImage: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.title2)
                .foregroundStyle(.mint)
                .padding(8)
                .background(.mint.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityHidden(true)
            Text(title).font(.title3.bold())
        }
    }

    private var pairing: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(session.status?.output ?? "核对两端配对码").font(.headline)
            Text(session.number).font(.largeTitle.monospacedDigit().bold()).tracking(5).foregroundStyle(.mint)
            if session.phase == .paired {
                Text("仅在配对码一致时启用。测量时，单声道录音会传至这台电脑。")
                Button("启用 iPhone 麦克风") { session.enable() }
                    .buttonStyle(PrimaryActionButtonStyle())
            } else if session.phase == .starting {
                ProgressView("正在检查输入…")
            } else {
                Text("在电脑上点「允许测量与遥控」。")
            }
        }.card()
    }

    private var meter: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text("内置麦克风")
                    Spacer()
                    Text(String(format: "%.1f kHz", Double(session.rate) / 1000))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("内置麦克风")
                    Text(String(format: "%.1f kHz", Double(session.rate) / 1000))
                }
            }.font(.caption).foregroundStyle(.secondary)
            Text(String(format: "%.1f dBFS", session.peak)).font(.title.monospacedDigit().bold())
            ProgressView(value: max(0, min(60, session.peak + 60)), total: 60)
                .tint(session.peak > -3 ? .orange : .mint)
        }.card()
    }

    @ViewBuilder private var workspace: some View {
        let live = session.status
        if session.countdown > 0 {
            Text("请放稳手机　\(session.countdown)").font(.title.bold())
            Button("取消倒计时") { session.cancelCountdown() }.buttonStyle(.bordered)
        } else if live?.measuring == true {
            Text([live?.point, live?.channel].compactMap { $0 }.joined(separator: " · ")).font(.headline)
            diagram
            ProgressView(value: Double(live?.progress ?? 0), total: 100)
            command("cancel")
        } else {
            Picker("工作台", selection: $showResults) {
                Text("测量").tag(false)
                Text("调音与复测").tag(true)
            }.pickerStyle(.segmented)
            if showResults {
                if let curve = live?.curve { FrequencyChart(curve: curve) }
                else { Text("完成主听位测量后可查看频响。") }
                command("tune")
                AdaptiveActionRow { command("a"); command("b"); command("stop") }
                command("apply")
                command("verify")
            } else {
                diagram
                if session.points == 0 {
                    Text("将 iPhone 固定在耳朵高度，保持麦克风无遮挡。首次扫频自动检查电平。")
                } else {
                    Button("查看频响并调音") { showResults = true }
                        .buttonStyle(PrimaryActionButtonStyle())
                    if session.points < 3 {
                        Text(session.points == 1 ? "可选补测。面向音箱向左平移 15–20 cm。" : "从左侧回到中心，再向右平移 15–20 cm。")
                        command(session.points == 1 ? "left" : "right")
                    }
                }
                AdaptiveActionRow { command("main"); command("level") }
                Text(live?.level ?? "").font(.caption)
            }
        }
        Text(live?.status ?? "").font(.callout).foregroundStyle(.secondary)
        Text(live?.output ?? "").font(.caption).foregroundStyle(.secondary)
    }

    private var diagram: some View {
        PositionView(point: session.position, channel: session.status?.channel ?? "", completed: session.points)
    }

    private func command(_ key: String) -> some View {
        Button {
            if sweeps.contains(key) || key == "apply" { confirmation = key }
            else { session.perform(key) }
        } label: {
            Text(key == "main" && session.points > 0 ? "重测主听位" : labels[key] ?? key)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 36)
        }.buttonStyle(.bordered).disabled(!session.available(key))
    }
}

struct PrimaryActionButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var fullWidth = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .multilineTextAlignment(.center)
            .foregroundStyle(isEnabled ? Color(red: 0.02, green: 0.07, blue: 0.12) : Color.secondary)
            .padding(.vertical, 12)
            .padding(.horizontal, 16)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 48)
            .background(
                (isEnabled ? Color.mint : Color.white.opacity(0.12))
                    .opacity(configuration.isPressed ? 0.8 : 1),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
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

private extension View {
    func card() -> some View {
        padding().frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 20))
    }
}

struct PermissionShortcut: View {
    var networkIssue = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        if networkIssue || AVCaptureDevice.authorizationStatus(for: .video) == .denied ||
            AVAudioApplication.shared.recordPermission == .denied {
            Button("查看 AutoEQ 权限", systemImage: "gearshape") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            .buttonStyle(.bordered)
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
            LinearGradient(colors: [Color(red: 0.04, green: 0.12, blue: 0.21),
                                    Color(red: 0.02, green: 0.05, blue: 0.10)],
                           startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("模拟数据", systemImage: "testtube.2").font(.headline).foregroundStyle(.mint)
                        Text("仅用于预览「测量」与「复测」页面，不代表真实测量结果。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.mint.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    MeasurementCard(report: Self.before.report,
                                    verification: Verification(reference: Self.before, measured: Self.after),
                                    speakerName: "桌面参考蓝牙音箱",
                                    profile: .default)
                }
                .padding(16)
            }
        }
        .navigationTitle("测量报告预览")
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif