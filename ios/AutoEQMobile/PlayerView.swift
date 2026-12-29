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
            case .tune: "调音"
            case .listen: "试听"
            case .report: "报告"
            }
        }

        var symbol: String {
            switch self {
            case .measure: "dot.radiowaves.left.and.right"
            case .tune: "slider.horizontal.3"
            case .listen: "headphones"
            case .report: "chart.xyaxis.line"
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

    private struct CurvePoint: Identifiable {
        let id: Int
        let logHz: Double
        let db: Double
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
    @State private var pendingMeasure: PendingMeasurement?
    @State private var confirmReset = false
    @State private var confirmRefinement = false
    @State private var copiedEQ = false
    @State private var blindMode: BlindMode = .abComparison
    @State private var blindCompareMode: EQPlan.AuditionMode = .full

    init(initialTab: Tab = .measure, onOpenCompanion: (() -> Void)? = nil) {
        self.onOpenCompanion = onOpenCompanion
        _tab = State(initialValue: initialTab)
    }

    var body: some View {
        ZStack {
            StudioCanvas()
            ScrollView {
                VStack(spacing: 14) {
                    compactOutputDock
                    switch tab {
                    case .measure:
                        measureTab
                    case .tune:
                        tuneTab
                    case .listen:
                        listenTab
                    case .report:
                        reportTab
                    }
                    Text("EQ 仅作用于本应用内参考信号与本地音频监听，不修改原文件或其他 App 输出；原声、仅低频与完整模式共用相同前级余量。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 14)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            floatingTabBar
        }
        .navigationTitle("AutoEQ")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    presets = true
                } label: {
                    Image(systemName: "bookmark.fill")
                }
                .disabled(calibration.busy || player.isBlindSessionActive)
                .accessibilityLabel("预设库")

                if let onOpenCompanion {
                    Button {
                        ambientMeter.stop()
                        onOpenCompanion()
                    } label: {
                        Image(systemName: "qrcode.viewfinder")
                    }
                    .disabled(calibration.busy || player.isBlindSessionActive)
                    .accessibilityLabel("连接电脑伴侣")
                }
            }
        }
        .sheet(isPresented: $presets) { PresetView(player: player) }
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
        .onAppear { player.prepare() }
        .onChange(of: tab) { _, next in
            if next != .measure { ambientMeter.stop() }
        }
        .onChange(of: scenePhase) { _, phase in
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
            ambientMeter.stop()
            calibration.cancel()
            player.close()
        }
    }

    // MARK: - Top Compact Output Dock & Floating Liquid Glass Tab Bar

    private var compactOutputDock: some View {
        let isBT = player.output?.isBluetooth == true
        return HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill((isBT ? StudioTheme.accent : StudioTheme.amber).opacity(0.18))
                    .frame(width: 34, height: 34)
                Image(systemName: isBT ? "hifispeaker.2.fill" : "airplayaudio")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isBT ? StudioTheme.accent : StudioTheme.amber)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(player.output?.name ?? "未选择蓝牙音箱")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    Text(isBT ? "A2DP" : "待连接")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(isBT ? StudioTheme.inkOnAccent : StudioTheme.amber)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(isBT ? StudioTheme.accent : StudioTheme.amber.opacity(0.18), in: Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                }
                Text(isBT ? "22 Hz–20 kHz 对数扫频 · 十段参量 EQ 就绪" : "轻点右侧输出图标选择蓝牙音箱")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            }

            Spacer(minLength: 4)

            OutputPicker()
                .frame(width: 40, height: 40)
                .disabled(calibration.busy || player.isBlindSessionActive)
                .accessibilityLabel("选择音频输出")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .studioGlassCard(cornerRadius: 20, interactive: true)
    }

    @ViewBuilder
    private var floatingTabBar: some View {
        let locked = calibration.busy || player.isBlindSessionActive
        let barTint = Color(red: 0.032, green: 0.072, blue: 0.155).opacity(0.76)
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 8) {
                tabBarContent
                    .padding(6)
                    .glassEffect(.regular.tint(barTint), in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.8)
                    )
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .disabled(locked)
            .opacity(locked ? 0.55 : 1)
        } else {
            tabBarContent
                .padding(6)
                .background(.ultraThinMaterial, in: Capsule())
                .background(barTint, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(.white.opacity(0.20), lineWidth: 0.9)
                )
                .shadow(color: .black.opacity(0.40), radius: 14, y: 6)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 6)
                .disabled(locked)
                .opacity(locked ? 0.55 : 1)
        }
    }

    private var tabBarContent: some View {
        HStack(spacing: 4) {
            ForEach(Tab.allCases) { item in
                let selected = tab == item
                Button {
                    tab = item
                } label: {
                    VStack(spacing: 3) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: item.symbol)
                                .font(.system(size: 16, weight: selected ? .semibold : .medium))
                            if item == .report && player.report != nil && !selected {
                                Circle()
                                    .fill(StudioTheme.accent)
                                    .frame(width: 6, height: 6)
                                    .offset(x: 4, y: -2)
                            }
                        }
                        Text(item.title)
                            .font(.caption2.weight(selected ? .semibold : .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .foregroundStyle(selected ? StudioTheme.inkOnAccent : Color.white.opacity(0.76))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        LinearGradient(
                            colors: selected
                                ? [StudioTheme.accent, Color(red: 0.16, green: 0.78, blue: 0.70)]
                                : [.clear, .clear],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(selected ? .white.opacity(0.35) : .clear, lineWidth: 0.7)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    // MARK: - Tab 1: Measure (Studio Workflow Hero + Spatial Capture + Ambient Noise Check)

    private var workflowHeroInfo: (step: String, headline: String, detail: String) {
        if player.verification != nil {
            return ("闭环已完成", "带 EQ 复测已通过", "可在「报告」查看残差微调建议，或进入「试听」做双盲验证。")
        }
        if player.report != nil {
            return ("步骤 2 / 4", "已获取 \(player.takes.count) 点空间响应",
                    player.takes.count < 3
                        ? "建议补测左右听音位以抑制局部抵消，或直接前往「调音」与「复测」。"
                        : "三点空间平均已完成，可在主听音位执行带 EQ 复测。")
        }
        if player.output?.isBluetooth == true {
            return ("步骤 1 / 4", "蓝牙音箱已就绪", "将 iPhone 置于主听音位耳朵高度，音量 50%–70%，开始 4 秒对数扫频。")
        }
        return ("1–3 点扫频", "声学测量工作台", "连接外放蓝牙音箱后可完成 22 Hz–20 kHz 对数扫频、室内目标曲线调节、双盲试听与带 EQ 闭环复测。")
    }

    private var measureTab: some View {
        let hero = workflowHeroInfo
        return VStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                StudioCardHeader(
                    title: hero.headline,
                    systemImage: "waveform.path.ecg.rectangle",
                    telemetry: hero.step
                )
                Text(hero.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
            .studioGlassCard()

            spatialMeasurementCard
            ambientNoiseCard

            if let report = player.report {
                let summary = AcousticSummary(report: report,
                                              verification: player.verification,
                                              predictedDB: player.predictedRelativeDB,
                                              spatial: player.spatial)
                VStack(alignment: .leading, spacing: 10) {
                    StudioCardHeader(
                        title: "最新声学结论",
                        systemImage: "sparkles",
                        telemetry: summary.ratingLabel
                    )
                    Text(summary.headline)
                        .font(.subheadline.weight(.medium))
                    AdaptiveActionRow(spacing: 8) {
                        Button {
                            tab = .tune
                        } label: {
                            Label("进入目标与均衡", systemImage: "slider.horizontal.3")
                        }
                        .buttonStyle(StudioGlassButtonStyle(active: true))

                        Button {
                            tab = .report
                        } label: {
                            Label("查看完整报告", systemImage: "chart.xyaxis.line")
                        }
                        .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.sky))
                    }
                }
                .padding(16)
                .studioGlassCard()
            }
        }
    }

    private var nextSpotIndex: Int { min(player.takes.count, 2) }
    private var nextExtraPointLabel: String { player.takes.count == 1 ? "左侧位" : "右侧位" }

    private var spatialMeasurementCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            StudioCardHeader(
                title: "1–3 点空间测点采集",
                systemImage: "dot.radiowaves.left.and.right",
                telemetry: "\(player.takes.count) / 3 点"
            )

            PositionView(point: nextSpotIndex, channel: "", completed: player.takes.count)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("多点测量位置示意图")
                .accessibilityValue("已完成 \(player.takes.count) 个测点，共 3 个可选测点")

            if !calibration.message.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(calibration.message)
                        .font(.callout)
                        .foregroundStyle(StudioTheme.amber)
                    if !calibration.busy { PermissionShortcut() }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(StudioTheme.amber.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if calibration.busy {
                HStack(spacing: 10) {
                    ProgressView().tint(StudioTheme.accent)
                    Text("正在播放 22 Hz–20 kHz 对数扫频并分析…")
                        .font(.subheadline)
                }
                .padding(.vertical, 4)
                Button(role: .destructive) { calibration.cancel() } label: {
                    Label("立即中止测量", systemImage: "xmark.circle")
                }
                .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.amber))
            } else if player.output?.isBluetooth == true {
                if let main = player.measurement {
                    Text("基准条件：音量 \(Int((main.systemVolume * 100).rounded()))% · \(main.rate) Hz · \(player.targetProfile.summaryLabel)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(player.takes.count < 3
                         ? (player.takes.count == 1
                            ? "可选多点平均：面向音箱向左平移 15–20 cm 补测左侧位，可识别并保护局部低频抵消。"
                            : "可选多点平均：回到中心后再向右平移 15–20 cm 补测右侧位，完成三点功率域平均。")
                         : "已完成三点空间平均与局部抵消保护。保持主听音位与基准音量，可进行带 EQ 复测。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button {
                        requestMeasure(role: .verify, label: "主听音位")
                    } label: {
                        Label("带当前 EQ 复测", systemImage: "checkmark.seal.fill")
                    }
                    .buttonStyle(StudioPrimaryButtonStyle())
                    .disabled(!player.enabled)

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
                            requestMeasure(role: .main, label: "主听音位")
                        } label: {
                            Label("重测主听音位", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(StudioGlassButtonStyle())
                    }
                } else {
                    Text("保持底部麦克风无遮挡，距音箱约 0.5–1 米，建议音量 50%–70%。蓝牙耳机也可能显示为 A2DP，请确认当前为外放音箱。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button {
                        requestMeasure(role: .main, label: "主听音位")
                    } label: {
                        Label("开始测量主听音位", systemImage: "waveform.badge.mic")
                    }
                    .buttonStyle(StudioPrimaryButtonStyle())
                }
            } else {
                Text("通过顶部输出按钮连接蓝牙音箱（A2DP）即可开启 22 Hz–20 kHz 对数扫频校准。未连接时也可先预演目标曲线、十段均衡与内置参考监听。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button {
                    tab = .tune
                } label: {
                    Label("进入目标曲线与十段均衡", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(StudioPrimaryButtonStyle())

                Button {
                    tab = .listen
                } label: {
                    Label("前往参考信号监听与盲听", systemImage: "headphones")
                }
                .buttonStyle(StudioGlassButtonStyle())
            }
        }
        .padding(16)
        .studioGlassCard()
    }

    private var ambientNoiseCard: some View {
        let normalized = ambientMeter.active ? max(0.0, min(1.0, (ambientMeter.levelDB + 80.0) / 80.0)) : 0.0
        let barColor: Color = ambientMeter.isLoud ? StudioTheme.amber : StudioTheme.accent
        return VStack(alignment: .leading, spacing: 10) {
            StudioCardHeader(
                title: "环境底噪预检",
                systemImage: "mic.fill",
                telemetry: ambientMeter.active ? "\(Int(ambientMeter.levelDB.rounded())) dBFS" : "待检测",
                telemetryColor: ambientMeter.active ? barColor : .secondary
            )

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.black.opacity(0.28))
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [StudioTheme.accent, ambientMeter.isLoud ? StudioTheme.amber : StudioTheme.sky],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(ambientMeter.active ? 8 : 0, geo.size.width * normalized))
                }
            }
            .frame(height: 8)
            .overlay(Capsule().strokeBorder(.white.opacity(0.10), lineWidth: 0.7))

            HStack {
                Text("-80 dBFS")
                Spacer()
                Text("-46 理想")
                Spacer()
                Text("-30 警戒")
                Spacer()
                Text("0")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary.opacity(0.8))

            Text(ambientMeter.status.isEmpty ? ambientMeter.qualityLabel : ambientMeter.status)
                .font(.caption)
                .foregroundStyle(ambientMeter.status.isEmpty ? .secondary : StudioTheme.amber)

            Button {
                ambientMeter.toggle()
            } label: {
                Label(ambientMeter.active ? "停止底噪监测" : "检查当前环境底噪",
                      systemImage: ambientMeter.active ? "stop.circle" : "waveform.and.mic")
            }
            .buttonStyle(StudioGlassButtonStyle(tint: barColor, active: ambientMeter.active))
            .disabled(calibration.busy)
        }
        .padding(16)
        .studioGlassCard()
    }

    // MARK: - Tab 2: Tune (Live Interactive Response Chart + Target Profile + 10-Band EQ)

    private var tuneTab: some View {
        VStack(spacing: 14) {
            liveCurvePreviewCard
            targetCurveCard
            equalizerCard
        }
    }

    private var liveEQTransferPoints: [CurvePoint] {
        let plan = player.activePlan
        let mode = player.auditionMode
        let samples = 48
        let lo = log2(31.0), hi = log2(16_000.0)
        return (0...samples).map { idx in
            let frac = Double(idx) / Double(samples)
            let logHz = lo + (hi - lo) * frac
            let hz = pow(2.0, logHz)
            return CurvePoint(id: idx, logHz: logHz, db: plan.responseDB(at: hz, mode: mode))
        }
    }

    private var liveCurvePreviewCard: some View {
        let bands = SpeakerProbe.bands
        let targetVals = player.report?.targetDB ?? player.targetProfile.targetDB(for: bands)
        let measured = player.report
        let predicted = player.predictedRelativeDB
        let transfer = liveEQTransferPoints
        let yDomain: ClosedRange<Double> = {
            guard let measured else { return -7.0 ... 7.0 }
            var vals = targetVals
            for i in bands.indices where measured.trusted.indices.contains(i) && measured.trusted[i] {
                vals.append(measured.relativeDB[i])
                if let predicted, predicted.indices.contains(i) { vals.append(predicted[i]) }
            }
            let lo = min(-6.0, floor((vals.min() ?? -6.0) - 2.0))
            let hi = max(6.0, ceil((vals.max() ?? 6.0) + 2.0))
            return lo ... hi
        }()

        return VStack(alignment: .leading, spacing: 10) {
            StudioCardHeader(
                title: measured != nil ? "实时频响与预估曲线" : "目标曲线与 EQ 传递响应",
                systemImage: "waveform.path.ecg",
                telemetry: player.auditionMode.shortLabel
            )

            Chart {
                RuleMark(y: .value("0 dB", 0))
                    .foregroundStyle(.white.opacity(0.20))
                    .lineStyle(StrokeStyle(lineWidth: 0.9, dash: [4, 4]))

                ForEach(bands.indices, id: \.self) { i in
                    LineMark(
                        x: .value("频率", log2(bands[i])),
                        y: .value("目标", targetVals[i]),
                        series: .value("系列", "目标")
                    )
                    .foregroundStyle(StudioTheme.amber.opacity(0.90))
                    .lineStyle(StrokeStyle(lineWidth: 1.6, dash: [5, 3]))
                }

                if let measured {
                    let trusted = bands.indices.filter { measured.trusted.indices.contains($0) && measured.trusted[$0] }
                    ForEach(trusted, id: \.self) { i in
                        LineMark(
                            x: .value("频率", log2(bands[i])),
                            y: .value("实测", measured.relativeDB[i]),
                            series: .value("系列", "实测")
                        )
                        .interpolationMethod(.catmullRom)
                        .foregroundStyle(StudioTheme.accent.opacity(0.55))
                        .lineStyle(StrokeStyle(lineWidth: 1.5))
                    }
                    if let predicted {
                        ForEach(trusted, id: \.self) { i in
                            AreaMark(
                                x: .value("频率", log2(bands[i])),
                                yStart: .value("基准", 0.0),
                                yEnd: .value("预估", predicted[i]),
                                series: .value("系列", "预估面")
                            )
                            .interpolationMethod(.catmullRom)
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [StudioTheme.accent.opacity(0.24), StudioTheme.accent.opacity(0.03)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                        }
                        ForEach(trusted, id: \.self) { i in
                            LineMark(
                                x: .value("频率", log2(bands[i])),
                                y: .value("预估", predicted[i]),
                                series: .value("系列", "预估线")
                            )
                            .interpolationMethod(.catmullRom)
                            .foregroundStyle(StudioTheme.accent)
                            .lineStyle(StrokeStyle(lineWidth: 2.2))
                        }
                    }
                } else {
                    ForEach(transfer) { pt in
                        AreaMark(
                            x: .value("频率", pt.logHz),
                            yStart: .value("基准", 0.0),
                            yEnd: .value("EQ", pt.db),
                            series: .value("系列", "EQ面")
                        )
                        .foregroundStyle(
                            LinearGradient(
                                colors: [StudioTheme.accent.opacity(0.24), StudioTheme.accent.opacity(0.03)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    }
                    ForEach(transfer) { pt in
                        LineMark(
                            x: .value("频率", pt.logHz),
                            y: .value("EQ", pt.db),
                            series: .value("系列", "EQ线")
                        )
                        .foregroundStyle(StudioTheme.accent)
                        .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    }
                }
            }
            .chartXScale(domain: log2(31.0) - 0.45 ... log2(16_000.0) + 0.85)
            .chartYScale(domain: yDomain)
            .chartYAxis {
                AxisMarks(position: .trailing) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                        .foregroundStyle(.white.opacity(0.10))
                    AxisValueLabel()
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .chartXAxis {
                AxisMarks(values: [31.0, 125, 500, 2000, 8000, 16000].map { log2($0) }) { v in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                        .foregroundStyle(.white.opacity(0.10))
                    AxisValueLabel(anchor: .top) {
                        if let x = v.as(Double.self) {
                            let hz = Int(pow(2.0, x).rounded())
                            Text(hz >= 1000 ? "\(hz / 1000)k" : "\(hz)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }
                    }
                }
            }
            .frame(height: 146)
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .background(StudioTheme.plotWell, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(.white.opacity(0.10), lineWidth: 0.8)
            )
            .accessibilityHidden(true)

            HStack(spacing: 14) {
                Label("目标曲线", systemImage: "line.diagonal")
                    .foregroundStyle(StudioTheme.amber)
                Label(measured != nil ? "预估校正后" : "当前 EQ 传递", systemImage: "waveform")
                    .foregroundStyle(StudioTheme.accent)
                Spacer()
                Text(String(format: "Preamp %.1f dB", player.preampDB))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .font(.caption2)
        }
        .padding(16)
        .studioGlassCard()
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
                        Text("稳态倾斜斜率（1 kHz 锚点）").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(player.targetProfile.slope.detailLabel).font(.caption2).foregroundStyle(StudioTheme.accent)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("稳态倾斜斜率（1 kHz 锚点）").font(.caption).foregroundStyle(.secondary)
                        Text(player.targetProfile.slope.detailLabel).font(.caption2).foregroundStyle(StudioTheme.accent)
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
                Text("低频低架补偿（150 Hz 以下）").font(.caption).foregroundStyle(.secondary)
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
                Text("自动校正强度").font(.caption).foregroundStyle(.secondary)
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

            Text("切换斜率、低架或强度将基于已有测点实时重算十段建议，无需重新测量。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .studioGlassCard()
        .disabled(calibration.busy || player.isBlindSessionActive)
    }

    private var eqVisualSilhouette: some View {
        HStack(alignment: .center, spacing: 6) {
            ForEach(player.frequencies.indices, id: \.self) { i in
                silhouetteColumn(i)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.20), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.white.opacity(0.08), lineWidth: 0.7)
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
        let barColor: Color = active ? (gain > 0 ? StudioTheme.accent : StudioTheme.sky) : Color.white.opacity(0.22)
        let labelColor: Color = active ? Color.white.opacity(0.68) : Color.white.opacity(0.28)
        let isPositive = gain > 0
        let hasGain = abs(gain) >= 0.05

        return VStack(spacing: 4) {
            GeometryReader { geo in
                let half = geo.size.height / 2
                let barH = max(2, half * ratio)
                ZStack {
                    Capsule()
                        .fill(Color.white.opacity(0.07))
                        .frame(width: 6)
                    Rectangle()
                        .fill(Color.white.opacity(0.24))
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
            .frame(height: 54)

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
                telemetry: String(format: "余量 %.1f dB", player.preampDB)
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
                Text("当前仅启用 31–250 Hz 低频房间驻波段，500 Hz 及以上保持直通。")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.accent)
            }
            if !player.topBandAvailable {
                Text("当前音频采样率低于 33 kHz，已自动停用 16 kHz 频段。")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.amber)
            }

            Text("提示：双击任一频段数值可将该段快速归零（0.0 dB）。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            VStack(spacing: 4) {
                ForEach(player.frequencies.indices, id: \.self) { i in
                    bandRow(i)
                }
            }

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
                    Label("分享 EQ 配置", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(StudioGlassButtonStyle())
            }
        }
        .padding(16)
        .studioGlassCard()
        .disabled(calibration.busy || player.isBlindSessionActive)
    }

    // MARK: - Tab 3: Listen (Reference Signal Monitor + Dual Scientific Blind Tests)

    private var listenTab: some View {
        VStack(spacing: 14) {
            referenceMonitorCard
            blindTestWorkbenchCard
        }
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
                title: "参考信号监听台",
                systemImage: "headphones",
                telemetry: sourceBadge
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(player.title.isEmpty ? "本地参考音频" : player.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                Text(player.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            AdaptiveActionRow(spacing: 8) {
                ForEach(AuditionTrack.allCases) { track in
                    let selected = player.source == .builtin(track)
                    Button {
                        player.selectBuiltIn(track)
                    } label: {
                        Text(track.title)
                            .font(.caption.weight(selected ? .semibold : .medium))
                            .foregroundStyle(selected ? StudioTheme.accent : Color.primary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .padding(.horizontal, 8)
                            .studioGlassPill(active: selected)
                    }
                    .buttonStyle(.plain)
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
                Label("盲听进行中：已隐藏监听标签，各对比方案保持相同前级衰减余量。", systemImage: "eye.slash")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.accent)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(StudioTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            VStack(spacing: 4) {
                Slider(value: Binding(get: { player.currentTime }, set: { player.seek(to: $0) }),
                       in: 0...max(player.duration, 0.1))
                    .tint(StudioTheme.accent)
                    .disabled(player.isBlindSessionActive)
                    .accessibilityLabel("播放进度")
                    .accessibilityValue("\(formatTime(player.currentTime))，总长 \(formatTime(player.duration))")
                HStack {
                    Text(formatTime(player.currentTime))
                    Spacer()
                    Text(formatTime(player.duration))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            if !player.isBlindSessionActive {
                AdaptiveActionRow(spacing: 8) {
                    Button { player.togglePlayPause() } label: {
                        Label(player.isPlaying ? "暂停监听" : (player.isPaused ? "继续监听" : "开始监听"),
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
        .padding(16)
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
                    title: "科学盲听与偏好学习",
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
        .padding(16)
        .studioGlassCard()
        .disabled(calibration.busy)
    }

    @ViewBuilder
    private func activeABBlindBody(_ blind: BlindTest) -> some View {
        Text("每轮随机隐藏原声与校正映射，起播位置与前级余量完全一致。两段各听满 ≥ 0.6 秒后解锁投票。")
            .font(.caption)
            .foregroundStyle(.secondary)

        AdaptiveActionRow(spacing: 8) {
            ForEach(BlindTest.Slot.allCases, id: \.self) { slot in
                let active = blind.activeSlot == slot && player.isPlaying
                let heard = blind.heardSlots.contains(slot)
                Button {
                    player.auditionBlindSlot(slot)
                } label: {
                    Label(heard ? "\(slot.label) · 已听" : "监听 \(slot.label)",
                          systemImage: active ? "speaker.wave.2.fill" : (heard ? "checkmark.circle.fill" : "play.circle"))
                }
                .buttonStyle(StudioGlassButtonStyle(active: active || heard))
            }
        }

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
            .foregroundStyle(.secondary)

        AdaptiveActionRow(spacing: 8) {
            ForEach(BlindTest.Slot.allCases, id: \.self) { slot in
                let active = tone.activeSlot == slot && player.isPlaying
                let heard = tone.heardSlots.contains(slot)
                Button {
                    player.auditionToneSlot(slot)
                } label: {
                    Label(heard ? "\(slot.label) · 已听" : "监听 \(slot.label)",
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
        Text("排除视觉与心理预期干扰，客观检验当前 EQ 在所选参考音频上的实际改善。")
            .font(.caption)
            .foregroundStyle(.secondary)

        StudioSegmentedControl(
            options: [EQPlan.AuditionMode.full, EQPlan.AuditionMode.bassOnly],
            selection: $blindCompareMode,
            label: { $0 == .full ? "原声 vs 完整方案" : "原声 vs 仅低频" }
        )

        Button {
            player.startBlindTest(compareMode: blindCompareMode)
        } label: {
            Label("开始三轮双盲校验", systemImage: "shuffle")
        }
        .buttonStyle(StudioPrimaryButtonStyle())
        .disabled(!hasNonZeroEQ || !player.canPlay)

        if !hasNonZeroEQ {
            Text("当前十段增益全为 0 dB，请先完成测量或调整均衡后再开始原声/校正盲听。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }

        if let result = player.lastBlindResult {
            VStack(alignment: .leading, spacing: 6) {
                Text("最近一次三轮盲听统计").font(.caption.bold()).foregroundStyle(StudioTheme.accent)
                Text(result.resultHeadline).font(.subheadline.weight(.semibold).monospacedDigit())
                Text(result.conclusion).font(.caption).foregroundStyle(.secondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.black.opacity(0.20), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(StudioTheme.accent.opacity(0.25), lineWidth: 0.7)
            )
        }
    }

    @ViewBuilder
    private var idleToneBlindBody: some View {
        Text("对标桌面端六轮偏好学习：交替对比 3 轮低频量感（63–250 Hz）与 3 轮高频明暗（4–8 kHz），仅在形成一致倾向时输出保守音色微调（不提升 31 Hz / 16 kHz）。")
            .font(.caption)
            .foregroundStyle(.secondary)

        Button {
            player.startTonePreferenceTest()
        } label: {
            Label("开始六轮个人音色偏好学习", systemImage: "tuningfork")
        }
        .buttonStyle(StudioPrimaryButtonStyle())
        .disabled(!player.canPlay)

        if let toneResult = player.lastToneResult {
            VStack(alignment: .leading, spacing: 8) {
                Text("最近一次六轮偏好学习结论").font(.caption.bold()).foregroundStyle(StudioTheme.accent)
                Text(toneResult.summary).font(.caption).foregroundStyle(.primary)
                if toneResult.bassDeltaDB != 0 || toneResult.trebleDeltaDB != 0 {
                    Button {
                        player.applyTonePreference(toneResult.bandDeltas)
                    } label: {
                        Label("一键叠加学到的音色偏好", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(StudioGlassButtonStyle(active: true))
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.black.opacity(0.20), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(StudioTheme.accent.opacity(0.25), lineWidth: 0.7)
            )
        }
    }

    // MARK: - Tab 4: Report (Full Acoustic Report, Verification & Export)

    private var reportTab: some View {
        VStack(spacing: 14) {
            if let report = player.report {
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
                    onApplyRefinement: { confirmRefinement = true }
                )

                if player.output?.isBluetooth == true {
                    VStack(alignment: .leading, spacing: 10) {
                        StudioCardHeader(
                            title: "闭环带 EQ 复测",
                            systemImage: "checkmark.seal",
                            telemetry: player.verification != nil ? "已复测" : "待复测"
                        )
                        Text("保持主听音位、朝向与基准音量不变，使用当前十段 EQ 重放对数扫频，验证实际听音位收敛幅度。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button {
                            requestMeasure(role: .verify, label: "主听音位")
                        } label: {
                            Label("执行带当前 EQ 复测", systemImage: "waveform.badge.checkmark")
                        }
                        .buttonStyle(StudioPrimaryButtonStyle())
                        .disabled(!player.enabled || calibration.busy)
                    }
                    .padding(16)
                    .studioGlassCard()
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    StudioCardHeader(
                        title: "尚未生成声学测量报告",
                        systemImage: "chart.xyaxis.line",
                        telemetry: "0 / 3 点"
                    )
                    Text("完成主听音位 22 Hz–20 kHz 对数正弦扫频后，此处将呈现完整的相对频响图、四段 RMS 量化指标、闭环复测对比、保守残差微调建议，以及 Equalizer APO 与匿名 JSON 快照导出。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button {
                        tab = .measure
                    } label: {
                        Label("前往测量主听音位", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .buttonStyle(StudioPrimaryButtonStyle())
                }
                .padding(16)
                .studioGlassCard()

                VStack(alignment: .leading, spacing: 10) {
                    StudioCardHeader(
                        title: "手动 EQ 配置导出",
                        systemImage: "doc.text",
                        telemetry: String(format: "Preamp %.1f dB", player.preampDB)
                    )
                    Text("即使尚未执行声学扫频，也可直接导出当前十段参量均衡配置至音箱 App 或 Equalizer APO。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
                            Label("分享配置文本", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(StudioGlassButtonStyle())
                    }
                }
                .padding(16)
                .studioGlassCard()
            }
        }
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
                                   profile: player.targetProfile)
    }

    private func formatTime(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        return String(format: "%d:%02d", clamped / 60, clamped % 60)
    }

    private func requestMeasure(role: LocalPlayer.MeasurementRole, label: String) {
        ambientMeter.stop()
        player.refreshOutput()
        guard let output = player.output, output.isBluetooth else { return }
        pendingMeasure = PendingMeasurement(output: output, role: role, pointLabel: label)
    }

    private var measureAlertTitle: String {
        guard let req = pendingMeasure else { return "确认测量" }
        switch req.role {
        case .main: return "确认测量主听音位？"
        case .extraPoint: return "确认补测\(req.pointLabel)？"
        case .verify: return "确认带当前 EQ 复测？"
        }
    }

    private func measureAlertMessage(for req: PendingMeasurement) -> String {
        let base = "将从「\(req.output.name)」播放约 4 秒对数正弦扫频（与桌面端一致）。请确认这是外放音箱，摘下耳机，建议音量 50%–70%（不超过 75%）。"
        switch req.role {
        case .main:
            return base + "将手机固定在主听音位耳朵高度；测量成功会替换原有测点。"
        case .extraPoint:
            let move = req.pointLabel == "左侧位" ? "向左平移 15–20 cm" : "回到中心后再向右平移 15–20 cm"
            return base + "请保持原系统音量不变，面向音箱\(move)后开始补测。"
        case .verify:
            return base + "请保持与主听音位相同的位置、朝向与系统音量，复测不会覆盖当前参数。"
        }
    }

    private func executeMeasure(_ req: PendingMeasurement) {
        if req.role == .verify && (!player.enabled || player.measurement == nil) { return }
        ambientMeter.stop()
        player.cancelAllBlindSessions(silent: true)
        player.stop()
        let correction: [Float]? = req.role == .verify ? player.gains : nil
        let ref: SpeakerTake? = req.role == .main ? nil : player.measurement
        calibration.start(outputID: req.output.id,
                          correction: correction,
                          mode: player.auditionMode,
                          reference: ref) { result in
            player.apply(result, outputID: req.output.id, role: req.role)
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
            .onTapGesture(count: 2) {
                if activeInMode { player.resetBand(i) }
            }
        let gainLabel = Text(gainText)
            .foregroundStyle(!available ? StudioTheme.amber : (activeInMode ? StudioTheme.accent : Color.secondary))
            .fixedSize(horizontal: true, vertical: false)
            .onTapGesture(count: 2) {
                if activeInMode { player.resetBand(i) }
            }
        let slider = Slider(value: Binding(get: { player.gains[i] }, set: { player.setBand(i, $0) }),
                            in: -6...6, step: 0.1)
            .tint(activeInMode ? StudioTheme.accent : .secondary)
            .frame(minHeight: 40)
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

private struct OutputPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = UIColor(red: 0.24, green: 0.92, blue: 0.78, alpha: 1.0)
        view.activeTintColor = UIColor(red: 0.24, green: 0.92, blue: 0.78, alpha: 1.0)
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
