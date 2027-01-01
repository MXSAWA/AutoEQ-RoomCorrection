import SwiftUI
import AVKit
import Charts
import UIKit
import UniformTypeIdentifiers

struct PlayerView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case measure
        case tune
        case listen
        case report

        var id: String { rawValue }

        var title: String {
            switch self {
            case .measure: "测量"
            case .tune: "方案"
            case .listen: "试听"
            case .report: "应用"
            }
        }

        var taskTitle: String {
            switch self {
            case .measure: "测量"
            case .tune: "方案"
            case .listen: "试听"
            case .report: "应用与复测"
            }
        }

        var stepNumber: Int {
            switch self {
            case .measure: 1
            case .tune: 2
            case .listen: 3
            case .report: 4
            }
        }

        var stepFraction: String { "\(stepNumber)/4" }

        var symbol: String {
            switch self {
            case .measure: "dot.radiowaves.left.and.right"
            case .tune: "slider.horizontal.3"
            case .listen: "headphones"
            case .report: "square.and.arrow.up"
            }
        }
    }

    private enum BlindMode: String, CaseIterable, Identifiable {
        case abComparison
        case tonePreference

        var id: String { rawValue }

        var title: String {
            switch self {
            case .abComparison: "原声 vs 校正（3 轮）"
            case .tonePreference: "个人偏好（6 轮）"
            }
        }
    }

    private struct PendingMeasurement: Identifiable {
        let id = UUID()
        let output: LocalPlayer.Output
        let role: LocalPlayer.MeasurementRole
        let pointLabel: String
    }

    let onOpenCompanion: (() -> Void)?

    @StateObject private var player = LocalPlayer()
    @StateObject private var calibration = SpeakerCalibration()
    @StateObject private var ambientMeter = AmbientMeter()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var tab: Tab
    @State private var importing = false
    @State private var presets = false
    @State private var scanFromMenu = false
    @State private var transferNotice: String?
    @State private var pendingMeasure: PendingMeasurement?
    @State private var confirmAutoTune = false
    @State private var autoTuneFeedback: (outcome: LocalPlayer.AutoTuneOutcome, text: String)?
    @State private var confirmReset = false
    @State private var confirmRefinement = false
    @State private var copiedEQ = false
    @State private var blindMode: BlindMode = .abComparison
    @State private var blindCompareMode: EQPlan.AuditionMode = .full

    #if AUTOEQ_MEDIA_OUTPUT
    /// 打开接收面板时冻结的参数快照；面板存续期间由它标记「接收器持有音频会话」。
    private struct MediaOutputRequest: Identifiable {
        let id = UUID()
        let gains: [Float]
        let outputID: String
        let outputName: String
    }

    @State private var transferPreview: BluetoothTransfer?
    @State private var mediaRequest: MediaOutputRequest?
    @State private var mediaNotice: String?
    #endif

    init(initialTab: Tab = .measure, onOpenCompanion: (() -> Void)? = nil) {
        self.onOpenCompanion = onOpenCompanion
        _tab = State(initialValue: initialTab)
    }

    private var isNavigationLocked: Bool {
        calibration.busy || player.isBlindSessionActive
    }

    private var canRetest: Bool {
        player.canStartVerification && !calibration.busy
    }

    private var canRepeatMain: Bool {
        player.canStartRepeatMain && !calibration.busy
    }

    /// 接收面板在前台时，父级不得 prepare/close/setActive(false) 抢走其音频会话。
    private var receiverOwnsSession: Bool {
        #if AUTOEQ_MEDIA_OUTPUT
        return mediaRequest != nil
        #else
        return false
        #endif
    }

    private func navigate(to target: Tab) {
        guard !isNavigationLocked else { return }
        tab = target
    }

    var body: some View {
        TabView(selection: tabSelection) {
            tabShell(for: .measure) { measureTab }
                .tabItem { Label(Tab.measure.title, systemImage: Tab.measure.symbol) }
                .tag(Tab.measure)

            tabShell(for: .tune) { tuneTab }
                .tabItem { Label(Tab.tune.title, systemImage: Tab.tune.symbol) }
                .tag(Tab.tune)

            tabShell(for: .listen) { listenTab }
                .tabItem { Label(Tab.listen.title, systemImage: Tab.listen.symbol) }
                .tag(Tab.listen)

            tabShell(for: .report) { reportTab }
                .tabItem { Label(Tab.report.title, systemImage: Tab.report.symbol) }
                .tag(Tab.report)
        }
        .tint(StudioTheme.accent)
        .sheet(isPresented: $presets, onDismiss: { scanFromMenu = false }) {
            PresetView(player: player, isMeasurementBusy: calibration.busy, startWithScanner: scanFromMenu)
        }
        .onChange(of: player.output) { _, _ in
            transferNotice = nil
            #if AUTOEQ_MEDIA_OUTPUT
            transferPreview = nil
            #endif
        }
        .onChange(of: player.gains) { _, _ in transferNotice = nil }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result { player.load(url) }
        }
        .alert(measureAlertTitle, isPresented: Binding(
            get: { pendingMeasure != nil }, set: { if !$0 { pendingMeasure = nil } }
        ), presenting: pendingMeasure) { req in
            Button("取消", role: .cancel) {}
            Button("播放扫频信号") { executeMeasure(req) }
        } message: { req in
            Text(measureAlertMessage(for: req))
        }
        .alert("确认一键调音？", isPresented: $confirmAutoTune) {
            Button("确认替换") { runAutoTune() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将基于当前真实测量与目标方案（\(player.targetProfile.summaryLabel)）重新拟合十段推荐增益，替换当前的手动调整，并立即同步至「B 完整」试听状态。")
        }
        .alert("重置均衡器与测量？", isPresented: $confirmReset) {
            Button("重置", role: .destructive) { player.reset() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将停止播放，清空当前测点、复测记录与十段参数（恢复 0 dB）。已保存的本机预设不受影响。")
        }
        .alert("应用复测残差微调？", isPresented: $confirmRefinement) {
            Button("应用微调") { player.applyResidualRefinement() }
            Button("取消", role: .cancel) {}
        } message: {
            if let proposal = player.residualProposal {
                Text(String(format: "基于共同稳定频段的复测残差保守微调（单步 ≤ ±1.5 dB，预估 RMS %.2f → %.2f dB）。应用后可再次带 EQ 复测确认。",
                            proposal.currentRMS, proposal.predictedRMS))
            } else {
                Text("当前暂无可应用的残差微调建议。")
            }
        }
        #if AUTOEQ_MEDIA_OUTPUT
        .fullScreenCover(item: $mediaRequest, onDismiss: handleMediaOutputDismiss) { request in
            MediaOutputPanel(gains: request.gains,
                             outputID: request.outputID,
                             outputName: request.outputName)
        }
        #endif
        .onAppear { if !receiverOwnsSession { player.prepare() } }
        .onChange(of: tab) { _, next in
            if next != .measure { ambientMeter.stop() }
        }
        .onChange(of: player.takes.count) { _, _ in
            autoTuneFeedback = nil
        }
        .onChange(of: scenePhase) { _, phase in
            if receiverOwnsSession { return }
            if phase == .background {
                pendingMeasure = nil
                ambientMeter.stop()
                calibration.cancel()
                player.cancelAllBlindSessions(silent: true)
                player.stop()
            } else if phase == .active && !calibration.busy {
                player.prepare()
            }
        }
        .onDisappear {
            if receiverOwnsSession { return }
            ambientMeter.stop()
            calibration.cancel()
            player.close()
        }
    }

    private var tabSelection: Binding<Tab> {
        Binding(
            get: { tab },
            set: { next in
                guard !isNavigationLocked else { return }
                tab = next
            }
        )
    }

    private func tabShell<Content: View>(for currentTab: Tab, @ViewBuilder content: () -> Content) -> some View {
        NavigationStack {
            ZStack {
                StudioCanvas()
                ScrollView {
                    VStack(spacing: 12) {
                        compactOutputDock(for: currentTab)
                        content()
                        if currentTab != .report {
                            Text(footerNote)
                                .font(.caption2)
                                .foregroundStyle(StudioTheme.muted)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 2)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("AutoEQ · \(currentTab.stepFraction) \(currentTab.taskTitle)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 6) {
                        Text("AutoEQ")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                        Text(currentTab.stepFraction)
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(StudioTheme.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(StudioTheme.activeFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(StudioTheme.activeBorder, lineWidth: 0.8)
                            )
                        Text(currentTab.taskTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("AutoEQ，第 \(currentTab.stepNumber) 步共 4 步，\(currentTab.taskTitle)")
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        presets = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "bookmark.fill")
                                .font(.caption.weight(.semibold))
                            Text("预设")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    }
                    .disabled(isNavigationLocked)
                    .accessibilityLabel("预设库，保存、切换或导入参数")

                    Menu {
                        Button {
                            guard !isNavigationLocked else { return }
                            ambientMeter.stop()
                            scanFromMenu = true
                            presets = true
                        } label: {
                            Label("扫码导入十段 EQ", systemImage: "slider.horizontal.3")
                        }
                        if let onOpenCompanion {
                            Button {
                                guard !isNavigationLocked else { return }
                                ambientMeter.stop()
                                onOpenCompanion()
                            } label: {
                                Label("连接电脑测量", systemImage: "desktopcomputer")
                            }
                        }
                    } label: {
                        Image(systemName: "qrcode.viewfinder")
                    }
                    .disabled(isNavigationLocked)
                    .accessibilityLabel("扫码，导入 EQ 或连接电脑")
                }
            }
        }
    }

    private var footerNote: String {
        #if AUTOEQ_MEDIA_OUTPUT
        return "应用内调音与试听作用于参考信号和本地音频，不修改原文件。其他 App 音乐可在「应用」导出 ParametricEQ.txt 给兼容接收器；自带接收面板为实验原型（未通过真机与分发验证），不保证兼容所有第三方 App。"
        #else
        return "测量、试听和复测都能在本机完成。要让其他 App 使用 EQ，请到「应用」查看可用的输出方式。"
        #endif
    }

    // MARK: - Top Compact Output Dock

    private var outputDisplayName: String {
        guard let output = player.output else { return "未检测到音频输出" }
        if output.isBluetooth { return output.name }
        let raw = output.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()
        if lower == "speaker" || lower == "iphone" || raw == "扬声器" || raw == "iPhone 扬声器" {
            return "本机扬声器"
        }
        if lower == "receiver" || raw == "听筒" {
            return "本机听筒"
        }
        return raw.isEmpty ? "本机输出" : "本机输出 · \(raw)"
    }

    private func compactOutputDock(for currentTab: Tab) -> some View {
        let isBT = player.output?.isBluetooth == true
        let showDockPicker = isBT || currentTab != .measure
        return HStack(spacing: 10) {
            Image(systemName: isBT ? "hifispeaker.fill" : "speaker.wave.2")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isBT ? StudioTheme.accent : StudioTheme.amber)
                .frame(width: 32, height: 32)
                .background(StudioTheme.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder((isBT ? StudioTheme.activeBorder : StudioTheme.amber.opacity(0.45)), lineWidth: 0.9)
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        Text(outputDisplayName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        outputStatusBadge(isBluetooth: isBT)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(outputDisplayName)
                            .font(.subheadline.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        outputStatusBadge(isBluetooth: isBT)
                    }
                }
                Text(isBT ? "蓝牙外放通道就绪" : (showDockPicker ? "轻点右侧输出图标选择蓝牙音箱" : "请在下方轻点原生输出图标选择蓝牙音箱"))
                    .font(.caption2)
                    .foregroundStyle(StudioTheme.muted)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            }

            Spacer(minLength: 4)

            if showDockPicker {
                OutputPicker()
                    .frame(width: 44, height: 44)
                    .disabled(isNavigationLocked)
                    .accessibilityLabel("选择音频输出，打开系统音频输出列表")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .studioGlassCard(cornerRadius: 12)
    }

    private func outputStatusBadge(isBluetooth: Bool) -> some View {
        Text(isBluetooth ? "蓝牙已连接" : "未连蓝牙")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(isBluetooth ? StudioTheme.accent : StudioTheme.amber)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(isBluetooth ? StudioTheme.activeFill : StudioTheme.amber.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(isBluetooth ? StudioTheme.activeBorder : StudioTheme.amber.opacity(0.45), lineWidth: 0.7)
            )
            .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: - Step 1: Measure

    private var measureTab: some View {
        VStack(spacing: 12) {
            spatialMeasurementCard
            ambientNoiseCard

            if let report = player.report {
                let summary = AcousticSummary(report: report,
                                              verification: player.verification,
                                              predictedDB: player.predictedRelativeDB,
                                              spatial: player.spatial,
                                              repeatability: player.mainSeatRepeatability)
                VStack(alignment: .leading, spacing: 10) {
                    StudioCardHeader(
                        title: "当前测量摘要",
                        systemImage: "waveform.path.ecg",
                        telemetry: summary.ratingLabel
                    )
                    Text(summary.headline)
                        .font(.subheadline.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    AdaptiveActionRow(spacing: 8) {
                        Button {
                            navigate(to: .tune)
                        } label: {
                            Label("前往方案", systemImage: "slider.horizontal.3")
                        }
                        .buttonStyle(StudioGlassButtonStyle(active: true))
                        .disabled(isNavigationLocked)

                        Button {
                            navigate(to: .report)
                        } label: {
                            Label("应用与复测", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.sky))
                        .disabled(isNavigationLocked)
                    }
                }
                .padding(14)
                .studioGlassCard()
            }
        }
    }

    private var nextSpotIndex: Int { min(player.takes.count, 2) }
    private var nextExtraPointLabel: String { player.takes.count == 1 ? "左侧测点" : "右侧测点" }

    private var spatialMeasurementCard: some View {
        let isBT = player.output?.isBluetooth == true
        return VStack(alignment: .leading, spacing: 12) {
            StudioCardHeader(
                title: "主听位与空间测点",
                systemImage: "dot.radiowaves.left.and.right",
                telemetry: "\(player.takes.count) / 3 点"
            )

            PositionView(
                point: nextSpotIndex,
                channel: "",
                completed: player.takes.count,
                mode: .singleSpeaker,
                speakerLabel: isBT ? (player.output?.name ?? "蓝牙音箱") : "蓝牙音箱",
                speakerActive: isBT || calibration.busy
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("蓝牙音箱测点示意图：一只居中音箱，主听位可单点完成，左右测点为移动手机各偏 15 到 20 厘米")
            .accessibilityValue("已完成 \(player.takes.count) 个测点，共 3 个可选测点")

            if !calibration.message.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(calibration.message)
                        .font(.callout)
                        .foregroundStyle(StudioTheme.amber)
                        .fixedSize(horizontal: false, vertical: true)
                    if !calibration.busy { PermissionShortcut() }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(StudioTheme.amber.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(StudioTheme.amber.opacity(0.35), lineWidth: 0.8)
                )
            }

            if calibration.busy {
                HStack(spacing: 10) {
                    ProgressView().tint(StudioTheme.accent)
                    Text("正在播放 22 Hz–20 kHz 对数扫频并分析…")
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
                Button(role: .destructive) { calibration.cancel() } label: {
                    Label("立即中止测量", systemImage: "xmark.circle")
                }
                .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.amber))
            } else if isBT {
                if let main = player.measurement {
                    Text("基准条件：音量 \(Int((main.systemVolume * 100).rounded()))% · \(main.rate) Hz · \(player.targetProfile.summaryLabel)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(StudioTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(player.takes.count < 3
                         ? (player.takes.count == 1
                            ? "主听位已完成（可单点进入方案）。如需抑制局部抵消，可面向音箱将手机向左移动 15–20 cm 补测左侧测点。"
                            : "面向音箱回到中心后再将手机向右移动 15–20 cm，可补测右侧测点以完成三点平均。")
                         : "已完成三点空间平均与局部抵消保护。可前往「方案」查看与调整，或在「应用」执行带 EQ 复测。")
                        .font(.caption)
                        .foregroundStyle(StudioTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)

                    Button {
                        navigate(to: .tune)
                    } label: {
                        Label("前往方案与曲线", systemImage: "slider.horizontal.3")
                    }
                    .buttonStyle(StudioPrimaryButtonStyle())
                    .disabled(isNavigationLocked)

                    AdaptiveActionRow(spacing: 8) {
                        if player.takes.count < 3 {
                            Button {
                                requestMeasure(role: .extraPoint, label: nextExtraPointLabel)
                            } label: {
                                Label("补测\(nextExtraPointLabel)", systemImage: "plus.viewfinder")
                            }
                            .buttonStyle(StudioGlassButtonStyle(active: true))
                        }
                        Button {
                            requestMeasure(role: .main, label: "主听位")
                        } label: {
                            Label("重测主听位", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(StudioGlassButtonStyle())
                    }

                    if let rep = player.mainSeatRepeatability {
                        Text(String(format: "主听位原声再测：共同可信 %d/10 段 · 原声波动 RMS %.2f dB（不计入空间补测）",
                                    rep.included.count, rep.rmsDB))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(StudioTheme.sky)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button {
                        requestMeasure(role: .repeatMain, label: "主听位")
                    } label: {
                        Label(player.repeatMeasurement == nil ? "主听位原声再测（可选）" : "重做主听位原声再测",
                              systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(StudioGlassButtonStyle())
                    .disabled(!canRepeatMain)

                    if player.auditionMode != .full {
                        Text("当前为「\(player.auditionMode.shortLabel)」，带 EQ 复测需先切到「B 完整」方案。")
                            .font(.caption2)
                            .foregroundStyle(StudioTheme.amber)
                            .fixedSize(horizontal: false, vertical: true)

                        AdaptiveActionRow(spacing: 8) {
                            Button {
                                player.setAuditionMode(.full)
                            } label: {
                                Label("切到完整方案", systemImage: "slider.horizontal.3")
                            }
                            .buttonStyle(StudioGlassButtonStyle(active: true))
                            .disabled(isNavigationLocked)

                            Button {
                                requestMeasure(role: .verify, label: "主听位")
                            } label: {
                                Label("带当前 EQ 复测", systemImage: "checkmark.seal")
                            }
                            .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.sky))
                            .disabled(!canRetest)
                        }
                    } else {
                        Button {
                            requestMeasure(role: .verify, label: "主听位")
                        } label: {
                            Label("带当前 EQ 复测", systemImage: "checkmark.seal")
                        }
                        .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.sky))
                        .disabled(!canRetest)
                    }
                } else {
                    Text("请在日常听音位置放置 iPhone、保持底部麦克风无遮挡，从较低音量开始，请勿佩戴耳机。")
                        .font(.caption)
                        .foregroundStyle(StudioTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        requestMeasure(role: .main, label: "主听位")
                    } label: {
                        Label("开始测量主听位", systemImage: "waveform.badge.mic")
                    }
                    .buttonStyle(StudioPrimaryButtonStyle())
                }
            } else {
                Text("当前输出为\(outputDisplayName)。先选择外放蓝牙音箱再测量；在日常听音位置、从较低音量开始，请勿佩戴耳机。")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)

                bluetoothRoutePickerBar

                AdaptiveActionRow(spacing: 8) {
                    if let onOpenCompanion {
                        Button {
                            ambientMeter.stop()
                            onOpenCompanion()
                        } label: {
                            Label("连接电脑测量", systemImage: "qrcode.viewfinder")
                        }
                        .buttonStyle(StudioGlassButtonStyle())
                        .disabled(isNavigationLocked)
                    }

                    Button {
                        navigate(to: .tune)
                    } label: {
                        Label("手动调音", systemImage: "slider.horizontal.3")
                    }
                    .buttonStyle(StudioGlassButtonStyle())
                    .disabled(isNavigationLocked)
                }
            }
        }
        .padding(14)
        .studioGlassCard()
    }

    private var bluetoothRoutePickerBar: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("选择蓝牙音箱")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isNavigationLocked ? StudioTheme.muted : StudioTheme.inkOnAccent)
                    .fixedSize(horizontal: false, vertical: true)
                Text("轻点右侧原生输出图标切换蓝牙音箱")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(isNavigationLocked ? StudioTheme.muted.opacity(0.8) : StudioTheme.inkOnAccent.opacity(0.84))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("选择蓝牙音箱，请点按右侧系统音频输出图标")

            Spacer(minLength: 6)

            OutputPicker(tint: isNavigationLocked
                         ? UIColor(red: 0.682, green: 0.749, blue: 0.827, alpha: 1.0)
                         : UIColor(red: 0.031, green: 0.122, blue: 0.204, alpha: 1.0))
                .frame(width: 44, height: 44)
                .background(
                    (isNavigationLocked ? StudioTheme.field : Color.white.opacity(0.24)),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .disabled(isNavigationLocked)
                .accessibilityLabel("选择蓝牙音箱，打开系统音频输出列表")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 56)
        .background(
            LinearGradient(
                colors: isNavigationLocked
                    ? [StudioTheme.panel, StudioTheme.panel]
                    : [StudioTheme.primaryStart, StudioTheme.primaryEnd],
                startPoint: .leading,
                endPoint: .trailing
            ),
            in: shape
        )
        .overlay(
            shape
                .strokeBorder(isNavigationLocked ? StudioTheme.divider : StudioTheme.accent, lineWidth: 1)
                .allowsHitTesting(false)
        )
    }

    private var ambientQualityText: String {
        guard ambientMeter.active else {
            return "点击检测当前环境底噪，确认内置麦克风收音正常。"
        }
        let db = Int(ambientMeter.levelDB.rounded())
        if ambientMeter.levelDB < -46 {
            return "环境安静（\(db) dBFS），适合开始扫频测量。"
        }
        if ambientMeter.levelDB < -30 {
            return "底噪适中（\(db) dBFS），请在日常听音位置从较低音量起测。"
        }
        return "环境偏吵（\(db) dBFS），请先减少周围噪声再测量。"
    }

    private var ambientNoiseCard: some View {
        let normalized = ambientMeter.active ? max(0.0, min(1.0, (ambientMeter.levelDB + 80.0) / 80.0)) : 0.0
        let barColor: Color = ambientMeter.isLoud ? StudioTheme.amber : StudioTheme.accent
        return VStack(alignment: .leading, spacing: 10) {
            StudioCardHeader(
                title: "环境底噪自检",
                systemImage: "mic.fill",
                telemetry: ambientMeter.active ? "\(Int(ambientMeter.levelDB.rounded())) dBFS" : "待检测",
                telemetryColor: ambientMeter.active ? barColor : StudioTheme.muted
            )

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(StudioTheme.plotWell)
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [StudioTheme.primaryStart, ambientMeter.isLoud ? StudioTheme.amber : StudioTheme.primaryEnd],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(ambientMeter.active ? 8 : 0, geo.size.width * normalized))
                }
            }
            .frame(height: 8)
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(StudioTheme.divider, lineWidth: 0.8))

            HStack {
                Text("-80 dBFS")
                Spacer()
                Text("-46 安静")
                Spacer()
                Text("-30 警戒")
                Spacer()
                Text("0")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(StudioTheme.muted)

            Text(ambientMeter.status.isEmpty ? ambientQualityText : ambientMeter.status)
                .font(.caption)
                .foregroundStyle(ambientMeter.status.isEmpty ? StudioTheme.muted : StudioTheme.amber)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                ambientMeter.toggle()
            } label: {
                Label(ambientMeter.active ? "停止底噪监测" : "检查当前环境底噪",
                      systemImage: ambientMeter.active ? "stop.circle" : "waveform.and.mic")
            }
            .buttonStyle(StudioGlassButtonStyle(tint: barColor, active: ambientMeter.active))
            .disabled(calibration.busy)
        }
        .padding(14)
        .studioGlassCard()
    }

    // MARK: - Step 2: Plan (Interactive Response Chart + Auto Tune + Target Profile + 10-Band EQ)

    private var tuneTab: some View {
        VStack(spacing: 12) {
            LiveResponseChartCard(
                report: player.report,
                plan: player.activePlan,
                mode: player.auditionMode,
                targetProfile: player.targetProfile,
                preampDB: player.preampDB
            )
            planActionsCard
            targetCurveCard
            equalizerCard
        }
    }

    private var planActionsCard: some View {
        let hasMeasurement = player.hasMeasuredAutoTuneData
        let hasManualEdits = player.willAutoTuneReplaceManualEdits
        let statusLabel: String = {
            guard hasMeasurement else { return "手动模式" }
            if hasManualEdits { return "含手动微调" }
            return player.auditionMode == .full ? "当前测量方案" : "待切完整方案"
        }()

        return VStack(alignment: .leading, spacing: 10) {
            StudioCardHeader(
                title: "一键调音与试听",
                systemImage: "wand.and.stars",
                telemetry: statusLabel,
                telemetryColor: hasMeasurement ? StudioTheme.accent : StudioTheme.muted
            )

            if hasMeasurement {
                Text("「一键调音」使用当前真实测点与目标方案重新拟合十段建议并同步至「B 完整」；存在手动微调时会先二次确认。")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("尚未获取主听位测量，当前为手动调音模式；完成实测后即可启用「一键调音」。")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            AdaptiveActionRow(spacing: 8) {
                Button {
                    navigate(to: .listen)
                } label: {
                    Label("前往试听", systemImage: "headphones")
                }
                .buttonStyle(StudioPrimaryButtonStyle())
                .disabled(isNavigationLocked)

                Button {
                    triggerAutoTune()
                } label: {
                    Label("一键调音", systemImage: "sparkles")
                }
                .buttonStyle(StudioGlassButtonStyle(active: hasMeasurement))
                .disabled(!hasMeasurement || isNavigationLocked)
            }

            if let feedback = autoTuneFeedback {
                Text(feedback.text)
                    .font(.caption2)
                    .foregroundStyle(feedback.outcome == .noMeasurement ? StudioTheme.amber : StudioTheme.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !hasMeasurement {
                Button {
                    navigate(to: .measure)
                } label: {
                    Label("前往测量主听位", systemImage: "dot.radiowaves.left.and.right")
                }
                .buttonStyle(StudioGlassButtonStyle())
                .disabled(isNavigationLocked)
            }
        }
        .padding(14)
        .studioGlassCard()
    }

    private func triggerAutoTune() {
        guard !isNavigationLocked else { return }
        guard player.hasMeasuredAutoTuneData else {
            runAutoTune()
            return
        }
        if player.willAutoTuneReplaceManualEdits {
            confirmAutoTune = true
        } else {
            runAutoTune()
        }
    }

    private func runAutoTune() {
        let outcome = player.recomputeMeasuredPlan()
        autoTuneFeedback = (outcome, player.message)
    }

    private var targetCurveCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            StudioCardHeader(
                title: "室内目标曲线",
                systemImage: "dial.medium",
                telemetry: player.targetProfile.summaryLabel
            )

            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text("稳态倾斜斜率（1 kHz 锚点）").font(.caption).foregroundStyle(StudioTheme.muted)
                        Spacer()
                        Text(player.targetProfile.slope.detailLabel).font(.caption2.monospacedDigit()).foregroundStyle(StudioTheme.accent)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("稳态倾斜斜率（1 kHz 锚点）").font(.caption).foregroundStyle(StudioTheme.muted)
                        Text(player.targetProfile.slope.detailLabel).font(.caption2.monospacedDigit()).foregroundStyle(StudioTheme.accent)
                    }
                }
                StudioSegmentedControl(
                    options: TargetProfile.Slope.allCases,
                    selection: Binding(
                        get: { player.targetProfile.slope },
                        set: {
                            var next = player.targetProfile
                            next.slope = $0
                            player.updateTargetProfile(next)
                        }
                    ),
                    label: { $0.shortLabel }
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("低频低架补偿（150 Hz 以下）").font(.caption).foregroundStyle(StudioTheme.muted)
                StudioSegmentedControl(
                    options: TargetProfile.BassShelf.allCases,
                    selection: Binding(
                        get: { player.targetProfile.bassShelf },
                        set: {
                            var next = player.targetProfile
                            next.bassShelf = $0
                            player.updateTargetProfile(next)
                        }
                    ),
                    label: { $0.shortLabel }
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("自动校正强度").font(.caption).foregroundStyle(StudioTheme.muted)
                StudioSegmentedControl(
                    options: TargetProfile.Strength.allCases,
                    selection: Binding(
                        get: { player.targetProfile.strength },
                        set: {
                            var next = player.targetProfile
                            next.strength = $0
                            player.updateTargetProfile(next)
                        }
                    ),
                    label: { $0.shortLabel }
                )
            }

            Text("有实测数据时，切换斜率、低架或强度会实时重算十段建议，无需重新测量。")
                .font(.caption2)
                .foregroundStyle(StudioTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .studioGlassCard()
        .disabled(isNavigationLocked)
    }

    private var eqVisualSilhouette: some View {
        HStack(alignment: .center, spacing: 6) {
            ForEach(player.frequencies.indices, id: \.self) { i in
                silhouetteColumn(i)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(StudioTheme.plotWell, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(StudioTheme.divider, lineWidth: 0.9)
        )
        .accessibilityHidden(true)
    }

    private func silhouetteColumn(_ i: Int) -> some View {
        let f = player.frequencies[i]
        let available = i != 9 || player.topBandAvailable
        let active = available && (player.auditionMode == .full || (player.auditionMode == .bassOnly && f <= EQPlan.bassCeilingHz))
        let gain = CGFloat(player.gains[i])
        let ratio = min(1.0, abs(gain) / 6.0)
        let shortFreq = f >= 1000 ? "\(Int(f / 1000))k" : "\(Int(f))"
        let barColor: Color = active ? (gain > 0 ? StudioTheme.accent : StudioTheme.sky) : StudioTheme.border
        let labelColor: Color = active ? StudioTheme.muted : StudioTheme.muted.opacity(0.45)
        let isPositive = gain > 0
        let hasGain = abs(gain) >= 0.05

        return VStack(spacing: 4) {
            GeometryReader { geo in
                let half = geo.size.height / 2
                let barH = max(2, half * ratio)
                ZStack {
                    Capsule()
                        .fill(StudioTheme.field)
                        .frame(width: 6)
                    Rectangle()
                        .fill(StudioTheme.divider)
                        .frame(height: 1)
                    if hasGain {
                        Capsule()
                            .fill(barColor)
                            .frame(width: 6, height: barH)
                            .offset(y: isPositive ? -barH / 2 : barH / 2)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 52)

            Text(shortFreq)
                .font(.system(size: 9, weight: .medium).monospacedDigit())
                .foregroundStyle(labelColor)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity)
    }

    private var equalizerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            StudioCardHeader(
                title: "十段参量均衡",
                systemImage: "slider.horizontal.3",
                telemetry: String(format: "前级余量 %.1f dB", player.preampDB)
            )

            StudioSegmentedControl(
                options: EQPlan.AuditionMode.allCases,
                selection: Binding(
                    get: { player.auditionMode },
                    set: player.setAuditionMode
                ),
                label: { $0.shortLabel }
            )

            eqVisualSilhouette

            if player.auditionMode == .bassOnly {
                Text("当前仅启用 31–250 Hz 低频段，500 Hz 及以上保持直通。")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !player.topBandAvailable {
                Text("当前音频采样率低于 33 kHz，已自动停用 16 kHz 频段。")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("拖动滑块实时微调十段增益；原声、仅低频与完整模式共用相同前级余量。")
                .font(.caption2)
                .foregroundStyle(StudioTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 8) {
                ForEach(player.frequencies.indices, id: \.self) { i in
                    bandRow(i)
                }
            }

            Button { presets = true } label: {
                Label("预设库 / 导入 ParametricEQ.txt", systemImage: "bookmark.fill")
            }
            .buttonStyle(StudioGlassButtonStyle())

            AdaptiveActionRow(spacing: 8) {
                Button { confirmReset = true } label: {
                    Label("重置全部", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.amber))

                if player.report != nil {
                    Button { player.restoreSuggestion() } label: {
                        Label("恢复测量建议", systemImage: "sparkles")
                    }
                    .buttonStyle(StudioGlassButtonStyle(active: true))
                    .disabled(player.gains == player.report?.gains && player.auditionMode == .full)
                }
            }

            AdaptiveActionRow(spacing: 8) {
                Button {
                    UIPasteboard.general.string = exportString
                    copiedEQ = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        copiedEQ = false
                    }
                } label: {
                    Label(copiedEQ ? "已复制参数" : "复制 EQ 参数",
                          systemImage: copiedEQ ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(StudioGlassButtonStyle(active: copiedEQ))

                ShareLink(item: exportString) {
                    Label("分享 EQ 报告", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(StudioGlassButtonStyle())
            }
        }
        .padding(14)
        .studioGlassCard()
        .disabled(isNavigationLocked)
    }

    // MARK: - Step 3: Listen (Reference Signal Monitor + Dual Scientific Blind Tests + Next Step)

    private var listenTab: some View {
        VStack(spacing: 12) {
            referenceMonitorCard
            blindTestWorkbenchCard
            nextApplyCard
        }
    }

    private var nextApplyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            StudioCardHeader(
                title: "下一步：应用与复测",
                systemImage: "arrow.right.circle",
                telemetry: "4/4"
            )
            Text(isNavigationLocked
                 ? "盲听或测量进行中，结束当前会话后可前往应用与复测。"
                 : "试听满意后，导出 ParametricEQ.txt 或回到主听位执行带 EQ 复测。")
                .font(.caption)
                .foregroundStyle(isNavigationLocked ? StudioTheme.amber : StudioTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                navigate(to: .report)
            } label: {
                Label("前往应用与复测", systemImage: "arrow.right.circle.fill")
            }
            .buttonStyle(StudioPrimaryButtonStyle())
            .disabled(isNavigationLocked)
        }
        .padding(14)
        .studioGlassCard()
    }

    private var sourceBadge: String {
        switch player.source {
        case .builtin: "内置参考信号"
        case .file: "本地音频"
        }
    }

    private var hasNonZeroEQ: Bool {
        player.gains.contains(where: { abs($0) >= 0.05 })
    }

    private var referenceMonitorCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            StudioCardHeader(
                title: "参考信号试听",
                systemImage: "headphones",
                telemetry: sourceBadge
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(player.title.isEmpty ? "本地参考音频" : player.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                Text(player.message)
                    .font(.caption)
                    .foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            AdaptiveActionRow(spacing: 8) {
                ForEach(AuditionTrack.allCases) { track in
                    let selected = player.source == .builtin(track)
                    Button {
                        player.selectBuiltIn(track)
                    } label: {
                        Text(track.title)
                    }
                    .buttonStyle(StudioGlassButtonStyle(active: selected))
                    .disabled(player.isBlindSessionActive)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }

            if !player.isBlindSessionActive {
                StudioSegmentedControl(
                    options: EQPlan.AuditionMode.allCases,
                    selection: Binding(
                        get: { player.auditionMode },
                        set: player.setAuditionMode
                    ),
                    label: { $0.shortLabel }
                )
            } else {
                Label("盲听中，方案身份已隐藏。请在下方切换试听。", systemImage: "eye.slash")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.accent)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(StudioTheme.activeFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(StudioTheme.activeBorder, lineWidth: 0.8)
                    )
            }

            VStack(spacing: 4) {
                Slider(value: Binding(get: { player.currentTime }, set: { player.seek(to: $0) }),
                       in: 0...max(player.duration, 0.1))
                    .tint(StudioTheme.accent)
                    .frame(minHeight: 44)
                    .disabled(player.isBlindSessionActive)
                    .accessibilityLabel("播放进度")
                    .accessibilityValue("\(formatTime(player.currentTime))，总长 \(formatTime(player.duration))")
                HStack {
                    Text(formatTime(player.currentTime))
                    Spacer()
                    Text(formatTime(player.duration))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(StudioTheme.muted)
            }

            if !player.isBlindSessionActive {
                AdaptiveActionRow(spacing: 8) {
                    Button { player.togglePlayPause() } label: {
                        Label(player.isPlaying ? "暂停试听" : (player.isPaused ? "继续试听" : "开始试听"),
                              systemImage: player.isPlaying ? "pause.fill" : "play.fill")
                    }
                    .buttonStyle(StudioPrimaryButtonStyle())
                    .disabled(!player.canPlay)

                    Button { player.stop() } label: {
                        Label("停止", systemImage: "stop.fill")
                    }
                    .buttonStyle(StudioGlassButtonStyle())
                    .disabled(!player.isPlaying && !player.isPaused)
                }

                AdaptiveActionRow(spacing: 8) {
                    Button { player.setLoop(!player.loop) } label: {
                        Label(player.loop ? "循环：开" : "循环：关", systemImage: "repeat")
                    }
                    .buttonStyle(StudioGlassButtonStyle(active: player.loop))

                    Button { importing = true } label: {
                        Label("导入本地音频", systemImage: "folder")
                    }
                    .buttonStyle(StudioGlassButtonStyle())
                }
            }
        }
        .padding(14)
        .studioGlassCard()
        .disabled(calibration.busy)
    }

    private var blindTestWorkbenchCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let blind = player.blindTest {
                StudioCardHeader(
                    title: "三轮双盲偏好校验",
                    systemImage: "ear.badge.checkmark",
                    telemetry: "第 \(blind.currentRoundNumber) / \(BlindTest.totalRounds) 轮"
                )
                activeABBlindBody(blind)
            } else if let tone = player.toneTest {
                StudioCardHeader(
                    title: "六轮个人音色偏好学习",
                    systemImage: "tuningfork",
                    telemetry: "第 \(tone.currentRoundNumber) / \(TonePreferenceTest.totalRounds) 轮 · \(tone.currentAxis.title)"
                )
                activeToneBlindBody(tone)
            } else {
                StudioCardHeader(
                    title: "双盲对比与偏好学习",
                    systemImage: "ear.badge.checkmark",
                    telemetry: blindMode == .abComparison ? "3 轮校验" : "6 轮学习"
                )
                StudioSegmentedControl(
                    options: BlindMode.allCases,
                    selection: $blindMode,
                    label: { $0.title }
                )

                if blindMode == .abComparison {
                    idleABBlindBody
                } else {
                    idleToneBlindBody
                }
            }
        }
        .padding(14)
        .studioGlassCard()
        .disabled(calibration.busy)
    }

    @ViewBuilder
    private func activeABBlindBody(_ blind: BlindTest) -> some View {
        if blind.isPreparing {
            ProgressView("正在估计同一片段的响度差…").font(.caption)
        } else if blind.isUnavailablePendingChoice {
            Text(blind.levelState.unavailableLevel?.statusSummary ?? "暂时无法估计响度差。")
                .font(.caption).foregroundStyle(StudioTheme.amber)
            Button("使用相同前级余量继续") { player.continueBlindWithoutMatching() }
                .buttonStyle(StudioGlassButtonStyle())
        } else {
            Text(blind.matchedLevel != nil ? "已按片段估计并减小音量差。"
                 : "两段使用相同前级余量，听感音量可能不同。")
                .font(.caption).foregroundStyle(StudioTheme.accent)
        }

        Text("每轮随机排列，从同一位置起播。两段各听至少 0.6 秒后再选偏好。")
            .font(.caption)
            .foregroundStyle(StudioTheme.muted)
            .fixedSize(horizontal: false, vertical: true)

        AdaptiveActionRow(spacing: 8) {
            ForEach(BlindTest.Slot.allCases, id: \.self) { slot in
                let active = blind.activeSlot == slot && player.isPlaying
                let heard = blind.heardSlots.contains(slot)
                Button {
                    player.auditionBlindSlot(slot)
                } label: {
                    Label(heard ? "\(slot.label) · 已听" : "试听 \(slot.label)",
                          systemImage: active ? "speaker.wave.2.fill" : (heard ? "checkmark.circle.fill" : "play.circle"))
                }
                .buttonStyle(StudioGlassButtonStyle(active: active || heard))
            }
        }
        .disabled(!blind.canAudition)

        AdaptiveActionRow(spacing: 8) {
            Button("偏好方案 1") { player.voteBlind(choiceSlot: .first) }
                .buttonStyle(StudioGlassButtonStyle(active: blind.canVote))
            Button("偏好方案 2") { player.voteBlind(choiceSlot: .second) }
                .buttonStyle(StudioGlassButtonStyle(active: blind.canVote))
            Button("无明显差异") { player.voteBlind(choiceSlot: nil) }
                .buttonStyle(StudioGlassButtonStyle())
        }
        .disabled(!blind.canVote)

        Button(role: .destructive) {
            player.cancelBlindTest()
        } label: {
            Label("退出盲听并恢复原模式", systemImage: "xmark.circle")
        }
        .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.amber))
    }

    @ViewBuilder
    private func activeToneBlindBody(_ tone: TonePreferenceTest) -> some View {
        Text("本轮评估「\(tone.currentAxis.title)」，两个方案在相同前级余量下进行 ±1.5 dB 盲听对照。两段各听满 ≥ 0.6 秒后解锁投票。")
            .font(.caption)
            .foregroundStyle(StudioTheme.muted)
            .fixedSize(horizontal: false, vertical: true)

        AdaptiveActionRow(spacing: 8) {
            ForEach(BlindTest.Slot.allCases, id: \.self) { slot in
                let active = tone.activeSlot == slot && player.isPlaying
                let heard = tone.heardSlots.contains(slot)
                Button {
                    player.auditionToneSlot(slot)
                } label: {
                    Label(heard ? "\(slot.label) · 已听" : "试听 \(slot.label)",
                          systemImage: active ? "speaker.wave.2.fill" : (heard ? "checkmark.circle.fill" : "play.circle"))
                }
                .buttonStyle(StudioGlassButtonStyle(active: active || heard))
            }
        }

        AdaptiveActionRow(spacing: 8) {
            Button("偏好方案 1") { player.voteTone(choiceSlot: .first) }
                .buttonStyle(StudioGlassButtonStyle(active: tone.canVote))
            Button("偏好方案 2") { player.voteTone(choiceSlot: .second) }
                .buttonStyle(StudioGlassButtonStyle(active: tone.canVote))
            Button("无明显差异") { player.voteTone(choiceSlot: nil) }
                .buttonStyle(StudioGlassButtonStyle())
        }
        .disabled(!tone.canVote)

        Button(role: .destructive) {
            player.cancelTonePreferenceTest()
        } label: {
            Label("退出偏好测试并恢复原 EQ", systemImage: "xmark.circle")
        }
        .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.amber))
    }

    @ViewBuilder
    private var idleABBlindBody: some View {
        Text("用同一段音频比较原声和校正。开始前会估计响度差，仅在盲听时降低较响一方的音量。")
            .font(.caption)
            .foregroundStyle(StudioTheme.muted)
            .fixedSize(horizontal: false, vertical: true)

        StudioSegmentedControl(
            options: [EQPlan.AuditionMode.full, EQPlan.AuditionMode.bassOnly],
            selection: $blindCompareMode,
            label: { $0 == .full ? "原声 vs 完整方案" : "原声 vs 仅低频" }
        )

        Button {
            player.startBlindTest(compareMode: blindCompareMode)
        } label: {
            Label("开始三轮盲听", systemImage: "shuffle")
        }
        .buttonStyle(StudioGlassButtonStyle(active: hasNonZeroEQ && player.canPlay))
        .disabled(!hasNonZeroEQ || !player.canPlay)

        if !hasNonZeroEQ {
            Text("当前十段增益全为 0 dB，请先完成测量或在「方案」调整后再开始盲听。")
                .font(.caption2)
                .foregroundStyle(StudioTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }

        if let result = player.lastBlindResult {
            VStack(alignment: .leading, spacing: 6) {
                Text("最近一次三轮盲听统计").font(.caption.bold()).foregroundStyle(StudioTheme.accent)
                Text(result.resultHeadline).font(.subheadline.weight(.semibold).monospacedDigit())
                Text(result.conclusion).font(.caption).foregroundStyle(StudioTheme.muted)
                if let summary = result.resultLevelSummary {
                    Text(summary).font(.caption2).foregroundStyle(StudioTheme.muted)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioTheme.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(StudioTheme.activeBorder, lineWidth: 0.8)
            )
        }
    }

    @ViewBuilder
    private var idleToneBlindBody: some View {
        Text("交替对比 3 轮低频量感（63–250 Hz）与 3 轮高频明暗（4–8 kHz），仅在形成一致倾向时输出保守音色微调（不提升 31 Hz / 16 kHz）。")
            .font(.caption)
            .foregroundStyle(StudioTheme.muted)
            .fixedSize(horizontal: false, vertical: true)

        Button {
            player.startTonePreferenceTest()
        } label: {
            Label("开始六轮个人音色偏好学习", systemImage: "tuningfork")
        }
        .buttonStyle(StudioGlassButtonStyle(active: player.canPlay))
        .disabled(!player.canPlay)

        if let toneResult = player.lastToneResult {
            VStack(alignment: .leading, spacing: 8) {
                Text("最近一次六轮偏好学习结论").font(.caption.bold()).foregroundStyle(StudioTheme.accent)
                Text(toneResult.summary).font(.caption).foregroundStyle(.primary)
                if toneResult.bassDeltaDB != 0 || toneResult.trebleDeltaDB != 0 {
                    Button {
                        player.applyTonePreference(toneResult.bandDeltas)
                    } label: {
                        Label("叠加学到的音色偏好", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(StudioGlassButtonStyle(active: true))
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioTheme.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(StudioTheme.activeBorder, lineWidth: 0.8)
            )
        }
    }

    // MARK: - Step 4: Apply & Retest

    private var reportTab: some View {
        let exportReferenceRate = (player.measurement ?? player.verification?.reference).map { Double($0.rate) }
        let hasExportPayload = AcousticSummary.parametricEQPayload(
            gains: player.gains,
            referenceSampleRate: exportReferenceRate
        ) != nil
        return VStack(spacing: 12) {
            #if AUTOEQ_MEDIA_OUTPUT
            mediaOutputCard
            #else
            if #available(iOS 27.0, *) {
                bluetoothTransferCard
            } else {
                Text("本版校正作用于应用内播放与复测。其他播放器可使用下方导出功能。")
                    .font(.caption).foregroundStyle(StudioTheme.muted)
            }
            #endif
            ExternalEQCard(
                gains: player.gains,
                referenceSampleRate: exportReferenceRate,
                canExport: !isNavigationLocked,
                onOpenTune: { navigate(to: .tune) },
                onOpenPresets: { presets = true }
            )

            if let report = player.report {
                if player.output?.isBluetooth == true && player.measurement != nil {
                    retestCard
                }

                MeasurementCard(
                    report: report,
                    verification: player.verification,
                    speakerName: player.output?.name,
                    preampDB: player.preampDB,
                    predictedDB: player.predictedRelativeDB,
                    spatial: player.spatial,
                    profile: player.targetProfile,
                    currentGains: player.gains,
                    residualProposal: player.residualProposal,
                    repeatability: player.mainSeatRepeatability,
                    onApplyRefinement: { confirmRefinement = true }
                )
            } else {
                if hasNonZeroEQ {
                    manualSummaryShareCard
                }

                VStack(alignment: .leading, spacing: 10) {
                    StudioCardHeader(
                        title: "声学报告与带 EQ 复测",
                        systemImage: "chart.xyaxis.line",
                        telemetry: "0 / 3 点",
                        telemetryColor: StudioTheme.muted
                    )
                    Text("完成主听位扫频后，这里会展示实测/复测对比图、分段 RMS 与残差微调。未测量也可直接手动调音或导出当前参数。")
                        .font(.caption)
                        .foregroundStyle(StudioTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)

                    Button {
                        navigate(to: .measure)
                    } label: {
                        Label("前往测量主听位", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .buttonStyle(StudioPrimaryButtonStyle())
                    .disabled(isNavigationLocked)

                    if hasExportPayload {
                        Button {
                            navigate(to: .tune)
                        } label: {
                            Label("前往「方案」手动调音", systemImage: "slider.horizontal.3")
                        }
                        .buttonStyle(StudioGlassButtonStyle())
                        .disabled(isNavigationLocked)
                    }
                }
                .padding(14)
                .studioGlassCard()
            }
        }
    }

    #if !AUTOEQ_MEDIA_OUTPUT
    private var bluetoothTransferCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            StudioCardHeader(title: "用当前音箱播放其他 App", systemImage: "hifispeaker.2",
                             telemetry: "需授权组件", telemetryColor: StudioTheme.amber)
            Text("普通版本身只处理应用内音频。跨 App 试验需要另装已授权的「AutoEQ 接收端」和「AutoEQ 输出组件」。")
                .font(.caption).foregroundStyle(StudioTheme.muted)
            if let output = player.output, output.isBluetooth, !output.id.isEmpty, hasNonZeroEQ {
                Text("保持「\(output.name)」连接。复制后，5 分钟内在接收端的「应用」页粘贴。只传十段参数和临时设备校验值。")
                    .font(.caption).foregroundStyle(StudioTheme.muted)
                Button {
                    guard !isNavigationLocked else { return }
                    player.refreshOutput()
                    guard player.output == output else {
                        transferNotice = "输出已变更，请重新确认音箱。"
                        return
                    }
                    do {
                        let now = Date()
                        let text = try BluetoothTransfer.copyText(gains: player.gains, outputID: output.id,
                                                                  bluetooth: output.isBluetooth, now: now)
                        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]],
                            options: [.localOnly: true, .expirationDate: now.addingTimeInterval(BluetoothTransfer.lifetime)])
                        transferNotice = "已复制到本机剪贴板。此操作不会启动系统播放。"
                    } catch {
                        transferNotice = error.localizedDescription
                    }
                } label: {
                    Label("复制到 AutoEQ 接收端", systemImage: "doc.on.doc")
                }
                .buttonStyle(StudioGlassButtonStyle(active: true))
                .disabled(isNavigationLocked)
            } else {
                Text("连接目标蓝牙音箱并调音后，可在这里复制方案。")
                    .font(.caption).foregroundStyle(StudioTheme.muted)
            }
            if let transferNotice {
                Text(transferNotice).font(.caption).foregroundStyle(StudioTheme.accent)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(14)
        .studioGlassCard()
    }
    #endif

    #if AUTOEQ_MEDIA_OUTPUT
    // MARK: - iOS 27 Media Output Entry

    private var transferControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            AdaptiveActionRow {
                Text("从普通版接收方案").font(.subheadline.bold())
                PasteButton(payloadType: String.self) { values in
                    guard !isNavigationLocked, mediaRequest == nil else { return }
                    player.refreshOutput()
                    transferPreview = nil
                    do {
                        guard values.count == 1, let text = values.first else { throw BluetoothTransfer.Issue.invalid }
                        transferPreview = try BluetoothTransfer.preview(text, outputID: player.output?.id,
                                                                       bluetooth: player.output?.isBluetooth == true)
                        transferNotice = nil
                    } catch {
                        transferNotice = error.localizedDescription
                    }
                }
                .disabled(isNavigationLocked)
            }
            if let transferNotice {
                Text(transferNotice).font(.caption).foregroundStyle(StudioTheme.amber)
            }
            if let plan = transferPreview, let output = player.output {
                Text("普通版 · \(output.name) · 仅本次接收，不覆盖本机测量")
                    .font(.caption.bold())
                Text(transferBandSummary(plan)).font(.caption.monospacedDigit()).foregroundStyle(StudioTheme.muted)
                AdaptiveActionRow {
                    Button("使用粘贴的方案") { requestMediaOutput(transferred: plan) }
                        .buttonStyle(StudioGlassButtonStyle(active: true))
                    Button("取消") { transferPreview = nil }
                        .buttonStyle(StudioGlassButtonStyle())
                }
                .disabled(isNavigationLocked)
            }
        }
    }

    private func transferBandSummary(_ plan: BluetoothTransfer) -> String {
        let bands = zip(EQPlan.centers, plan.gains).map { frequency, gain in
            String(format: "%d Hz %+.1f", Int(frequency), gain)
        }.joined(separator: "  ·  ")
        let trim = EQPlan(gains: plan.gains, sampleRate: 48_000).preampDB
        return String(format: "前级 %.1f dB\n", trim) + bands + "（dB）"
    }

    private var eqReferenceRate: Double? {
        (player.measurement ?? player.verification?.reference).map { Double($0.rate) }
    }

    private var hasValidEQ: Bool {
        AcousticSummary.parametricEQPayload(gains: player.gains, referenceSampleRate: eqReferenceRate) != nil
    }

    /// nil 表示可以打开接收面板；否则为需要用户处理的简短提示。
    private var mediaOutputGuidance: String? {
        if player.isBlindSessionActive { return "盲听进行中，请先结束盲听。" }
        if calibration.busy { return "测量进行中，请等待完成或先中止。" }
        guard let output = player.output, output.isBluetooth, !output.id.isEmpty else {
            return "请先连接并选择蓝牙音箱（A2DP）作为当前输出。"
        }
        if !hasValidEQ { return "尚无可用的校正：请先测量并「一键调音」，或在「方案」调整十段增益。" }
        return nil
    }

    private var mediaOutputCard: some View {
        let guidance = mediaOutputGuidance
        let output = player.output
        return VStack(alignment: .leading, spacing: 10) {
            StudioCardHeader(
                title: "跨 App 蓝牙输出",
                systemImage: "hifispeaker.and.homepodmini",
                telemetry: guidance == nil ? "可配置" : "待选择",
                telemetryColor: guidance == nil ? StudioTheme.accent : StudioTheme.amber
            )
            Text("需要已授权的「AutoEQ 输出组件」，同机蓝牙回送待实测。")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(StudioTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
            transferControls
            Divider()
            if let output, output.isBluetooth {
                Text("接收端本地方案将绑定当前蓝牙输出「\(output.name)」与完整十段 EQ（含匹配预衰减）。进入面板后需手动点「开启系统音频接收」，再在控制中心选择 AutoEQ。")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let guidance {
                Text(guidance)
                    .font(.caption)
                    .foregroundStyle(StudioTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
                if output?.isBluetooth != true {
                    bluetoothRoutePickerBar
                } else if !hasValidEQ && !player.isBlindSessionActive && !calibration.busy {
                    AdaptiveActionRow(spacing: 8) {
                        Button { navigate(to: .measure) } label: {
                            Label("前往测量", systemImage: "dot.radiowaves.left.and.right")
                        }
                        .buttonStyle(StudioGlassButtonStyle(active: true))
                        .disabled(isNavigationLocked)
                        Button { navigate(to: .tune) } label: {
                            Label("前往方案", systemImage: "slider.horizontal.3")
                        }
                        .buttonStyle(StudioGlassButtonStyle())
                        .disabled(isNavigationLocked)
                    }
                }
            }
            Button {
                requestMediaOutput()
            } label: {
                Label("使用接收端本地方案", systemImage: "hifispeaker.2.fill")
            }
            .buttonStyle(StudioPrimaryButtonStyle())
            .disabled(guidance != nil || transferPreview != nil)

            if let mediaNotice {
                Text(mediaNotice)
                    .font(.caption)
                    .foregroundStyle(StudioTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("只处理系统交付的兼容媒体音频。避免叠加外部 EQ，复测前请停止接收并切回物理音箱。")
                .font(.caption2)
                .foregroundStyle(StudioTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .studioGlassCard()
    }

    private func requestMediaOutput(transferred: BluetoothTransfer? = nil) {
        guard mediaRequest == nil, !isNavigationLocked else { return }
        guard !presets, !importing, pendingMeasure == nil, !confirmAutoTune,
              !confirmReset, !confirmRefinement else { return }
        mediaNotice = nil
        // 先停止底噪、自身播放器与冲突会话，再刷新输出。
        ambientMeter.stop()
        player.stop()
        let gainsBefore = player.gains
        let outputBefore = player.output?.id
        player.refreshOutput()
        if let transferred {
            defer { transferPreview = nil }
            do {
                guard let output = player.output else { throw BluetoothTransfer.Issue.bluetooth }
                try transferred.validate(outputID: output.id, bluetooth: output.isBluetooth)
                guard outputBefore == output.id else { throw BluetoothTransfer.Issue.mismatch }
                transferNotice = nil
                mediaRequest = MediaOutputRequest(gains: transferred.gains,
                                                  outputID: output.id, outputName: output.name)
            } catch {
                transferNotice = error.localizedDescription
            }
            return
        }
        if gainsBefore.contains(where: { abs($0) >= 0.05 }),
           !player.gains.contains(where: { abs($0) >= 0.05 }) {
            mediaNotice = "输出设备已变化，原校正方案已失效，请重新测量或载入预设。"
            return
        }
        if let outputBefore, let now = player.output?.id, outputBefore != now {
            mediaNotice = "输出设备已变化，请核对当前蓝牙音箱后再试。"
            return
        }
        if let guidance = mediaOutputGuidance {
            mediaNotice = guidance
            return
        }
        guard let output = player.output else { return }
        mediaRequest = MediaOutputRequest(gains: player.gains,
                                          outputID: output.id,
                                          outputName: output.name)
    }

    private func handleMediaOutputDismiss() {
        // 面板已完全退出（其自身已停止并释放会话），此时再恢复本应用输出状态。
        player.prepare()
        mediaNotice = "已退出接收。复测或应用内试听前，请确认已切回物理蓝牙音箱，且未叠加外部 EQ。"
    }
    #endif

    private var manualSummaryShareCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            StudioCardHeader(
                title: "当前手动均衡配置",
                systemImage: "doc.text",
                telemetry: String(format: "前级余量 %.1f dB", player.preampDB)
            )
            AdaptiveActionRow(spacing: 8) {
                Button {
                    UIPasteboard.general.string = exportString
                    copiedEQ = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        copiedEQ = false
                    }
                } label: {
                    Label(copiedEQ ? "已复制参数" : "复制 EQ 参数",
                          systemImage: copiedEQ ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(StudioGlassButtonStyle(active: copiedEQ))

                ShareLink(item: exportString) {
                    Label("分享 EQ 报告", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(StudioGlassButtonStyle())
            }
        }
        .padding(14)
        .studioGlassCard()
        .disabled(isNavigationLocked)
    }

    private var retestCard: some View {
        let needsFullMode = player.auditionMode != .full
        let guidance: String = {
            if player.isBlindSessionActive {
                return "盲听进行中，请先结束盲听会话再执行带 EQ 复测。"
            }
            if needsFullMode {
                return "当前为「\(player.auditionMode.shortLabel)」，带 EQ 复测仅在本机「B 完整」方案下可用，请先切到完整方案。"
            }
            return "保持主听位、朝向与音量不变，用本机完整方案重放扫频。复测前请先退出外部 EQ 并选回物理音箱，避免二次校正。"
        }()

        return VStack(alignment: .leading, spacing: 10) {
            StudioCardHeader(
                title: "带 EQ 复测",
                systemImage: "checkmark.seal",
                telemetry: player.verification != nil ? "已复测" : "待复测"
            )
            Text(guidance)
                .font(.caption)
                .foregroundStyle(needsFullMode || player.isBlindSessionActive ? StudioTheme.amber : StudioTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            if needsFullMode {
                Button {
                    player.setAuditionMode(.full)
                } label: {
                    Label("切到完整方案", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(StudioGlassButtonStyle(active: true))
                .disabled(isNavigationLocked)
            }

            Button {
                requestMeasure(role: .verify, label: "主听位")
            } label: {
                Label("执行带当前 EQ 复测", systemImage: "waveform.badge.checkmark")
            }
            .buttonStyle(StudioPrimaryButtonStyle())
            .disabled(!canRetest)

            if let rep = player.mainSeatRepeatability {
                Text(String(format: "已记录主听位原声再测（共同可信 %d/10 段 · 原声波动 RMS %.2f dB），不替代带 EQ 复测。",
                            rep.included.count, rep.rmsDB))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(StudioTheme.sky)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                requestMeasure(role: .repeatMain, label: "主听位")
            } label: {
                Label(player.repeatMeasurement == nil ? "主听位原声再测（可选）" : "重做主听位原声再测",
                      systemImage: "arrow.triangle.2.circlepath")
            }
            .buttonStyle(StudioGlassButtonStyle())
            .disabled(!canRepeatMain)
        }
        .padding(14)
        .studioGlassCard()
    }

    // MARK: - Helpers

    private var exportString: String {
        AcousticSummary.exportText(gains: player.gains,
                                   preampDB: player.preampDB,
                                   speakerName: player.output?.name,
                                   report: player.report,
                                   verification: player.verification,
                                   predictedDB: player.predictedRelativeDB,
                                   spatial: player.spatial,
                                   profile: player.targetProfile,
                                   repeatability: player.mainSeatRepeatability)
    }

    private func formatTime(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        return String(format: "%d:%02d", clamped / 60, clamped % 60)
    }

    private func requestMeasure(role: LocalPlayer.MeasurementRole, label: String) {
        guard !isNavigationLocked else { return }
        ambientMeter.stop()
        player.refreshOutput()
        guard let output = player.output, output.isBluetooth else { return }
        if role == .verify {
            guard player.canStartVerification else { return }
        } else if role == .repeatMain {
            guard player.canStartRepeatMain else { return }
        }
        pendingMeasure = PendingMeasurement(output: output, role: role, pointLabel: label)
    }

    private var measureAlertTitle: String {
        guard let req = pendingMeasure else { return "确认测量" }
        switch req.role {
        case .main: return "确认测量主听位？"
        case .repeatMain: return "确认主听位原声再测？"
        case .extraPoint: return "确认补测\(req.pointLabel)？"
        case .verify: return "确认带当前 EQ 复测？"
        }
    }

    private func measureAlertMessage(for req: PendingMeasurement) -> String {
        let base = "将从「\(req.output.name)」播放约 4 秒对数正弦扫频。请确认这是外放音箱，摘下耳机，在日常听音位置从较低音量开始。"
        switch req.role {
        case .main:
            return base + "将手机稳固置于主听位耳朵高度；测量成功会替换原有测点。"
        case .repeatMain:
            return base + "请保持手机原位、朝向和系统音量不变；本次不叠加 EQ（仍播放原声扫频），仅用于评估主听位原声波动，不算空间补测，也不会修改当前参数或替代带 EQ 复测。"
        case .extraPoint:
            let move = req.pointLabel == "左侧测点" ? "向左移动 15–20 cm" : "回到中心后再向右移动 15–20 cm"
            return base + "请保持原系统音量不变，面向音箱将手机\(move)后开始补测。"
        case .verify:
            return base + "请保持与主听位相同的位置、朝向与系统音量，复测不会覆盖当前参数。"
        }
    }

    private func executeMeasure(_ req: PendingMeasurement) {
        guard !isNavigationLocked else { return }
        player.refreshOutput()
        guard let output = player.output, output.isBluetooth, output.id == req.output.id else { return }
        if req.role == .verify {
            guard player.canStartVerification else { return }
        } else if req.role == .repeatMain {
            guard player.canStartRepeatMain else { return }
        }
        ambientMeter.stop()
        player.cancelAllBlindSessions(silent: true)
        player.stop()
        let correction: [Float]? = req.role == .verify ? player.gains : nil
        let ref: SpeakerTake? = req.role == .main ? nil : player.measurement
        calibration.start(outputID: output.id,
                          correction: correction,
                          mode: player.auditionMode,
                          reference: ref) { result in
            player.apply(result, outputID: output.id, role: req.role)
            if req.role == .verify && player.verification != nil {
                tab = .report
            }
        }
    }

    private func bandRow(_ i: Int) -> some View {
        let f = player.frequencies[i]
        let available = i != 9 || player.topBandAvailable
        let activeInMode = available && (player.auditionMode == .full || (player.auditionMode == .bassOnly && f <= EQPlan.bassCeilingHz))
        let freqText = f >= 1000 ? "\(Int(f / 1000)) kHz" : "\(Int(f)) Hz"
        let gainText = !available ? "停用" : String(format: "%+.1f dB", player.gains[i])
        let freqLabel = Text(freqText)
            .fontWeight(.medium)
            .fixedSize(horizontal: true, vertical: false)
        let gainLabel = Text(gainText)
            .foregroundStyle(!available ? StudioTheme.amber : (activeInMode ? StudioTheme.accent : StudioTheme.muted))
            .fixedSize(horizontal: true, vertical: false)
        let slider = Slider(value: Binding(get: { player.gains[i] }, set: { player.setBand(i, $0) }),
                            in: -6...6, step: 0.1)
            .tint(activeInMode ? StudioTheme.accent : StudioTheme.muted)
            .frame(minHeight: 44)
            .accessibilityLabel(freqText)
            .accessibilityValue(gainText)

        let twoLine = VStack(alignment: .leading, spacing: 2) {
            HStack {
                freqLabel
                Spacer()
                gainLabel
            }
            .accessibilityHidden(true)
            slider
        }
        let threeLine = VStack(alignment: .leading, spacing: 2) {
            VStack(alignment: .leading, spacing: 2) {
                freqLabel
                gainLabel
            }
            .accessibilityHidden(true)
            slider
        }

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                ViewThatFits(in: .horizontal) {
                    twoLine
                    threeLine
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        freqLabel
                            .frame(minWidth: 50, alignment: .leading)
                            .accessibilityHidden(true)
                        slider
                            .frame(minWidth: 140)
                        gainLabel
                            .frame(minWidth: 62, alignment: .trailing)
                            .accessibilityHidden(true)
                    }
                    twoLine
                    threeLine
                }
            }
        }
        .font(.caption.monospacedDigit())
        .disabled(!activeInMode)
        .opacity(activeInMode ? 1 : 0.42)
    }
}

// MARK: - Step 2 Interactive Frequency Response Chart Subviews

private struct LiveResponseChartCard: View {
    struct BandPoint: Identifiable {
        let id: Int
        let hz: Double
        let logHz: Double
        let targetDB: Double
        let measuredDB: Double?
        let predictedDB: Double?
        let gainDB: Double?
        let trusted: Bool
    }

    struct TransferPoint: Identifiable {
        let id: Int
        let logHz: Double
        let db: Double
    }

    struct TrustedSegment: Identifiable {
        let id: Int
        let points: [BandPoint]
    }

    let report: SpeakerProbe.Report?
    let plan: EQPlan
    let mode: EQPlan.AuditionMode
    let targetProfile: TargetProfile
    let preampDB: Float

    @State private var rawSelectedLogHz: Double?
    @State private var pinnedIndex: Int?

    private static let bands = SpeakerProbe.bands
    private static let logBands = SpeakerProbe.bands.map { log2($0) }
    private static let minLogHz = log2(31.0)
    private static let maxLogHz = log2(16_000.0)
    private static let xDomain: ClosedRange<Double> = (minLogHz - 0.35)...(maxLogHz + 0.55)

    private var bandPoints: [BandPoint] {
        let targetVals = report?.targetDB ?? targetProfile.targetDB(for: Self.bands)
        let predictedVals = report.map { plan.predictedRelativeDB(from: $0, mode: mode) }
        return Self.bands.indices.map { i in
            let hz = Self.bands[i]
            let target = targetVals.indices.contains(i) ? targetVals[i] : 0.0
            let isTrusted = report.map { $0.trusted.indices.contains(i) && $0.trusted[i] } ?? false
            let measured: Double? = {
                guard let report, isTrusted, report.relativeDB.indices.contains(i) else { return nil }
                return report.relativeDB[i]
            }()
            let predicted: Double? = {
                guard isTrusted, let predictedVals, predictedVals.indices.contains(i) else { return nil }
                return predictedVals[i]
            }()
            let gain: Double? = {
                guard plan.active.indices.contains(i), plan.active[i] else { return nil }
                return plan.responseDB(at: hz, mode: mode)
            }()
            return BandPoint(
                id: i,
                hz: hz,
                logHz: Self.logBands[i],
                targetDB: target,
                measuredDB: measured,
                predictedDB: predicted,
                gainDB: gain,
                trusted: isTrusted
            )
        }
    }

    private var trustedSegments: [TrustedSegment] {
        guard report != nil else { return [] }
        var segments: [TrustedSegment] = []
        var current: [BandPoint] = []
        for pt in bandPoints {
            if pt.trusted, pt.measuredDB != nil {
                current.append(pt)
            } else if !current.isEmpty {
                segments.append(TrustedSegment(id: segments.count, points: current))
                current = []
            }
        }
        if !current.isEmpty {
            segments.append(TrustedSegment(id: segments.count, points: current))
        }
        return segments
    }

    private var transferPoints: [TransferPoint] {
        guard report == nil else { return [] }
        let samples = 48
        let lo = Self.minLogHz
        let hi = Self.maxLogHz
        return (0...samples).map { idx in
            let frac = Double(idx) / Double(samples)
            let logHz = lo + (hi - lo) * frac
            let hz = pow(2.0, logHz)
            return TransferPoint(id: idx, logHz: logHz, db: plan.responseDB(at: hz, mode: mode))
        }
    }

    private var yDomain: ClosedRange<Double> {
        var vals = bandPoints.map(\.targetDB)
        if report != nil {
            for pt in bandPoints where pt.trusted {
                if let m = pt.measuredDB { vals.append(m) }
                if let p = pt.predictedDB { vals.append(p) }
            }
        } else {
            vals.append(contentsOf: transferPoints.map(\.db))
        }
        let lo = min(-6.0, floor((vals.min() ?? -6.0) - 2.0))
        let hi = max(6.0, ceil((vals.max() ?? 6.0) + 2.0))
        return lo...hi
    }

    private var activeIndex: Int? {
        snappedBandIndex(for: rawSelectedLogHz) ?? pinnedIndex
    }

    private func snappedBandIndex(for logHz: Double?) -> Int? {
        guard let logHz, logHz.isFinite else { return nil }
        let clamped = min(max(logHz, Self.minLogHz), Self.maxLogHz)
        return Self.logBands.indices.min(by: {
            abs(Self.logBands[$0] - clamped) < abs(Self.logBands[$1] - clamped)
        })
    }

    private var selectedPoint: BandPoint? {
        guard let idx = activeIndex, bandPoints.indices.contains(idx) else { return nil }
        return bandPoints[idx]
    }

    private var chartAccessibilityValue: String {
        if let pt = selectedPoint {
            let f = Self.hzLabel(pt.hz)
            let target = Self.dbLabel(pt.targetDB)
            if report != nil {
                let m = pt.measuredDB.map(Self.dbLabel) ?? "不可信或缺失"
                let p = pt.predictedDB.map(Self.dbLabel) ?? "不可信或缺失"
                return "\(f)，目标 \(target)，实测 \(m)，预计 \(p)"
            } else {
                let g = pt.gainDB.map(Self.dbLabel) ?? "停用"
                return "\(f)，目标 \(target)，实测缺失，当前均衡增益 \(g)"
            }
        }
        return report != nil
            ? "十段实测与预计频响曲线，当前模式 \(mode.shortLabel)，上下轻扫可逐段朗读各频点数值"
            : "目标曲线与十段均衡传递响应，当前模式 \(mode.shortLabel)，上下轻扫可逐段朗读各频点数值"
    }

    var body: some View {
        let points = bandPoints
        let segments = trustedSegments
        let transfer = transferPoints
        let selected = selectedPoint

        VStack(alignment: .leading, spacing: 10) {
            StudioCardHeader(
                title: report != nil ? "实时频响与预计曲线" : "目标曲线与均衡响应",
                systemImage: "waveform.path.ecg",
                telemetry: mode.shortLabel
            )

            LiveResponseReadoutBar(
                point: selected,
                hasReport: report != nil,
                preampDB: preampDB,
                onClear: pinnedIndex != nil ? {
                    pinnedIndex = nil
                    rawSelectedLogHz = nil
                } : nil
            )

            LiveResponseChartCanvas(
                points: points,
                trustedSegments: segments,
                transferPoints: transfer,
                hasReport: report != nil,
                selectedPoint: selected,
                xDomain: Self.xDomain,
                yDomain: yDomain,
                rawSelectedLogHz: $rawSelectedLogHz
            )
            .onChange(of: rawSelectedLogHz) { _, next in
                if let snapped = snappedBandIndex(for: next) {
                    pinnedIndex = snapped
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("频响曲线图")
            .accessibilityValue(chartAccessibilityValue)
            .accessibilityAdjustableAction { direction in
                let maxIdx = Self.bands.count - 1
                switch direction {
                case .increment:
                    pinnedIndex = min(maxIdx, (pinnedIndex ?? -1) + 1)
                case .decrement:
                    pinnedIndex = max(0, (pinnedIndex ?? maxIdx) - 1)
                @unknown default:
                    break
                }
            }

            LiveResponseLegendRow(hasReport: report != nil, preampDB: preampDB)
        }
        .padding(14)
        .studioGlassCard()
    }

    static func hzLabel(_ hz: Double) -> String {
        hz >= 1000 ? "\(Int(hz / 1000)) kHz" : "\(Int(hz)) Hz"
    }

    static func dbLabel(_ value: Double) -> String {
        String(format: "%+.1f dB", value)
    }
}

private struct LiveResponseReadoutBar: View {
    let point: LiveResponseChartCard.BandPoint?
    let hasReport: Bool
    let preampDB: Float
    let onClear: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let point {
                HStack(spacing: 8) {
                    Text(LiveResponseChartCard.hzLabel(point.hz))
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(StudioTheme.accent)
                    if hasReport && !point.trusted {
                        Text("不可信 / 缺测")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(StudioTheme.amber)
                    }
                    Spacer(minLength: 4)
                    if let onClear {
                        Button(action: onClear) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(StudioTheme.muted)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(StudioInstantTapButtonStyle())
                        .accessibilityLabel("清除频点选中")
                    }
                }

                let cols = dynamicTypeSize.isAccessibilitySize
                    ? [GridItem(.flexible()), GridItem(.flexible())]
                    : [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]

                LazyVGrid(columns: cols, alignment: .leading, spacing: 6) {
                    metricCell(title: "目标",
                               value: LiveResponseChartCard.dbLabel(point.targetDB),
                               color: StudioTheme.amber)
                    metricCell(title: "实测",
                               value: point.measuredDB.map(LiveResponseChartCard.dbLabel) ?? "—",
                               color: point.measuredDB != nil ? .primary : StudioTheme.muted)
                    if hasReport {
                        metricCell(title: "预计",
                                   value: point.predictedDB.map(LiveResponseChartCard.dbLabel) ?? "—",
                                   color: point.predictedDB != nil ? StudioTheme.accent : StudioTheme.muted)
                        metricCell(title: "增益",
                                   value: point.gainDB.map(LiveResponseChartCard.dbLabel) ?? "—",
                                   color: StudioTheme.sky)
                    } else {
                        metricCell(title: "预计",
                                   value: "—",
                                   color: StudioTheme.muted)
                        metricCell(title: "增益",
                                   value: point.gainDB.map(LiveResponseChartCard.dbLabel) ?? "—",
                                   color: StudioTheme.accent)
                    }
                }
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "hand.point.up.left")
                        .font(.caption2)
                        .foregroundStyle(StudioTheme.accent)
                    Text("轻点或滑动查看各频段数值")
                        .font(.caption2)
                        .foregroundStyle(StudioTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioTheme.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(point != nil ? StudioTheme.activeBorder : StudioTheme.divider, lineWidth: 0.9)
        )
    }

    private func metricCell(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(StudioTheme.muted)
            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct LiveResponseChartCanvas: View {
    let points: [LiveResponseChartCard.BandPoint]
    let trustedSegments: [LiveResponseChartCard.TrustedSegment]
    let transferPoints: [LiveResponseChartCard.TransferPoint]
    let hasReport: Bool
    let selectedPoint: LiveResponseChartCard.BandPoint?
    let xDomain: ClosedRange<Double>
    let yDomain: ClosedRange<Double>
    @Binding var rawSelectedLogHz: Double?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var xAxisFrequencies: [Double] {
        dynamicTypeSize.isAccessibilitySize
            ? [31.0, 250, 2000, 16000]
            : [31.0, 125, 500, 2000, 8000, 16000]
    }

    var body: some View {
        Chart {
            zeroAndTargetMarks
            if hasReport {
                measuredMarks
            } else {
                manualMarks
            }
            selectionMarks
        }
        .chartXScale(domain: xDomain)
        .chartYScale(domain: yDomain)
        .chartXSelection(value: $rawSelectedLogHz)
        .chartPlotStyle { plot in
            plot.clipped()
        }
        .chartYAxis {
            AxisMarks(position: .trailing) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(StudioTheme.divider.opacity(0.75))
                AxisValueLabel()
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(StudioTheme.muted)
            }
        }
        .chartXAxis {
            AxisMarks(values: xAxisFrequencies.map { log2($0) }) { v in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(StudioTheme.divider.opacity(0.75))
                AxisValueLabel(anchor: .top) {
                    if let x = v.as(Double.self) {
                        let hz = Int(pow(2.0, x).rounded())
                        Text(hz >= 1000 ? "\(hz / 1000)k" : "\(hz)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(StudioTheme.muted)
                            .fixedSize()
                    }
                }
            }
        }
        .frame(height: 158)
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(StudioTheme.plotWell, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(StudioTheme.divider, lineWidth: 0.9)
                .allowsHitTesting(false)
        )
    }

    @ChartContentBuilder
    private var zeroAndTargetMarks: some ChartContent {
        RuleMark(y: .value("0 dB", 0.0))
            .foregroundStyle(StudioTheme.border.opacity(0.65))
            .lineStyle(StrokeStyle(lineWidth: 0.9, dash: [4, 4]))

        ForEach(points) { pt in
            LineMark(
                x: .value("频率", pt.logHz),
                y: .value("目标", pt.targetDB),
                series: .value("系列", "目标")
            )
            .foregroundStyle(StudioTheme.amber.opacity(0.90))
            .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
        }
    }

    @ChartContentBuilder
    private var measuredMarks: some ChartContent {
        ForEach(trustedSegments) { seg in
            ForEach(seg.points) { pt in
                if let measured = pt.measuredDB {
                    LineMark(
                        x: .value("频率", pt.logHz),
                        y: .value("实测", measured),
                        series: .value("系列", "实测-\(seg.id)")
                    )
                    .foregroundStyle(StudioTheme.muted.opacity(0.85))
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                }
            }
        }
        ForEach(trustedSegments) { seg in
            ForEach(seg.points) { pt in
                if let predicted = pt.predictedDB {
                    LineMark(
                        x: .value("频率", pt.logHz),
                        y: .value("预计", predicted),
                        series: .value("系列", "预计-\(seg.id)")
                    )
                    .foregroundStyle(StudioTheme.accent)
                    .lineStyle(StrokeStyle(lineWidth: 2.2))
                }
            }
        }
        ForEach(points) { pt in
            if let measured = pt.measuredDB {
                PointMark(x: .value("频率", pt.logHz), y: .value("实测", measured))
                    .foregroundStyle(StudioTheme.muted)
                    .symbolSize(24)
            }
            if let predicted = pt.predictedDB {
                PointMark(x: .value("频率", pt.logHz), y: .value("预计", predicted))
                    .foregroundStyle(StudioTheme.accent)
                    .symbolSize(34)
            }
        }
    }

    @ChartContentBuilder
    private var manualMarks: some ChartContent {
        ForEach(transferPoints) { pt in
            AreaMark(
                x: .value("频率", pt.logHz),
                yStart: .value("基准", 0.0),
                yEnd: .value("增益", pt.db),
                series: .value("系列", "增益面")
            )
            .foregroundStyle(
                LinearGradient(
                    colors: [StudioTheme.accent.opacity(0.20), StudioTheme.accent.opacity(0.02)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        ForEach(transferPoints) { pt in
            LineMark(
                x: .value("频率", pt.logHz),
                y: .value("增益", pt.db),
                series: .value("系列", "增益线")
            )
            .foregroundStyle(StudioTheme.accent)
            .lineStyle(StrokeStyle(lineWidth: 2.1, lineCap: .round))
        }
        ForEach(points) { pt in
            if let gain = pt.gainDB {
                PointMark(x: .value("频率", pt.logHz), y: .value("增益", gain))
                    .foregroundStyle(StudioTheme.accent)
                    .symbolSize(26)
            }
        }
    }

    @ChartContentBuilder
    private var selectionMarks: some ChartContent {
        if let sel = selectedPoint {
            RuleMark(x: .value("选中频率", sel.logHz))
                .foregroundStyle(StudioTheme.accent.opacity(0.85))
                .lineStyle(StrokeStyle(lineWidth: 1.2, dash: [3, 2]))

            PointMark(x: .value("频率", sel.logHz), y: .value("目标", sel.targetDB))
                .foregroundStyle(StudioTheme.amber)
                .symbol(.diamond)
                .symbolSize(64)

            if hasReport {
                if let measured = sel.measuredDB {
                    PointMark(x: .value("频率", sel.logHz), y: .value("实测", measured))
                        .foregroundStyle(.white)
                        .symbolSize(54)
                }
                if let predicted = sel.predictedDB {
                    PointMark(x: .value("频率", sel.logHz), y: .value("预计", predicted))
                        .foregroundStyle(StudioTheme.accent)
                        .symbolSize(76)
                }
            } else if let gain = sel.gainDB {
                PointMark(x: .value("频率", sel.logHz), y: .value("增益", gain))
                    .foregroundStyle(StudioTheme.accent)
                    .symbolSize(76)
            }
        }
    }
}

private struct LiveResponseLegendRow: View {
    let hasReport: Bool
    let preampDB: Float

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                legendItems
                Spacer(minLength: 4)
                preampText
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 12) { legendItems }
                preampText
            }
        }
        .font(.caption2)
    }

    @ViewBuilder
    private var legendItems: some View {
        legendDot(label: "目标", color: StudioTheme.amber, dashed: true)
        if hasReport {
            legendDot(label: "实测", color: StudioTheme.muted, dashed: false)
            legendDot(label: "预计", color: StudioTheme.accent, dashed: false)
        } else {
            legendDot(label: "均衡增益", color: StudioTheme.accent, dashed: false)
        }
    }

    private var preampText: some View {
        Text(String(format: "前级余量 %.1f dB", preampDB))
            .foregroundStyle(StudioTheme.muted)
            .monospacedDigit()
            .fixedSize(horizontal: true, vertical: false)
    }

    private func legendDot(label: String, color: Color, dashed: Bool) -> some View {
        HStack(spacing: 4) {
            if dashed {
                HStack(spacing: 2) {
                    Capsule().fill(color).frame(width: 5, height: 2)
                    Capsule().fill(color).frame(width: 5, height: 2)
                }
            } else {
                Capsule().fill(color).frame(width: 12, height: 2.5)
            }
            Text(label).foregroundStyle(StudioTheme.muted)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Audio Route Picker

private struct OutputPicker: UIViewRepresentable {
    var tint: UIColor = UIColor(red: 0.431, green: 0.914, blue: 0.953, alpha: 1.0)

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = tint
        view.activeTintColor = tint
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = tint
        uiView.activeTintColor = tint
    }
}

// MARK: - External EQ File Document & Card

struct ParametricEQDocument: FileDocument, Equatable, Sendable {
    static var readableContentTypes: [UTType] { [.plainText] }
    static var writableContentTypes: [UTType] { [.plainText] }

    let text: String

    init(text: String) {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let decoded = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        text = decoded
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

struct ParametricEQExportSnapshot: Equatable, Sendable {
    let payload: AcousticSummary.ParametricEQPayload
    let document: ParametricEQDocument

    init(payload: AcousticSummary.ParametricEQPayload) {
        self.payload = payload
        self.document = ParametricEQDocument(text: payload.text)
    }
}

struct ExternalEQParameterKey: Equatable, Sendable {
    let gainBits: [UInt32]
    let sampleRateBits: UInt64?

    init(gains: [Float], referenceSampleRate: Double?) {
        self.gainBits = gains.map { value in
            guard value.isFinite else { return Float.nan.bitPattern }
            let normalized: Float = value == 0 ? 0 : value
            return normalized.bitPattern
        }
        self.sampleRateBits = referenceSampleRate.map { rate in
            guard rate.isFinite else { return Double.nan.bitPattern }
            let normalized: Double = rate == 0 ? 0 : rate
            return normalized.bitPattern
        }
    }
}

enum ExternalEQTarget: String, CaseIterable, Identifiable, Sendable {
    case genericFile
    case audiomaxxer

    var id: String { rawValue }

    var title: String {
        switch self {
        case .genericFile: "通用参数文件"
        case .audiomaxxer: "Audiomaxxer"
        }
    }
}

enum ExternalEQFeedback: Equatable, Sendable {
    case saved(fileName: String, payload: AcousticSummary.ParametricEQPayload)
    case copied(payload: AcousticSummary.ParametricEQPayload)
    case copiedAudiomaxxerFilters(export: AcousticSummary.ParametricEQPayload.AudiomaxxerExport)
    case cancelled
    case failed(String)

    var text: String {
        switch self {
        case .saved(let fileName, let payload):
            let gain = payload.preampDisplayText
            if !payload.isWithinAudiomaxxerGainRange {
                return "已保存 \(fileName)（含 Preamp \(gain) 与 \(payload.filterCount) 段 Filter，尚未生效）。可供自动读取 Preamp 的接收器导入；低于 Audiomaxxer 下限 -12.0 dB，请勿截断。"
            }
            return "已保存 \(fileName)（含 Preamp \(gain) 与 \(payload.filterCount) 段 Filter，尚未生效）。在兼容接收器导入并切换输出后生效；自动读取 Preamp 的接收器勿重复衰减。"
        case .copied(let payload):
            let gain = payload.preampDisplayText
            if !payload.isWithinAudiomaxxerGainRange {
                return "已复制完整参数（含 Preamp \(gain) 与 \(payload.filterCount) 段 Filter，尚未生效）。适用于自动读取 Preamp 的接收器；低于 Audiomaxxer 下限 -12.0 dB，请勿截断。"
            }
            return "已复制完整参数（含 Preamp \(gain) 与 \(payload.filterCount) 段 Filter，尚未生效）。自动读取 Preamp 的接收器勿重复衰减；若用 Audiomaxxer，请切到 Audiomaxxer 页复制滤波行。"
        case .copiedAudiomaxxerFilters(let export):
            if export.requiresZeroReset {
                return "已复制 \(export.filterCount) 段滤波行（不含 Preamp，尚未生效）。请在 Audiomaxxer 将全局 Gain（非单段）复位为 \(export.globalGainDisplayText)，再点 ⋯ → Import 粘贴并仅保留一套 EQ。"
            }
            return "已复制 \(export.filterCount) 段滤波行（不含 Preamp，尚未生效）。请在 Audiomaxxer 将全局 Gain（非单段）设为 \(export.globalGainDisplayText)（保留负号），再点 ⋯ → Import 粘贴并仅保留一套 EQ。"
        case .cancelled:
            return "已取消导出，未保存文件。"
        case .failed(let message):
            return "导出失败：\(message)"
        }
    }

    var tint: Color {
        switch self {
        case .saved(_, let payload), .copied(let payload):
            return payload.isWithinAudiomaxxerGainRange ? StudioTheme.accent : StudioTheme.amber
        case .copiedAudiomaxxerFilters:
            return StudioTheme.accent
        case .cancelled:
            return StudioTheme.muted
        case .failed:
            return StudioTheme.amber
        }
    }
}

struct ExternalEQCard: View {
    let gains: [Float]
    let referenceSampleRate: Double?
    let canExport: Bool
    let onOpenTune: (() -> Void)?
    let onOpenPresets: (() -> Void)?

    @State private var target: ExternalEQTarget
    @State private var cachedKey: ExternalEQParameterKey
    @State private var cachedPayload: AcousticSummary.ParametricEQPayload?
    @State private var exportSnapshot: ParametricEQExportSnapshot?
    @State private var showingExporter = false
    @State private var feedback: ExternalEQFeedback?
    @State private var showGuide = false

    init(gains: [Float],
         referenceSampleRate: Double? = nil,
         canExport: Bool = true,
         initialTarget: ExternalEQTarget = .genericFile,
         onOpenTune: (() -> Void)? = nil,
         onOpenPresets: (() -> Void)? = nil) {
        self.gains = gains
        self.referenceSampleRate = referenceSampleRate
        self.canExport = canExport
        self.onOpenTune = onOpenTune
        self.onOpenPresets = onOpenPresets
        let key = ExternalEQParameterKey(gains: gains, referenceSampleRate: referenceSampleRate)
        _target = State(initialValue: initialTarget)
        _cachedKey = State(initialValue: key)
        _cachedPayload = State(initialValue: AcousticSummary.parametricEQPayload(
            gains: gains,
            referenceSampleRate: referenceSampleRate
        ))
    }

    nonisolated static func canCopyAudiomaxxer(payload: AcousticSummary.ParametricEQPayload?, canExport: Bool) -> Bool {
        canExport && payload?.audiomaxxerExport != nil
    }

    private var parameterKey: ExternalEQParameterKey {
        ExternalEQParameterKey(gains: gains, referenceSampleRate: referenceSampleRate)
    }

    var body: some View {
        let key = parameterKey
        let current = (cachedKey == key)
            ? cachedPayload
            : AcousticSummary.parametricEQPayload(gains: gains, referenceSampleRate: referenceSampleRate)
        let telemetry: String = {
            guard let current else { return "未设置" }
            return "Preamp \(current.preampDisplayText) · \(current.filterCount) 段"
        }()
        let telemetryColor: Color = {
            guard let current, current.isWithinAudiomaxxerGainRange else { return StudioTheme.amber }
            return StudioTheme.accent
        }()

        VStack(alignment: .leading, spacing: 12) {
            StudioCardHeader(
                title: "导出给外部 EQ 接收器",
                systemImage: "square.and.arrow.up",
                telemetry: telemetry,
                telemetryColor: telemetryColor
            )

            if let current {
                StudioSegmentedControl(
                    options: ExternalEQTarget.allCases,
                    selection: $target,
                    label: { $0.title }
                )

                if target == .genericFile {
                    genericFileSection(current)
                } else {
                    audiomaxxerSection(current)
                }

                if !canExport {
                    Text("测量或盲听进行中，暂不可导出或复制。")
                        .font(.caption2)
                        .foregroundStyle(StudioTheme.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("当前 10 段增益全为 0 dB 或无效，暂无可导出的参量 EQ。无需测量也可先手动调音或载入预设。")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)

                if onOpenTune != nil || onOpenPresets != nil {
                    AdaptiveActionRow(spacing: 8) {
                        if let onOpenTune {
                            Button {
                                onOpenTune()
                            } label: {
                                Label("前往「方案」手动调音", systemImage: "slider.horizontal.3")
                            }
                            .buttonStyle(StudioGlassButtonStyle(active: true))
                            .disabled(!canExport)
                        }

                        if let onOpenPresets {
                            Button {
                                onOpenPresets()
                            } label: {
                                Label("预设库 / 导入", systemImage: "bookmark.fill")
                            }
                            .buttonStyle(StudioGlassButtonStyle())
                            .disabled(!canExport)
                        }
                    }
                }
            }

            if let feedback {
                Text(feedback.text)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(feedback.tint)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(StudioTheme.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(feedback.tint.opacity(0.45), lineWidth: 0.8)
                            .allowsHitTesting(false)
                    )
            }

            if let current {
                guideDisclosure(for: current)
            }
        }
        .padding(14)
        .studioGlassCard()
        .fileExporter(
            isPresented: $showingExporter,
            document: exportSnapshot?.document,
            contentTypes: [.plainText],
            defaultFilename: "ParametricEQ.txt"
        ) { result in
            let completedSnapshot = exportSnapshot
            exportSnapshot = nil
            switch result {
            case .success(let url):
                if let completedSnapshot {
                    feedback = .saved(fileName: url.lastPathComponent, payload: completedSnapshot.payload)
                } else {
                    feedback = .failed("导出状态已失效，请重新保存。")
                }
            case .failure(let error):
                let nsError = error as NSError
                if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError {
                    feedback = .cancelled
                } else {
                    feedback = .failed(error.localizedDescription)
                }
            }
        } onCancellation: {
            exportSnapshot = nil
            feedback = .cancelled
        }
        .onChange(of: parameterKey) { _, nextKey in
            cachedKey = nextKey
            cachedPayload = AcousticSummary.parametricEQPayload(
                gains: gains,
                referenceSampleRate: referenceSampleRate
            )
            feedback = nil
        }
        .onChange(of: target) { _, _ in
            feedback = nil
        }
        .onChange(of: canExport) { _, allowed in
            if !allowed {
                showingExporter = false
                exportSnapshot = nil
            }
        }
    }

    @ViewBuilder
    private func genericFileSection(_ current: AcousticSummary.ParametricEQPayload) -> some View {
        Text("含 1 条 Preamp（\(current.preampDisplayText)）与 \(current.filterCount) 条非零 Filter（Q 1.41）。自动读取前级的接收器直接导入即可，勿重复衰减。")
            .font(.caption)
            .foregroundStyle(StudioTheme.muted)
            .fixedSize(horizontal: false, vertical: true)

        AdaptiveActionRow(spacing: 8) {
            Button {
                guard canExport,
                      let frozen = AcousticSummary.parametricEQPayload(
                        gains: gains,
                        referenceSampleRate: referenceSampleRate
                      ) else { return }
                exportSnapshot = ParametricEQExportSnapshot(payload: frozen)
                showingExporter = true
            } label: {
                Label("保存 ParametricEQ.txt", systemImage: "doc.badge.arrow.up")
            }
            .buttonStyle(StudioPrimaryButtonStyle())
            .disabled(!canExport)

            Button {
                guard canExport,
                      let frozen = AcousticSummary.parametricEQPayload(
                        gains: gains,
                        referenceSampleRate: referenceSampleRate
                      ) else { return }
                UIPasteboard.general.string = frozen.text
                feedback = .copied(payload: frozen)
            } label: {
                Label("复制完整文本", systemImage: "doc.on.doc")
            }
            .buttonStyle(StudioGlassButtonStyle())
            .disabled(!canExport)
        }
    }

    @ViewBuilder
    private func audiomaxxerSection(_ current: AcousticSummary.ParametricEQPayload) -> some View {
        switch current.audiomaxxerResolution {
        case .ready(let amx):
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("全局 Gain（手动设置）")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(StudioTheme.muted)
                        Spacer(minLength: 6)
                        Text(amx.globalGainDisplayText)
                            .font(.title3.weight(.bold).monospacedDigit())
                            .foregroundStyle(StudioTheme.accent)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("全局 Gain（手动设置）")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(StudioTheme.muted)
                        Text(amx.globalGainDisplayText)
                            .font(.title3.weight(.bold).monospacedDigit())
                            .foregroundStyle(StudioTheme.accent)
                    }
                }
                Text(amx.requiresZeroReset
                     ? "无正向提升，请在 Audiomaxxer 明确复位为 0.0 dB。"
                     : "按原负号设为 \(amx.globalGainDisplayText)，避免削波或音量偏差。")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioTheme.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(StudioTheme.activeBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            )

            Button {
                guard canExport,
                      let frozenAmx = AcousticSummary.parametricEQPayload(
                        gains: gains,
                        referenceSampleRate: referenceSampleRate
                      )?.audiomaxxerExport else { return }
                UIPasteboard.general.string = frozenAmx.filterOnlyText
                feedback = .copiedAudiomaxxerFilters(export: frozenAmx)
            } label: {
                Label("仅复制滤波器行（\(amx.filterCount) 段）", systemImage: "doc.on.doc.fill")
            }
            .buttonStyle(StudioPrimaryButtonStyle())
            .disabled(!canExport)

        case .blocked(let reason):
            let reasonText: String = {
                switch reason {
                case .preampOutOfRange:
                    return "前级 \(current.preampDisplayText) 超出 Audiomaxxer 范围（-12.0 至 0.0 dB），已禁用专属复制且未改当前方案。请先减小正向提升，或切回「通用参数文件」。"
                case .invalidPayload:
                    return "当前导出载荷无效或不完整，已禁用 Audiomaxxer 专属复制。请核对「方案」参数或改用「通用参数文件」。"
                }
            }()

            Text(reasonText)
                .font(.caption)
                .foregroundStyle(StudioTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(StudioTheme.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(StudioTheme.amber.opacity(0.45), lineWidth: 0.9)
                        .allowsHitTesting(false)
                )

            Button {} label: {
                Label("仅复制滤波器行（当前不可用）", systemImage: "doc.on.doc")
            }
            .buttonStyle(StudioPrimaryButtonStyle())
            .disabled(true)

            AdaptiveActionRow(spacing: 8) {
                if let onOpenTune {
                    Button {
                        onOpenTune()
                    } label: {
                        Label("前往「方案」减小提升", systemImage: "slider.horizontal.3")
                    }
                    .buttonStyle(StudioGlassButtonStyle(active: true))
                    .disabled(!canExport)
                }

                Button {
                    target = .genericFile
                } label: {
                    Label("切回通用参数文件", systemImage: "doc.text")
                }
                .buttonStyle(StudioGlassButtonStyle())
            }
        }
    }

    @ViewBuilder
    private func guideDisclosure(for current: AcousticSummary.ParametricEQPayload) -> some View {
        DisclosureGroup(isExpanded: $showGuide) {
            VStack(alignment: .leading, spacing: 6) {
                if target == .genericFile {
                    Text("1. 先在设备输出选中目标蓝牙音箱，再保存或复制（导出不会修改系统音频）。")
                    Text("2. 在支持导入的外部 EQ 接收器载入；自动读取 Preamp 的接收器勿重复衰减。")
                    Text("3. 在控制中心切到对应接收输出，用原播放 App 低音量确认；恢复原声或复测前先切回物理蓝牙音箱。")
                } else {
                    Text("1. 先在设备输出选中原蓝牙音箱。")
                    Text("2. 在 Audiomaxxer 仅保留一套 EQ，先将全局 Gain（非单段）设为上方数值（0.0 dB 也要复位）。")
                    Text("3. 点 ⋯ → Import 粘贴滤波行，核对非零段数为 \(current.filterCount) 段（AutoEQ 最多 10 段，Audiomaxxer 单次最多 16 段）。")
                    Text("4. 在控制中心选择 Audiomaxxer，回原播放 App 低音量确认；恢复原声或复测前切回物理蓝牙音箱。")
                    Text("注：复制不会自动应用到系统；地区可用性与旧版界面可能存在差异，以实机为准。")
                }
            }
            .font(.caption)
            .foregroundStyle(StudioTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 6)
        } label: {
            Text(target == .genericFile ? "通用接收器使用步骤" : "Audiomaxxer 操作步骤")
                .font(.caption.weight(.medium))
                .foregroundStyle(StudioTheme.accent)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .tint(StudioTheme.accent)
    }
}
