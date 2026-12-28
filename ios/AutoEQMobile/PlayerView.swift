import SwiftUI
import UniformTypeIdentifiers

struct PlayerView: View {
    @StateObject private var player = LocalPlayer()
    @Environment(\.scenePhase) private var scenePhase
    @State private var importing = false
    @StateObject private var calibration = SpeakerCalibration()
    @State private var confirmSpeaker = false

    private let navy = Color(red: 0.04, green: 0.09, blue: 0.17)
    private let panel = Color(red: 0.08, green: 0.15, blue: 0.26)
    private let mint = Color(red: 0.36, green: 0.92, blue: 0.75)

    var body: some View {
        ZStack {
            LinearGradient(colors: [navy, Color(red: 0.02, green: 0.05, blue: 0.10)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            ScrollView {
                VStack(spacing: 14) {
                    Text("本地播放").font(.largeTitle.bold()).foregroundColor(mint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 10) {
                        Label("蓝牙音箱自动调音", systemImage: "hifispeaker.2.fill").font(.headline)
                        Text("连接音箱后，在控制中心选中它。把手机放在主听位，保持麦克风无遮挡。仅作单点音色调整。")
                            .font(.footnote).foregroundStyle(.secondary)
                        if !calibration.message.isEmpty {
                            Text(calibration.message).font(.callout)
                        }
                        if calibration.busy {
                            Button("停止测量", role: .destructive) { calibration.cancel() }
                        } else {
                            Button("测量蓝牙音箱") { confirmSpeaker = true }
                        }
                    }.padding().frame(maxWidth: .infinity, alignment: .leading)
                        .background(panel, in: RoundedRectangle(cornerRadius: 16))
                    VStack(alignment: .leading, spacing: 10) {
                        Text(player.title.isEmpty ? "尚未选择音频" : player.title)
                            .font(.headline).foregroundColor(.white).lineLimit(1)
                        if !player.message.isEmpty {
                            Text(player.message).font(.footnote).foregroundColor(.white.opacity(0.7))
                        }
                        HStack(spacing: 10) {
                            Button { importing = true } label: { Label("导入音频", systemImage: "folder") }
                            Button { player.isPlaying ? player.stop() : player.play() } label: {
                                Label(player.isPlaying ? "停止" : "播放", systemImage: player.isPlaying ? "stop.fill" : "play.fill")
                            }
                        }
                        .buttonStyle(.borderedProminent).tint(mint).foregroundColor(navy)
                        .disabled(calibration.busy)
                    }
                    .padding().frame(maxWidth: .infinity, alignment: .leading)
                    .background(panel, in: RoundedRectangle(cornerRadius: 16))

                    VStack(spacing: 8) {
                        HStack {
                            Toggle("启用均衡器", isOn: Binding(get: { player.enabled }, set: { player.setEnabled($0) }))
                            Button("重置") { player.reset() }.foregroundColor(mint)
                        }
                        .foregroundColor(.white).tint(mint)
                        ForEach(Array(player.frequencies.enumerated()), id: \.offset) { i, f in
                            HStack {
                                Text(f >= 1000 ? String(format: "%gk", f / 1000) : String(format: "%g", f))
                                    .font(.caption.monospacedDigit()).foregroundColor(.white.opacity(0.8))
                                    .frame(width: 40, alignment: .leading)
                                Slider(value: Binding(get: { i < player.gains.count ? player.gains[i] : 0 },
                                                      set: { player.setBand(i, $0) }), in: -6...6, step: 0.5)
                                    .tint(mint)
                                Text(String(format: "%+.1f dB", i < player.gains.count ? player.gains[i] : 0))
                                    .font(.caption.monospacedDigit()).foregroundColor(mint)
                                    .frame(width: 62, alignment: .trailing)
                            }
                        }
                        .disabled(!player.enabled)
                    }
                    .disabled(calibration.busy)
                    .padding().background(panel, in: RoundedRectangle(cornerRadius: 16))

                    Text("均衡器仅对本页面播放的音频生效。提升频段时会预留音量余量，切回原声前请注意音量。")
                        .font(.footnote).foregroundColor(.white.opacity(0.6)).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding()
            }
        }
        .preferredColorScheme(.dark)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result { player.load(url) }
        }
        .alert("确认使用外放蓝牙音箱？", isPresented: $confirmSpeaker) {
            Button("取消", role: .cancel) {}
            Button("播放测试音") {
                player.stop()
                calibration.start { gains in
                    for (i, db) in gains.enumerated() { player.setBand(i, db) }
                    player.setEnabled(true)
                }
            }
        } message: {
            Text("不要佩戴耳机。请确认系统输出为外放音箱，先将音量调低。测试音约 4 秒，测量成功会替换本页十段 EQ。手机麦克风未经标定。")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { calibration.cancel(); player.close() }
        }
        .onDisappear { calibration.cancel(); player.close() }
    }
}
