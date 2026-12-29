import AVFoundation
import Combine
import Foundation

/// 轻量级实时环境底噪预检表（对标桌面端「检查电平」，仅在用户手动触发时开启麦克风监听）。
@MainActor
final class AmbientMeter: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var levelDB: Double = -72.0
    @Published private(set) var status = ""

    private var engine: AVAudioEngine?
    private var tapInstalled = false

    var qualityLabel: String {
        guard active else { return "点击检测当前环境底噪，确认麦克风正常收音。" }
        if levelDB < -46 { return "环境安静（\(Int(levelDB.rounded())) dBFS），适合直接扫频测量。" }
        if levelDB < -30 { return "底噪适中（\(Int(levelDB.rounded())) dBFS），建议音箱音量 55%–70%。" }
        return "环境偏吵（\(Int(levelDB.rounded())) dBFS），请先暂停周边噪声再测量。"
    }

    var isQuiet: Bool { levelDB < -46 }
    var isLoud: Bool { levelDB >= -30 }

    func toggle() {
        if active { stop() } else { Task { await start() } }
    }

    func start() async {
        guard !active else { return }
        status = ""
        guard await AVAudioApplication.requestRecordPermission() else {
            status = "未获得麦克风权限，请在“设置”中开启。"
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.allowBluetoothA2DP])
            try session.setActive(true)
            if session.currentRoute.inputs.first?.portType != .builtInMic,
               let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try session.setPreferredInput(mic)
            }
            let eng = AVAudioEngine()
            let input = eng.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.channelCount > 0, !format.isInterleaved else {
                status = "麦克风格式不可用。"
                return
            }
            input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buf, _ in
                guard let ch = buf.floatChannelData?[0], buf.frameLength > 0 else { return }
                let n = Int(buf.frameLength)
                var sumSq = 0.0
                for i in 0..<n {
                    let v = Double(ch[i])
                    sumSq += v * v
                }
                let rms = sqrt(sumSq / Double(n))
                let db = max(-80.0, min(0.0, 20.0 * log10(max(rms, 1e-4))))
                Task { @MainActor [weak self] in
                    guard let self, self.active else { return }
                    self.levelDB = self.levelDB * 0.65 + db * 0.35
                }
            }
            tapInstalled = true
            engine = eng
            try eng.start()
            active = true
        } catch {
            stop()
            status = "无法启动麦克风电平监测。"
        }
    }

    func stop() {
        if tapInstalled {
            engine?.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine?.stop()
        engine = nil
        if active {
            active = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
