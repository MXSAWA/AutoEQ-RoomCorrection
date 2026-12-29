import AVFoundation
import Combine
import Foundation

@MainActor
final class LocalPlayer: ObservableObject {
    enum Source: Equatable, Sendable {
        case builtin(AuditionTrack)
        case file(String)
    }

    let frequencies = EQPlan.centers
    @Published private(set) var source: Source = .builtin(.bass)
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var isPaused: Bool = false
    @Published private(set) var loop: Bool = true
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = AuditionTrack.durationSeconds
    @Published private(set) var title: String = AuditionTrack.bass.title
    @Published private(set) var message: String = AuditionTrack.bass.subtitle
    @Published private(set) var enabled: Bool = true
    @Published private(set) var gains: [Float] = Array(repeating: 0, count: 10)
    @Published private(set) var preampDB: Float = 0
    @Published private(set) var output: Output?
    @Published private(set) var measurement: SpeakerTake?
    @Published private(set) var verification: Verification?
    var report: SpeakerProbe.Report? { measurement?.report }
    var canPlay: Bool {
        switch source {
        case .builtin: true
        case .file: audioFile != nil
        }
    }
    var activeSampleRate: Double {
        switch source {
        case .builtin: AuditionTrack.sampleRate
        case .file: audioFile?.processingFormat.sampleRate ?? AuditionTrack.sampleRate
        }
    }
    private var measuredOutput: String?
    private var playingOutput: String?
    private var playbackActive = false
    private let engine = AVAudioEngine()
    private var builtInBuffers: [AuditionTrack: AVAudioPCMBuffer] = [:]
    private var startFrameOffset: AVAudioFramePosition = 0
    nonisolated(unsafe) private var progressTask: Task<Void, Never>?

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
        if (isPlaying || isPaused), let playingOutput, next?.id != playingOutput {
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
        if !isPlaying && !isPaused {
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
        progressTask?.cancel()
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
        if isPlaying || isPaused { stop() }
        measurement = nil
        verification = nil
        measuredOutput = nil
        gains = Array(repeating: 0, count: 10)
        applyEQ()
        message = "已重置均衡器"
    }

    func selectBuiltIn(_ track: AuditionTrack) {
        let resumePlayback = isPlaying
        stop()
        releaseFile()
        source = .builtin(track)
        title = track.title
        duration = AuditionTrack.durationSeconds
        currentTime = 0
        startFrameOffset = 0
        applyEQ()
        message = track.subtitle
        if resumePlayback { play(from: 0) }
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
                fallbackToBuiltIn(status: "请选择采样率至少为 32 kHz 的单声道或立体声音频。")
                return
            }
            scopedURL = url; hasScope = access; audioFile = file
            source = .file(url.lastPathComponent)
            title = url.lastPathComponent
            duration = Double(file.length) / file.processingFormat.sampleRate
            currentTime = 0
            startFrameOffset = 0
            applyEQ()
            message = "已加载本地音频"
        } catch {
            if access { url.stopAccessingSecurityScopedResource() }
            fallbackToBuiltIn(status: "无法加载音频文件，已保持内置试音。")
        }
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else if isPaused {
            resume()
        } else {
            play(from: currentTime)
        }
    }

    func pause() {
        guard isPlaying else { return }
        currentTime = sampleProgress()
        player.pause()
        isPlaying = false
        isPaused = true
        stopProgressTicker()
        message = "已暂停"
    }

    func resume() {
        guard isPaused else {
            play(from: currentTime)
            return
        }
        refreshOutput()
        guard let output else {
            stop()
            message = "请先选择一个音频输出设备。"
            return
        }
        if let playingOutput, output.id != playingOutput {
            stop()
            message = "输出设备已切换，已停止播放。"
            return
        }
        guard engine.isRunning else {
            play(from: currentTime)
            return
        }
        player.play()
        isPlaying = true
        isPaused = false
        startProgressTicker()
        message = "正在播放"
    }

    func setLoop(_ value: Bool) {
        guard loop != value else { return }
        loop = value
        if isPlaying {
            let pos = sampleProgress()
            play(from: pos)
        }
    }

    func seek(to seconds: Double) {
        guard duration > 0, seconds.isFinite else { return }
        let upper = max(0, duration - 0.05)
        let target = min(max(0, seconds), upper)
        currentTime = target
        startFrameOffset = AVAudioFramePosition((target * activeSampleRate).rounded())
        if isPlaying {
            play(from: target)
        } else if isPaused {
            isPaused = false
        }
    }

    func play() {
        if isPaused {
            resume()
        } else {
            let startAt = currentTime >= max(0, duration - 0.1) ? 0 : currentTime
            play(from: startAt)
        }
    }

    func play(from seconds: Double) {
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
            let clamped = min(max(0, seconds.isFinite ? seconds : 0), max(0, duration - 0.05))
            gen &+= 1
            let id = gen

            switch source {
            case .builtin(let track):
                guard let full = buffer(for: track) else {
                    stop()
                    message = "无法生成内置试音信号。"
                    return
                }
                let format = full.format
                let startFrame = min(AVAudioFramePosition((clamped * format.sampleRate).rounded()),
                                     max(0, AVAudioFramePosition(full.frameLength) - 1))
                startFrameOffset = startFrame
                currentTime = Double(startFrame) / format.sampleRate
                connectGraph(format: format)
                try engine.start()
                if loop {
                    if startFrame == 0 {
                        player.scheduleBuffer(full, at: nil, options: .loops, completionHandler: nil)
                    } else if let tail = sliceBuffer(full, from: startFrame) {
                        player.scheduleBuffer(tail, at: nil, options: [], completionHandler: nil)
                        player.scheduleBuffer(full, at: nil, options: .loops, completionHandler: nil)
                    } else {
                        player.scheduleBuffer(full, at: nil, options: .loops, completionHandler: nil)
                    }
                } else {
                    let clip = sliceBuffer(full, from: startFrame) ?? full
                    player.scheduleBuffer(clip, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
                        Task { @MainActor in
                            guard let self, self.gen == id else { return }
                            self.stop()
                            self.message = "播放完成"
                        }
                    }
                }

            case .file:
                guard let file = audioFile else {
                    stop()
                    message = "请先选择本地音频文件"
                    return
                }
                let format = file.processingFormat
                let startFrame = min(AVAudioFramePosition((clamped * format.sampleRate).rounded()),
                                     max(0, file.length - 1))
                let remaining = max(1, file.length - startFrame)
                let count = AVAudioFrameCount(min(Int64(UInt32.max), remaining))
                startFrameOffset = startFrame
                currentTime = Double(startFrame) / format.sampleRate
                connectGraph(format: format)
                try engine.start()
                player.scheduleSegment(file, startingFrame: startFrame, frameCount: count, at: nil,
                                       completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.gen == id else { return }
                        if self.loop {
                            self.play(from: 0)
                        } else {
                            self.stop()
                            self.message = "播放完成"
                        }
                    }
                }
            }

            player.play()
            isPlaying = true
            isPaused = false
            startProgressTicker()
            message = "正在播放"
        } catch {
            stop()
            message = "播放失败，请检查文件和输出设备。"
        }
    }

    func stop() {
        stopInternal()
        engine.stop()
        playingOutput = nil
        currentTime = 0
        startFrameOffset = 0
        if playbackActive {
            playbackActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        message = "已停止"
    }

    func close() {
        stop()
        releaseFile()
        source = .builtin(.bass)
        title = AuditionTrack.bass.title
        duration = AuditionTrack.durationSeconds
        message = "已关闭"
    }

    var topBandAvailable: Bool { activeSampleRate * 0.49 > 16_000 }

    private func applyEQ() {
        let plan = EQPlan(gains: gains, sampleRate: activeSampleRate)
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

    private func stopInternal() {
        gen &+= 1
        stopProgressTicker()
        player.stop()
        isPlaying = false
        isPaused = false
    }

    private func fallbackToBuiltIn(status: String) {
        source = .builtin(.bass)
        title = AuditionTrack.bass.title
        duration = AuditionTrack.durationSeconds
        currentTime = 0
        startFrameOffset = 0
        applyEQ()
        message = status
    }

    private func buffer(for track: AuditionTrack) -> AVAudioPCMBuffer? {
        if let cached = builtInBuffers[track] { return cached }
        guard let created = track.makeBuffer(sampleRate: AuditionTrack.sampleRate) else { return nil }
        builtInBuffers[track] = created
        return created
    }

    private func sliceBuffer(_ full: AVAudioPCMBuffer, from startFrame: AVAudioFramePosition) -> AVAudioPCMBuffer? {
        let total = Int(full.frameLength)
        let offset = min(max(0, Int(startFrame)), max(0, total - 1))
        if offset == 0 { return full }
        let remaining = total - offset
        guard remaining > 0,
              let out = AVAudioPCMBuffer(pcmFormat: full.format, frameCapacity: AVAudioFrameCount(remaining)),
              let srcChannels = full.floatChannelData,
              let dstChannels = out.floatChannelData else { return nil }
        let channelCount = Int(full.format.channelCount)
        for ch in 0..<channelCount {
            dstChannels[ch].update(from: srcChannels[ch].advanced(by: offset), count: remaining)
        }
        out.frameLength = AVAudioFrameCount(remaining)
        return out
    }

    private func sampleProgress() -> Double {
        guard let nodeTime = player.lastRenderTime,
              let playerTime = player.playerTime(forNodeTime: nodeTime),
              activeSampleRate > 0 else { return currentTime }
        let elapsed = Double(startFrameOffset + playerTime.sampleTime) / activeSampleRate
        guard duration > 0 else { return max(0, elapsed) }
        if loop {
            let wrapped = elapsed.truncatingRemainder(dividingBy: duration)
            return wrapped < 0 ? wrapped + duration : wrapped
        }
        return min(duration, max(0, elapsed))
    }

    private func startProgressTicker() {
        stopProgressTicker()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, let self, self.isPlaying else { break }
                self.currentTime = self.sampleProgress()
            }
        }
    }

    private func stopProgressTicker() {
        progressTask?.cancel()
        progressTask = nil
    }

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
                guard let self, self.isPlaying || self.isPaused else { return }
                self.stop(); self.message = "播放已中断"
            }
        })
        tokens.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshOutput() }
        })
    }
}
