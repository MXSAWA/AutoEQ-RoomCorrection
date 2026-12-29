import AVFoundation
import Combine
import Foundation

@MainActor
final class LocalPlayer: ObservableObject {
    let frequencies = EQPlan.centers
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var title: String = ""
    @Published private(set) var message: String = "请选择本地音频文件"
    @Published private(set) var enabled: Bool = true
    @Published private(set) var gains: [Float] = Array(repeating: 0, count: 10)
    @Published private(set) var preampDB: Float = 0
    @Published private(set) var output: Output?
    @Published private(set) var measurement: SpeakerTake?
    @Published private(set) var verification: Verification?
    var report: SpeakerProbe.Report? { measurement?.report }
    private var measuredOutput: String?
    private var playingOutput: String?
    private var playbackActive = false
    private let engine = AVAudioEngine()

    struct Output: Equatable {
        let id, name: String
        let isBluetooth: Bool
    }

    private static func currentOutput() -> Output? {
        let route = AVAudioSession.sharedInstance().currentRoute
        guard route.outputs.count == 1, let port = route.outputs.first else { return nil }
        return Output(id: port.uid, name: port.portName, isBluetooth: port.portType == .bluetoothA2DP)
    }

    func refreshOutput() {
        let next = Self.currentOutput()
        if isPlaying, let playingOutput, next?.id != playingOutput {
            stop()
            message = "输出设备已切换，已停止播放。"
        }
        output = next
        if let measuredOutput, next?.id != measuredOutput {
            reset()
            message = "输出设备已切换，已清除前一台音箱的校正。"
        }
    }

    func prepare() {
        if !isPlaying {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        }
        refreshOutput()
    }

    func apply(_ result: SpeakerTake, outputID: String, verifying: Bool) {
        refreshOutput()
        guard output?.id == outputID, output?.isBluetooth == true else {
            message = "输出设备已变更，未应用测量结果。"
            return
        }
        if verifying {
            guard let measurement, measuredOutput == outputID else {
                message = "初测结果已失效，请重新测量。"
                return
            }
            verification = Verification(reference: measurement, measured: result)
            message = verification == nil ? "两次测量可比较的数据不足，请重新测量。" : "已完成带 EQ 复测，保留当前调音参数。"
            return
        }
        measurement = result
        verification = nil
        measuredOutput = outputID
        gains = result.report.gains
        enabled = true
        applyEQ()
        message = "已载入音箱测量结果"
    }

    func loadPreset(_ preset: PresetStore.Preset) {
        refreshOutput()
        guard let output else { message = "请先选择输出设备。"; return }
        measuredOutput = output.id
        measurement = nil
        verification = nil
        gains = preset.gains
        enabled = true
        applyEQ()
        message = "已应用预设「\(preset.name)」"
    }

    func restoreSuggestion() {
        guard let report else { return }
        verification = nil
        gains = report.gains
        enabled = true
        applyEQ()
    }

    private let player = AVAudioPlayerNode()
    private let eq = AVAudioUnitEQ(numberOfBands: 10)
    private var audioFile: AVAudioFile?
    private var gen: UInt64 = 0
    nonisolated(unsafe) private var scopedURL: URL?
    nonisolated(unsafe) private var hasScope = false
    nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []

    init() {
        engine.attach(player)
        engine.attach(eq)
        observeSession()
        refreshOutput()
    }

    deinit {
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
        if hasScope, let url = scopedURL { url.stopAccessingSecurityScopedResource() }
    }

    func setEnabled(_ value: Bool) { enabled = value; applyEQ() }

    func setBand(_ i: Int, _ db: Float) {
        guard gains.indices.contains(i), db.isFinite else { return }
        verification = nil
        gains[i] = min(6, max(-6, db))
        applyEQ()
    }

    func reset() {
        if isPlaying { stop() }
        measurement = nil
        verification = nil
        measuredOutput = nil
        gains = Array(repeating: 0, count: 10)
        applyEQ()
        message = "已重置均衡器"
    }

    func load(_ url: URL) {
        stop()
        releaseFile()
        let access = url.startAccessingSecurityScopedResource()
        do {
            let file = try AVAudioFile(forReading: url)
            guard (1...2).contains(file.processingFormat.channelCount), file.length > 0,
                  file.processingFormat.sampleRate >= 32_000 else {
                if access { url.stopAccessingSecurityScopedResource() }
                title = ""
                message = "请选择采样率至少为 32 kHz 的单声道或立体声音频。"
                return
            }
            scopedURL = url; hasScope = access; audioFile = file
            applyEQ()
            title = url.lastPathComponent
            message = "已加载音频"
        } catch {
            if access { url.stopAccessingSecurityScopedResource() }
            title = ""
            message = "无法加载音频文件"
        }
    }

    func play() {
        guard let file = audioFile else { message = "请先选择本地音频文件"; return }
        stopInternal()
        do {
            let expected = output
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playback, mode: .default)
            try s.setActive(true)
            playbackActive = true
            refreshOutput()
            guard let output else {
                stop()
                message = "请先选择一个音频输出设备。"
                return
            }
            if let expected, expected.isBluetooth, output.id != expected.id {
                stop()
                message = "蓝牙输出已切换，未开始播放。请核对当前设备后重试。"
                return
            }
            playingOutput = output.id
            connectGraph(format: file.processingFormat)
            try engine.start()
            gen &+= 1; let id = gen
            player.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.gen == id else { return }
                    self.stop(); self.message = "播放完成"
                }
            }
            player.play(); isPlaying = true; message = "正在播放"
        } catch {
            stop(); message = "播放失败，请检查文件和输出设备。"
        }
    }

    func stop() {
        stopInternal()
        engine.stop()
        playingOutput = nil
        if playbackActive {
            playbackActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        message = "已停止"
    }

    func close() {
        stop()
        releaseFile()
        title = ""
        message = "已关闭"
    }

    var topBandAvailable: Bool { (audioFile?.processingFormat.sampleRate ?? 48_000) * 0.49 > 16_000 }

    private func applyEQ() {
        let plan = EQPlan(gains: gains, sampleRate: audioFile?.processingFormat.sampleRate ?? 48000)
        preampDB = plan.preampDB
        plan.apply(to: eq, enabled: enabled)
    }

    private func connectGraph(format: AVAudioFormat) {
        if engine.isRunning { engine.stop() }
        engine.disconnectNodeOutput(player); engine.disconnectNodeOutput(eq)
        engine.connect(player, to: eq, format: format)
        engine.connect(eq, to: engine.mainMixerNode, format: format)
        applyEQ(); engine.prepare()
    }

    private func stopInternal() { gen &+= 1; player.stop(); isPlaying = false }

    private func releaseFile() {
        audioFile = nil
        if hasScope, let url = scopedURL { url.stopAccessingSecurityScopedResource() }
        scopedURL = nil; hasScope = false
    }

    private func observeSession() {
        let nc = NotificationCenter.default
        tokens.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            guard let r = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: r) == .began else { return }
            Task { @MainActor in
                guard let self, self.isPlaying else { return }
                self.stop(); self.message = "播放已中断"
            }
        })
        tokens.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshOutput() }
        })
    }
}
