import SwiftUI
import AVKit
import UIKit
import UniformTypeIdentifiers

struct PlayerView: View {
    private enum Stage: String, CaseIterable, Identifiable {
        case measure
        case tune
        case listen

        var id: String { rawValue }

        var title: String {
            switch self {
            case .measure: "测量与报告"
            case .tune: "目标与均衡"
            case .listen: "监听与盲听"
            }
        }
    }

    private struct PendingMeasurement: Identifiable {
        let id = UUID()
        let output: LocalPlayer.Output
        let role: LocalPlayer.MeasurementRole
        let pointLabel: String
    }

    @StateObject private var player = LocalPlayer()
    @StateObject private var calibration = SpeakerCalibration()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var stage: Stage = .measure
    @State private var importing = false
    @State private var presets = false
    @State private var pendingMeasure: PendingMeasurement?
    @State private var confirmReset = false
    @State private var confirmRefinement = false
    @State private var copiedEQ = false
    @State private var blindCompareMode: EQPlan.AuditionMode = .full

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.04, green: 0.12, blue: 0.21),
                                    Color(red: 0.02, green: 0.05, blue: 0.10)],
                           startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 14) {
                    outputBar
                    stagePicker
                    switch stage {
                    case .measure:
                        measurementStage
                    case .tune:
                        tuningStage
                    case .listen:
                        listeningStage
                    }
                    Text("EQ 仅作用于本页参考信号与导入的本地音频。原声、仅低频与完整方案共用相同前级衰减余量，不修改原文件或其他 App 输出。")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.padding()
            }
        }
        .navigationTitle("蓝牙音箱工作台")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("预设") { presets = true }
                    .disabled(calibration.busy || player.blindTest != nil)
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
            Button("播放测试信号") { executeMeasure(req) }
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
                Text(String(format: "基于共同稳定频段的复测残差保守微调（步长 ≤ ±1.5 dB，预估 RMS %.2f → %.2f dB）。应用后可再次带 EQ 复测确认。",
                            proposal.currentRMS, proposal.predictedRMS))
            } else {
                Text("当前暂无可应用的残差微调建议。")
            }
        }
        .onAppear { player.prepare() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                pendingMeasure = nil
                calibration.cancel()
                player.cancelBlindTest(silent: true)
                player.stop()
            } else if phase == .active && !calibration.busy {
                player.prepare()
            }
        }
        .onDisappear { calibration.cancel(); player.close() }
    }

    // MARK: - Top Header & Stage Switcher

    private var outputBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        Text("当前输出").font(.caption).foregroundStyle(.secondary)
                        outputStatusBadge
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("当前输出").font(.caption).foregroundStyle(.secondary)
                        outputStatusBadge
                    }
                }
                Label(player.output?.name ?? "请选择输出设备", systemImage: "hifispeaker.2.fill")
                    .font(.headline)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            }
            Spacer()
            OutputPicker().frame(width: 44, height: 44)
                .disabled(calibration.busy || player.blindTest != nil)
                .accessibilityLabel("选择音频输出")
        }
        .panel()
    }

    private var outputStatusBadge: some View {
        Text(player.output?.isBluetooth == true ? "蓝牙 A2DP" : "待选蓝牙音箱")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(player.output?.isBluetooth == true ? Color.mint : Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background((player.output?.isBluetooth == true ? Color.mint : Color.white).opacity(0.12),
                        in: Capsule())
            .fixedSize(horizontal: true, vertical: false)
    }

    private var stagePicker: some View {
        Picker("工作台阶段", selection: $stage) {
            ForEach(Stage.allCases) { item in
                Text(item.title).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .disabled(calibration.busy || player.blindTest != nil)
    }

    // MARK: - Stage 1: Measurement & Acoustic Report

    private var measurementStage: some View {
        VStack(spacing: 14) {
            spatialMeasurementCard
            if let report = player.report {
                MeasurementCard(report: report,
                                verification: player.verification,
                                speakerName: player.output?.name,
                                preampDB: player.preampDB,
                                predictedDB: player.predictedRelativeDB,
                                spatial: player.spatial,
                                profile: player.targetProfile,
                                currentGains: player.gains,
                                residualProposal: player.residualProposal,
                                onApplyRefinement: { confirmRefinement = true })
            }
        }
    }

    private var nextSpotIndex: Int {
        min(player.takes.count, 2)
    }

    private var nextExtraPointLabel: String {
        player.takes.count == 1 ? "左侧位" : "右侧位"
    }

    private var spatialMeasurementCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Label("空间测点采集", systemImage: "dot.radiowaves.left.and.right").font(.headline)
                    Spacer()
                    Text("\(player.takes.count) / 3 点")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.mint)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Label("空间测点采集", systemImage: "dot.radiowaves.left.and.right").font(.headline)
                    Text("\(player.takes.count) / 3 点")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.mint)
                }
            }

            PositionView(point: nextSpotIndex, channel: "", completed: player.takes.count)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("多点测量位置示意图")
                .accessibilityValue("已完成 \(player.takes.count) 个测点，共 3 个可选测点")

            if !calibration.message.isEmpty {
                Text(calibration.message).font(.callout).foregroundStyle(.orange)
                if !calibration.busy { PermissionShortcut() }
            }

            if calibration.busy {
                ProgressView("正在播放 22 Hz–20 kHz 对数扫频并分析…").tint(.mint)
                Button(role: .destructive) { calibration.cancel() } label: {
                    Text("立即中止测量")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }.buttonStyle(.bordered)
            } else if player.output?.isBluetooth == true {
                if let main = player.measurement {
                    Text("基准条件：音量 \(Int((main.systemVolume * 100).rounded()))% · \(main.rate) Hz · 目标 \(player.targetProfile.summaryLabel)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    if player.takes.count < 3 {
                        Text(player.takes.count == 1
                             ? "可选多点平均：面向音箱向左平移 15–20 cm 补测左侧位，有助于识别位置相关低频抵消。"
                             : "可选多点平均：回到中心后再向右平移 15–20 cm 补测右侧位，完成三点空间平均。")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("已完成三点空间平均与局部抵消保护。保持主听音位与基准音量，可进行带 EQ 复测。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("带当前 EQ 复测") {
                        requestMeasure(role: .verify, label: "主听音位")
                    }
                    .buttonStyle(PrimaryActionButtonStyle())
                    .disabled(!player.enabled)

                    AdaptiveActionRow {
                        if player.takes.count < 3 {
                            Button {
                                requestMeasure(role: .extraPoint, label: nextExtraPointLabel)
                            } label: {
                                Text("补测\(nextExtraPointLabel)")
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: .infinity, minHeight: 36)
                            }
                        }
                        Button {
                            requestMeasure(role: .main, label: "主听音位")
                        } label: {
                            Text("重测主听音位")
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity, minHeight: 36)
                        }
                    }.buttonStyle(.bordered)
                } else {
                    Text("将 iPhone 置于主听音位耳朵高度，保持底部麦克风无遮挡。蓝牙耳机也可能呈现为 A2DP，请确认当前为外放音箱。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("测量主听音位") {
                        requestMeasure(role: .main, label: "主听音位")
                    }
                    .buttonStyle(PrimaryActionButtonStyle())
                }
            } else {
                Text("通过右上角音频输出按钮选择蓝牙音箱（A2DP）即可开始 1–3 点声学测量。未连接蓝牙音箱时，可直接前往监听台或手动配置十段参量均衡。")
                    .font(.footnote).foregroundStyle(.secondary)
                AdaptiveActionRow {
                    Button { stage = .listen } label: {
                        Label("参考信号监听", systemImage: "headphones")
                            .foregroundStyle(Color(red: 0.02, green: 0.07, blue: 0.12))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    Button { stage = .tune } label: {
                        Label("目标与均衡", systemImage: "slider.horizontal.3")
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .panel()
    }

    // MARK: - Stage 2: Target Curve & 10-Band Equalizer

    private var tuningStage: some View {
        VStack(spacing: 14) {
            targetCurveCard
            equalizerCard
        }
    }

    private var targetCurveCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Label("室内目标曲线", systemImage: "waveform.path.ecg").font(.headline)
                    Spacer()
                    Text(player.targetProfile.summaryLabel)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.mint)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Label("室内目标曲线", systemImage: "waveform.path.ecg").font(.headline)
                    Text(player.targetProfile.summaryLabel)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.mint)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("稳态倾斜斜率（1 kHz 锚点）").font(.caption).foregroundStyle(.secondary)
                Picker("稳态倾斜斜率", selection: Binding(
                    get: { player.targetProfile.slope },
                    set: {
                        var next = player.targetProfile
                        next.slope = $0
                        player.updateTargetProfile(next)
                    }
                )) {
                    ForEach(TargetProfile.Slope.allCases) { s in
                        Text(s.shortLabel).tag(s)
                    }
                }
                .pickerStyle(.segmented)
                Text(player.targetProfile.slope.detailLabel)
                    .font(.caption2).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("低频低架补偿（150 Hz 以下）").font(.caption).foregroundStyle(.secondary)
                Picker("低频低架补偿", selection: Binding(
                    get: { player.targetProfile.bassShelf },
                    set: {
                        var next = player.targetProfile
                        next.bassShelf = $0
                        player.updateTargetProfile(next)
                    }
                )) {
                    ForEach(TargetProfile.BassShelf.allCases) { b in
                        Text(b.shortLabel).tag(b)
                    }
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("自动校正强度").font(.caption).foregroundStyle(.secondary)
                Picker("自动校正强度", selection: Binding(
                    get: { player.targetProfile.strength },
                    set: {
                        var next = player.targetProfile
                        next.strength = $0
                        player.updateTargetProfile(next)
                    }
                )) {
                    ForEach(TargetProfile.Strength.allCases) { st in
                        Text(st.shortLabel).tag(st)
                    }
                }
                .pickerStyle(.segmented)
            }

            Text("调整目标曲线或校正强度将基于已有测点即时重算建议增益，无需重新测量。已存在的复测记录会同步清空以保持目标一致。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .panel()
        .disabled(calibration.busy || player.blindTest != nil)
    }

    private var equalizerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("十段参量均衡", systemImage: "slider.horizontal.3").font(.headline)

            Picker("监听模式", selection: Binding(
                get: { player.auditionMode },
                set: player.setAuditionMode
            )) {
                ForEach(EQPlan.AuditionMode.allCases) { m in
                    Text(m.shortLabel).tag(m)
                }
            }
            .pickerStyle(.segmented)

            Text(String(format: "前级衰减余量  %.1f dB · 三种模式共用（切换无响度跳变）", player.preampDB))
                .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)

            if player.auditionMode == .bassOnly {
                Text("当前仅启用 31–250 Hz 低频房间驻波段，500 Hz 及以上保持直通。")
                    .font(.caption).foregroundStyle(.mint)
            }
            if !player.topBandAvailable {
                Text("当前音频采样率低于 33 kHz，已自动停用 16 kHz 频段。").font(.caption).foregroundStyle(.orange)
            }

            ForEach(player.frequencies.indices, id: \.self) { i in
                bandRow(i)
            }

            AdaptiveActionRow {
                Button { confirmReset = true } label: {
                    Text("重置全部")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                if player.report != nil {
                    Button { player.restoreSuggestion() } label: {
                        Text("恢复测量建议")
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .disabled(player.gains == player.report?.gains && player.auditionMode == .full)
                }
            }.buttonStyle(.bordered)

            AdaptiveActionRow {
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
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                ShareLink(item: exportString) {
                    Label("分享 EQ 配置", systemImage: "square.and.arrow.up")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
            }.buttonStyle(.bordered)
        }
        .panel()
        .disabled(calibration.busy || player.blindTest != nil)
    }

    // MARK: - Stage 3: Reference Signal Monitoring & Blind Test

    private var listeningStage: some View {
        VStack(spacing: 14) {
            referenceMonitorCard
            blindTestCard
        }
    }

    private var sourceBadge: String {
        switch player.source {
        case .builtin: "内置参考信号"
        case .file: "本地参考音频"
        }
    }

    private var hasNonZeroEQ: Bool {
        player.gains.contains(where: { abs($0) >= 0.05 })
    }

    private var referenceMonitorCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Label("参考信号监听", systemImage: "headphones").font(.headline)
                    Spacer()
                    Text(sourceBadge).font(.caption).foregroundStyle(.mint)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Label("参考信号监听", systemImage: "headphones").font(.headline)
                    Text(sourceBadge).font(.caption).foregroundStyle(.mint)
                }
            }
            Text(player.title.isEmpty ? "本地音频" : player.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            Text(player.message).font(.footnote).foregroundStyle(.secondary)

            AdaptiveActionRow(spacing: 8) {
                ForEach(AuditionTrack.allCases) { track in
                    let selected = player.source == .builtin(track)
                    Button {
                        player.selectBuiltIn(track)
                    } label: {
                        Text(track.title)
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.mint : Color.primary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .padding(.horizontal, 6)
                            .background(selected ? Color.mint.opacity(0.16) : Color.white.opacity(0.06),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(selected ? Color.mint.opacity(0.75) : Color.clear, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(player.blindTest != nil)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }

            if player.blindTest == nil {
                Picker("实时对比模式", selection: Binding(
                    get: { player.auditionMode },
                    set: player.setAuditionMode
                )) {
                    ForEach(EQPlan.AuditionMode.allCases) { mode in
                        Text(mode.shortLabel).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            } else {
                Label("盲听进行中：已隐藏监听模式，原声与校正共用相同前级余量。", systemImage: "eye.slash")
                    .font(.caption)
                    .foregroundStyle(.mint)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.mint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            VStack(spacing: 4) {
                Slider(value: Binding(get: { player.currentTime }, set: { player.seek(to: $0) }),
                       in: 0...max(player.duration, 0.1))
                    .disabled(player.blindTest != nil)
                    .accessibilityLabel("播放进度")
                    .accessibilityValue("\(formatTime(player.currentTime))，总长 \(formatTime(player.duration))")
                HStack {
                    Text(formatTime(player.currentTime))
                    Spacer()
                    Text(formatTime(player.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            if player.blindTest == nil {
                AdaptiveActionRow {
                    Button { player.togglePlayPause() } label: {
                        Label(player.isPlaying ? "暂停" : (player.isPaused ? "继续" : "开始监听"),
                              systemImage: player.isPlaying ? "pause.fill" : "play.fill")
                            .foregroundStyle(Color(red: 0.02, green: 0.07, blue: 0.12))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!player.canPlay)

                    Button { player.stop() } label: {
                        Label("停止", systemImage: "stop.fill")
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!player.isPlaying && !player.isPaused)
                }

                AdaptiveActionRow {
                    Button { player.setLoop(!player.loop) } label: {
                        Label(player.loop ? "循环：开" : "循环：关", systemImage: "repeat")
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    Button { importing = true } label: {
                        Label("导入本地音频", systemImage: "folder")
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .panel()
        .disabled(calibration.busy)
    }

    private var blindTestCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Label("三轮盲听偏好校验", systemImage: "ear.badge.checkmark").font(.headline)
                    Spacer()
                    if let blind = player.blindTest {
                        Text("第 \(blind.currentRoundNumber) / \(BlindTest.totalRounds) 轮")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.mint)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Label("三轮盲听偏好校验", systemImage: "ear.badge.checkmark").font(.headline)
                    if let blind = player.blindTest {
                        Text("第 \(blind.currentRoundNumber) / \(BlindTest.totalRounds) 轮")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.mint)
                    }
                }
            }

            if let blind = player.blindTest {
                Text("每轮顺序随机且保持相同前级余量与起播位置。请分别监听两个方案（各 ≥ 0.6 秒），两段均听满后解锁选择。")
                    .font(.footnote).foregroundStyle(.secondary)

                AdaptiveActionRow {
                    ForEach(BlindTest.Slot.allCases, id: \.self) { slot in
                        let active = blind.activeSlot == slot && player.isPlaying
                        let heard = blind.heardSlots.contains(slot)
                        Button {
                            player.auditionBlindSlot(slot)
                        } label: {
                            Label(heard ? "\(slot.label) · 已听" : "监听 \(slot.label)",
                                  systemImage: active ? "speaker.wave.2.fill" : (heard ? "checkmark.circle.fill" : "play.circle"))
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity, minHeight: 40)
                        }
                        .buttonStyle(.bordered)
                        .tint(active || heard ? .mint : .secondary)
                    }
                }

                AdaptiveActionRow {
                    Button {
                        player.voteBlind(choiceSlot: .first)
                    } label: {
                        Text("偏好方案 1").multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 36)
                    }
                    Button {
                        player.voteBlind(choiceSlot: .second)
                    } label: {
                        Text("偏好方案 2").multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 36)
                    }
                    Button {
                        player.voteBlind(choiceSlot: nil)
                    } label: {
                        Text("无明显差异").multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 36)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(!blind.canVote)

                Button(role: .destructive) {
                    player.cancelBlindTest()
                } label: {
                    Text("退出盲听并恢复原模式")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.bordered)
            } else {
                Text("随机隐藏原声与校正方案的映射关系，排除心理预期干扰，客观检验当前 EQ 在所选参考音频上的实际改善。")
                    .font(.footnote).foregroundStyle(.secondary)

                Picker("盲听对比对象", selection: $blindCompareMode) {
                    Text("原声 vs 完整方案").tag(EQPlan.AuditionMode.full)
                    Text("原声 vs 仅低频").tag(EQPlan.AuditionMode.bassOnly)
                }
                .pickerStyle(.segmented)

                Button {
                    player.startBlindTest(compareMode: blindCompareMode)
                } label: {
                    Label("开始三轮盲听校验", systemImage: "shuffle")
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .disabled(!hasNonZeroEQ || !player.canPlay)

                if !hasNonZeroEQ {
                    Text("当前十段增益全为 0 dB，请先完成测量或调整均衡后再开始盲听。")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if let result = player.lastBlindResult {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("最近一次三轮盲听统计").font(.caption.bold()).foregroundStyle(.mint)
                        Text(result.resultHeadline).font(.subheadline.weight(.semibold).monospacedDigit())
                        Text(result.conclusion).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
        .panel()
        .disabled(calibration.busy)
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
        player.cancelBlindTest(silent: true)
        player.stop()
        let correction: [Float]? = req.role == .verify ? player.gains : nil
        let ref: SpeakerTake? = req.role == .main ? nil : player.measurement
        calibration.start(outputID: req.output.id,
                          correction: correction,
                          mode: player.auditionMode,
                          reference: ref) { result in
            player.apply(result, outputID: req.output.id, role: req.role)
        }
    }

    private func bandRow(_ i: Int) -> some View {
        let f = player.frequencies[i]
        let available = i != 9 || player.topBandAvailable
        let activeInMode = available && (player.auditionMode == .full || (player.auditionMode == .bassOnly && f <= EQPlan.bassCeilingHz))
        let freqText = f >= 1000 ? "\(Int(f / 1000)) kHz" : "\(Int(f)) Hz"
        let gainText = !available ? "停用" : String(format: "%+.1f dB", player.gains[i])
        let freqLabel = Text(freqText).fixedSize(horizontal: true, vertical: false)
        let gainLabel = Text(gainText)
            .foregroundStyle(!available ? Color.orange : (activeInMode ? Color.mint : Color.secondary))
            .fixedSize(horizontal: true, vertical: false)
        let slider = Slider(value: Binding(get: { player.gains[i] }, set: { player.setBand(i, $0) }),
                            in: -6...6, step: 0.1)
            .frame(minHeight: 44)
            .accessibilityLabel(freqText)
            .accessibilityValue(gainText)

        let twoLine = VStack(alignment: .leading, spacing: 4) {
            HStack {
                freqLabel
                Spacer()
                gainLabel
            }
            .accessibilityHidden(true)
            slider
        }
        let threeLine = VStack(alignment: .leading, spacing: 4) {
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
        .opacity(activeInMode ? 1 : 0.45)
    }
}

private struct OutputPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .systemMint
        view.activeTintColor = .systemMint
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private extension View {
    func panel() -> some View {
        padding().frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(.white.opacity(0.08), lineWidth: 1)
            )
    }
}
