import AVFoundation
import Combine
import Foundation

@MainActor
final class LocalPlayer: ObservableObject {
    let frequencies: [Float] = [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var title: String = ""
    @Published private(set) var message: String = "请选择本地音频文件"
    @Published private(set) var enabled: Bool = true
    @Published private(set) var gains: [Float] = Array(repeating: 0, count: 10)
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let eq = AVAudioUnitEQ(numberOfBands: 10)
    private var audioFile: AVAudioFile?
    private var gen: UInt64 = 0
    nonisolated(unsafe) private var scopedURL: URL?
    nonisolated(unsafe) private var hasScope = false
    nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []

    init() {
        for (i, f) in frequencies.enumerated() {
            let b = eq.bands[i]
            b.filterType = .parametric; b.frequency = f; b.bandwidth = 1.0; b.gain = 0; b.bypass = false
        }
        engine.attach(player)
        engine.attach(eq)
        observeSession()
    }

    deinit {
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
        if hasScope, let url = scopedURL { url.stopAccessingSecurityScopedResource() }
    }

    func setEnabled(_ value: Bool) { enabled = value; applyEQ() }

    func setBand(_ i: Int, _ db: Float) {
        guard gains.indices.contains(i) else { return }
        gains[i] = min(6, max(-6, db))
        applyEQ()
    }

    func reset() {
        gains = Array(repeating: 0, count: 10)
        applyEQ()
        message = "已重置均衡器"
    }

    func load(_ url: URL) {
        stopInternal()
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
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playback, mode: .default)
            try s.setActive(true)
            if !engine.isRunning { connectGraph(format: file.processingFormat); try engine.start() }
            gen &+= 1; let id = gen
            player.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.gen == id else { return }
                    self.isPlaying = false; self.message = "播放完成"
                }
            }
            player.play(); isPlaying = true; message = "正在播放"
        } catch {
            isPlaying = false; message = "播放失败"
        }
    }

    func stop() {
        stopInternal()
        engine.stop()
        message = "已停止"
    }

    func close() {
        stopInternal()
        if engine.isRunning { engine.stop() }
        releaseFile(); title = ""
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        message = "已关闭"
    }

    private func applyEQ() {
        // Adjacent parametric bands overlap. Allow extra headroom for boosts
        // and restore unity gain when the EQ is disabled.
        let peak = max(0, gains.max() ?? 0)
        eq.globalGain = enabled && peak > 0 ? -(peak * 1.5 + 1) : 0
        let limit = Float(audioFile?.processingFormat.sampleRate ?? 48000) * 0.49
        for i in frequencies.indices {
            eq.bands[i].gain = gains[i]
            eq.bands[i].bypass = !enabled || frequencies[i] >= limit
        }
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
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                self.stopInternal(); self.message = "播放已中断"
            }
        })
        tokens.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] n in
            guard let r = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: r) == .oldDeviceUnavailable else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                self.stopInternal(); self.message = "音频输出已断开"
            }
        })
    }
}
