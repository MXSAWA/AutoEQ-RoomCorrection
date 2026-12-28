import AVFoundation
import Accelerate

enum MeasurementMicError: LocalizedError {
    case denied, noMic, format, timeout, stopped, lost(String)
    var errorDescription: String? {
        switch self {
        case .denied: "未获得麦克风权限，请在“设置”中开启"
        case .noMic: "无法使用内置麦克风"
        case .format: "不支持的音频格式"
        case .timeout: "麦克风没有数据"
        case .stopped: "录音已停止"
        case .lost(let reason): reason == "interrupted" ? "录音被中断" : "音频输入已改变"
        }
    }
}

private final class TapState: @unchecked Sendable {
    private let lock = NSLock()
    private let buffer: CaptureBuffer
    private let every: Int
    private var active = true, started = false, next: Int64 = 0, peak: Float = 0, count = 0
    init(buffer: CaptureBuffer, every: Int) { self.buffer = buffer; self.every = max(every, 1) }
    func deactivate() { lock.withLock { active = false } }
    func ingest(_ data: UnsafePointer<Float>, _ n: Int, _ t: Int64) -> (first: Bool, meter: Float?)? {
        lock.withLock {
            guard active, t >= 0, !started || t >= next else { return nil }
            let first = !started
            started = true
            next = t + Int64(n)
            buffer.push(data, frames: n, sampleTime: t)
            var p: Float = 0
            vDSP_maxmgv(data, 1, &p, vDSP_Length(n))
            peak = max(peak, p)
            count += n
            guard count >= every else { return (first, nil) }
            defer { peak = 0; count = 0 }
            return (first, peak)
        }
    }
}

@MainActor
final class MeasurementMic {
    let buffer = CaptureBuffer()
    var onFailure: ((String) -> Void)?
    var onMeter: ((Float) -> Void)?
    private var engine: AVAudioEngine?
    private var tap: TapState?
    private var observers: [NSObjectProtocol] = []
    private var pending: CheckedContinuation<Int, Error>?
    private var generation = 0
    private var sessionActive = false
    private var running = false

    func start() async throws -> Int {
        teardown()
        let gen = generation
        guard await AVAudioApplication.requestRecordPermission() else { throw MeasurementMicError.denied }
        guard gen == generation else { throw MeasurementMicError.stopped }
        do {
            try configure(gen)
            return try await withCheckedThrowingContinuation { c in
                pending = c
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    guard let self, gen == self.generation, self.pending != nil else { return }
                    self.teardown(MeasurementMicError.timeout)
                }
            }
        } catch {
            if gen == generation { teardown() }
            throw error
        }
    }

    func stop() { teardown() }

    private func configure(_ gen: Int) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [])
        try? session.setPreferredSampleRate(48_000)
        try session.setActive(true)
        sessionActive = true
        guard let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else { throw MeasurementMicError.noMic }
        try session.setPreferredInput(mic)
        guard routeOK else { throw MeasurementMicError.noMic }
        let engine = AVAudioEngine()
        self.engine = engine
        let format = engine.inputNode.outputFormat(forBus: 0)
        let rate = format.sampleRate
        guard rate == 44_100 || rate == 48_000, format.channelCount > 0,
              format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else { throw MeasurementMicError.format }
        buffer.discard()
        let state = TapState(buffer: buffer, every: Int(rate) / 10)
        let first: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.delivered(gen, Int(rate)) }
        }
        let meter: @Sendable (Float) -> Void = { [weak self] p in
            Task { @MainActor in if let self, self.generation == gen { self.onMeter?(p) } }
        }
        tap = state
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format, block: Self.makeTap(state, rate, first, meter))
        observe(gen, engine)
        engine.prepare()
        try engine.start()
    }

    private nonisolated static func makeTap(_ state: TapState, _ rate: Double,
                                            _ first: @escaping @Sendable () -> Void,
                                            _ meter: @escaping @Sendable (Float) -> Void) -> AVAudioNodeTapBlock {
        return { pcm, when in
            let f = pcm.format
            guard when.isSampleTimeValid, f.sampleRate == rate, f.commonFormat == .pcmFormatFloat32, !f.isInterleaved,
                  pcm.frameLength > 0, let ch = pcm.floatChannelData?[0],
                  let r = state.ingest(ch, Int(pcm.frameLength), when.sampleTime) else { return }
            if r.first { first() }
            if let p = r.meter { meter(p) }
        }
    }

    private func observe(_ gen: Int, _ engine: AVAudioEngine) {
        let session = AVAudioSession.sharedInstance()
        func add(_ name: Notification.Name, _ object: AnyObject, _ handle: @escaping @Sendable @MainActor (Notification) -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { n in
                MainActor.assumeIsolated { handle(n) }
            })
        }
        add(AVAudioSession.routeChangeNotification, session) { [weak self] _ in
            if let self, !self.routeOK { self.fail("input", gen) }
        }
        add(AVAudioSession.interruptionNotification, session) { [weak self] n in
            if (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue {
                self?.fail("interrupted", gen)
            }
        }
        add(AVAudioSession.mediaServicesWereResetNotification, session) { [weak self] _ in self?.fail("interrupted", gen) }
        add(.AVAudioEngineConfigurationChange, engine) { [weak self] _ in self?.fail("input", gen) }
    }

    private var routeOK: Bool {
        let inputs = AVAudioSession.sharedInstance().currentRoute.inputs
        return inputs.count == 1 && inputs[0].portType == .builtInMic
    }

    private func delivered(_ gen: Int, _ rate: Int) {
        guard gen == generation, let c = pending else { return }
        pending = nil
        running = true
        c.resume(returning: rate)
    }

    private func fail(_ reason: String, _ gen: Int) {
        guard gen == generation, engine != nil else { return }
        let wasRunning = running
        teardown(MeasurementMicError.lost(reason))
        if wasRunning { onFailure?(reason) }
    }

    private func teardown(_ error: Error = MeasurementMicError.stopped) {
        generation &+= 1
        let hadTap = tap != nil
        tap?.deactivate()
        tap = nil
        if let engine {
            if hadTap { engine.inputNode.removeTap(onBus: 0) }
            engine.stop()
        }
        engine = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        if sessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            sessionActive = false
        }
        running = false
        let c = pending
        pending = nil
        c?.resume(throwing: error)
    }
}
