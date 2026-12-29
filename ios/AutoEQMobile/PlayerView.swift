import SwiftUI
import AVKit
import UIKit
import UniformTypeIdentifiers

struct PlayerView: View {
    @StateObject private var player = LocalPlayer()
    @StateObject private var calibration = SpeakerCalibration()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var importing = false
    @State private var presets = false
    @State private var verify = false
    @State private var confirmedOutput: LocalPlayer.Output?
    @State private var confirmReset = false
    @State private var copiedEQ = false

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.04, green: 0.12, blue: 0.21),
                                    Color(red: 0.02, green: 0.05, blue: 0.10)],
                           startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 14) {
                    speaker
                    playback
                    if let report = player.report {
                        MeasurementCard(report: report,
                                        verification: player.verification,
                                        speakerName: player.output?.name,
                                        preampDB: player.preampDB)
                    }
                    equalizer
                    Text("EQ 只处理本页试听与导入的本地音频。对比原声与校正时共用预衰减，不修改原文件或其他 App 的音频；如需给其他播放器或音箱 App 使用，可点上方按钮复制或分享十段参数。")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.padding()
            }
        }
        .navigationTitle("音箱与本地播放")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("预设") { presets = true }
                    .disabled(calibration.busy)
            }
        }
        .sheet(isPresented: $presets) { PresetView(player: player) }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result { player.load(url) }
        }
        .alert(verify ? "带当前 EQ 复测？" : "确认使用外放蓝牙音箱？", isPresented: Binding(
            get: { confirmedOutput != nil }, set: { if !$0 { confirmedOutput = nil } }
        ), presenting: confirmedOutput) { output in
            Button("取消", role: .cancel) {}
            Button("播放测试音") { measure(output) }
        } message: { output in
            Text("将从「\(output.name)」播放约 4 秒测试音。请确认这是外放音箱，摘下耳机，先调低音量。" +
                 (verify ? "保持原位置、朝向和音量，复测不会替换 EQ。" : "测量成功会替换当前参数。手机麦克风未经单独标定。"))
        }
        .alert("重置均衡器？", isPresented: $confirmReset) {
            Button("重置", role: .destructive) { player.reset() }
            Button("取消", role: .cancel) {}
        } message: { Text("停止播放，清空本页测量结果并恢复 0 dB。已保存的预设不受影响。") }
        .onAppear { player.prepare() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                confirmedOutput = nil
                calibration.cancel()
                player.stop()
            } else if phase == .active && !calibration.busy {
                player.prepare()
            }
        }
        .onDisappear { calibration.cancel(); player.close() }
    }

    private func requestTest(verifying: Bool) {
        player.refreshOutput()
        guard let output = player.output, output.isBluetooth else { return }
        verify = verifying
        confirmedOutput = output
    }

    private func measure(_ output: LocalPlayer.Output) {
        let checking = verify
        if checking && (!player.enabled || player.measurement == nil) { return }
        player.stop()
        calibration.start(outputID: output.id, correction: checking ? player.gains : nil,
                          reference: checking ? player.measurement : nil) { result in
            player.apply(result, outputID: output.id, verifying: checking)
        }
    }

    private var speaker: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("当前输出").font(.caption).foregroundStyle(.secondary)
                    Label(player.output?.name ?? "请选择输出", systemImage: "hifispeaker.2.fill")
                        .font(.headline)
                }
                Spacer()
                OutputPicker().frame(width: 44, height: 44).disabled(calibration.busy)
                    .accessibilityLabel("选择音频输出")
            }
            if !calibration.message.isEmpty {
                Text(calibration.message).font(.callout)
                if !calibration.busy { PermissionShortcut() }
            }
            if calibration.busy {
                ProgressView().tint(.mint)
                Button(role: .destructive) { calibration.cancel() } label: {
                    Text("立即停止测量")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }.buttonStyle(.bordered)
            } else if player.output?.isBluetooth == true {
                Text("将手机放在耳朵高度，保持麦克风无遮挡。蓝牙耳机也可能被识别为 A2DP，请只测外放音箱。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let measurement = player.measurement {
                    Text("初测音量 \(Int((measurement.systemVolume * 100).rounded()))% · \(measurement.rate) Hz")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("带当前 EQ 复测") { requestTest(verifying: true) }
                        .buttonStyle(PrimaryActionButtonStyle()).disabled(!player.enabled)
                    Button { requestTest(verifying: false) } label: {
                        Text("重新测量原声")
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }.buttonStyle(.bordered)
                } else {
                    Button("测量蓝牙音箱") { requestTest(verifying: false) }
                        .buttonStyle(PrimaryActionButtonStyle())
                }
            } else {
                Text("选择蓝牙音箱（A2DP）后可测量。未连接蓝牙音箱时，也可直接用下方内置试音或本地文件体验十段 EQ。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }.panel()
    }

    private var sourceBadge: String {
        switch player.source {
        case .builtin: "内置免版权试音"
        case .file: "本地音频"
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        return String(format: "%d:%02d", clamped / 60, clamped % 60)
    }

    private var exportString: String {
        AcousticSummary.exportText(gains: player.gains,
                                   preampDB: player.preampDB,
                                   speakerName: player.output?.name,
                                   report: player.report,
                                   verification: player.verification)
    }

    private var playback: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Label("A/B 快速试听", systemImage: "headphones").font(.headline)
                    Spacer()
                    Text(sourceBadge).font(.caption).foregroundStyle(.mint)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Label("A/B 快速试听", systemImage: "headphones").font(.headline)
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
                            .font(.subheadline.weight(selected ? .semibold : .regular))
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
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }

            Picker("听感对比", selection: Binding(get: { player.enabled }, set: player.setEnabled)) {
                Text("A 原声").tag(false)
                Text("B 校正后").tag(true)
            }
            .pickerStyle(.segmented)

            VStack(spacing: 4) {
                Slider(value: Binding(get: { player.currentTime }, set: { player.seek(to: $0) }),
                       in: 0...max(player.duration, 0.1))
                    .accessibilityLabel("试听进度")
                    .accessibilityValue("\(formatTime(player.currentTime))，总长 \(formatTime(player.duration))")
                HStack {
                    Text(formatTime(player.currentTime))
                    Spacer()
                    Text(formatTime(player.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            AdaptiveActionRow {
                Button { player.togglePlayPause() } label: {
                    Label(player.isPlaying ? "暂停" : (player.isPaused ? "继续" : "试听"),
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
                    Label("导入本地文件", systemImage: "folder")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
            }
            .buttonStyle(.bordered)
        }.panel().disabled(calibration.busy)
    }

    private var equalizer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("启用十段 EQ", isOn: Binding(get: { player.enabled }, set: player.setEnabled))
                .font(.headline)
            Text(String(format: "原声与校正共用预衰减  %.1f dB", player.preampDB))
                .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            if !player.topBandAvailable {
                Text("当前文件的采样率较低，已停用 16 kHz。").font(.caption).foregroundStyle(.orange)
            }
            ForEach(player.frequencies.indices, id: \.self) { i in
                bandRow(i)
            }
            AdaptiveActionRow {
                Button { confirmReset = true } label: {
                    Text("重置")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                if player.report != nil {
                    Button { player.restoreSuggestion() } label: {
                        Text("恢复测量建议")
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .disabled(player.gains == player.report?.gains && player.enabled)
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
                    Label(copiedEQ ? "已复制 EQ" : "复制 EQ 参数",
                          systemImage: copiedEQ ? "checkmark" : "doc.on.doc")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                ShareLink(item: exportString) {
                    Label("分享 EQ 参数", systemImage: "square.and.arrow.up")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
            }.buttonStyle(.bordered)
        }.panel().disabled(calibration.busy)
    }

    private func bandRow(_ i: Int) -> some View {
        let f = player.frequencies[i]
        let active = i != 9 || player.topBandAvailable
        let freqText = f >= 1000 ? "\(Int(f / 1000)) kHz" : "\(Int(f)) Hz"
        let gainText = active ? String(format: "%+.1f dB", player.gains[i]) : "停用"
        let freqLabel = Text(freqText).fixedSize(horizontal: true, vertical: false)
        let gainLabel = Text(gainText)
            .foregroundStyle(active ? Color.mint : Color.orange)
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
        .disabled(!player.enabled || !active)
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
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20))
    }
}
