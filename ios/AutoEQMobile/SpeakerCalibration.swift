import AVFoundation
import Combine
import UIKit

struct SpeakerTake: Equatable, Sendable {
    let report: SpeakerProbe.Report
    let systemVolume: Float
    let rate: Int

    /// 校验采样率、系统音量及十段数组长度与数值全部有效且有限。
    var hasValidTenBandData: Bool {
        let bandCount = SpeakerProbe.bands.count
        return rate > 0
            && systemVolume.isFinite
            && report.relativeDB.count == bandCount
            && report.targetDB.count == bandCount
            && report.trusted.count == bandCount
            && report.gains.count == bandCount
            && report.relativeDB.allSatisfy(\.isFinite)
            && report.targetDB.allSatisfy(\.isFinite)
            && report.gains.allSatisfy(\.isFinite)
    }

    /// 仅基于两次主听位原声扫频计算的同位波动（不依赖带 EQ 复测）。
    struct Repeatability: Equatable, Sendable {
        let reference: SpeakerTake
        let repeated: SpeakerTake
        let included: [Int]
        let rmsDB: Double

        init?(reference: SpeakerTake, repeated: SpeakerTake) {
            let bandCount = SpeakerProbe.bands.count
            guard reference.hasValidTenBandData,
                  repeated.hasValidTenBandData,
                  reference.rate == repeated.rate,
                  abs(reference.systemVolume - repeated.systemVolume) < 0.01 else {
                return nil
            }
            let indices = (0..<bandCount).filter {
                reference.report.trusted[$0] && repeated.report.trusted[$0]
            }
            guard indices.count >= 6 else { return nil }
            let sq = indices.reduce(0.0) { acc, i in
                let d = repeated.report.relativeDB[i] - reference.report.relativeDB[i]
                return acc + d * d
            }
            let rms = sqrt(sq / Double(indices.count))
            guard rms.isFinite else { return nil }
            self.reference = reference
            self.repeated = repeated
            self.included = indices
            self.rmsDB = rms
        }
    }
}

struct Verification: Equatable, Sendable {
    struct BandDelta: Equatable, Sendable {
        let index: Int
        let hz: Double
        let deltaDB: Float
    }

    struct ResidualProposal: Equatable, Sendable {
        let gains: [Float]
        let changedBands: [BandDelta]
        let currentRMS: Double
        let predictedRMS: Double
    }

    /// 两次主听位原声与带 EQ 主位复测三者共同可信交集上的波动对比。
    struct Repeatability: Equatable, Sendable {
        /// 消除浮点舍入误差，确保相等边界视为未超过原声波动。
        static let comparisonTolerance = 1e-9

        let repeated: SpeakerTake
        let included: [Int]
        let repeatRMS: Double?
        let beforeRMS: Double?
        let afterRMS: Double?

        /// 同一三者交集上的实测改善幅度：RMS(首次原声 − 当前目标) − RMS(带 EQ 实测 − 当前目标)。
        var improvementRMS: Double? {
            guard let beforeRMS, let afterRMS else { return nil }
            let delta = beforeRMS - afterRMS
            return delta.isFinite ? delta : nil
        }

        /// 三者共同可信有效频段是否满足最低门槛（>= 6）且指标有限。
        var hasSufficientBands: Bool {
            included.count >= 6 && repeatRMS != nil && improvementRMS != nil
        }

        /// 同一三者交集上的改善幅度是否严格超过同位原声重复波动 RMS（相等边界返回 false）。
        var exceedsRepeatRMS: Bool {
            guard let improvement = improvementRMS, let repeatRMS else { return false }
            return improvement > repeatRMS + Self.comparisonTolerance
        }
    }

    let reference: SpeakerTake
    let measured: SpeakerTake
    let included: [Int]
    let targetDB: [Double]
    let beforeDB: Double
    let afterDB: Double
    let beforeRMS: Double
    let afterRMS: Double
    let repeatability: Repeatability?

    init?(reference: SpeakerTake,
          measured: SpeakerTake,
          targetDB customTarget: [Double]? = nil,
          repeated: SpeakerTake? = nil) {
        let bandCount = SpeakerProbe.bands.count
        let target = customTarget ?? reference.report.targetDB
        guard reference.rate > 0,
              measured.rate > 0,
              reference.systemVolume.isFinite,
              measured.systemVolume.isFinite,
              reference.rate == measured.rate,
              abs(reference.systemVolume - measured.systemVolume) < 0.01,
              target.count == bandCount,
              reference.report.relativeDB.count == bandCount,
              reference.report.trusted.count == bandCount,
              measured.report.relativeDB.count == bandCount,
              measured.report.trusted.count == bandCount else { return nil }
        let indices = (0..<bandCount).filter {
            reference.report.trusted[$0]
                && measured.report.trusted[$0]
                && reference.report.relativeDB[$0].isFinite
                && measured.report.relativeDB[$0].isFinite
                && target[$0].isFinite
        }
        guard indices.count >= 6 else { return nil }
        func mae(_ r: SpeakerProbe.Report, over bands: [Int]) -> Double {
            bands.reduce(0.0) { $0 + abs(r.relativeDB[$1] - target[$1]) } / Double(bands.count)
        }
        func rms(_ r: SpeakerProbe.Report, over bands: [Int]) -> Double {
            let sq = bands.reduce(0.0) { acc, i in
                let d = r.relativeDB[i] - target[i]
                return acc + d * d
            }
            return sqrt(sq / Double(bands.count))
        }
        let bDB = mae(reference.report, over: indices)
        let aDB = mae(measured.report, over: indices)
        let bRMS = rms(reference.report, over: indices)
        let aRMS = rms(measured.report, over: indices)
        guard bDB.isFinite, aDB.isFinite, bRMS.isFinite, aRMS.isFinite else { return nil }
        self.reference = reference
        self.measured = measured
        included = indices
        targetDB = target
        beforeDB = bDB
        afterDB = aDB
        beforeRMS = bRMS
        afterRMS = aRMS
        repeatability = repeated.map {
            Self.makeRepeatability(reference: reference,
                                   measured: measured,
                                   repeated: $0,
                                   target: target,
                                   verifiedIncluded: indices)
        }
    }

    private static func makeRepeatability(reference: SpeakerTake,
                                          measured: SpeakerTake,
                                          repeated: SpeakerTake,
                                          target: [Double],
                                          verifiedIncluded: [Int]) -> Repeatability {
        guard repeated.hasValidTenBandData,
              repeated.rate == reference.rate,
              abs(repeated.systemVolume - reference.systemVolume) < 0.01 else {
            return Repeatability(repeated: repeated,
                                 included: [],
                                 repeatRMS: nil,
                                 beforeRMS: nil,
                                 afterRMS: nil)
        }
        let triple = verifiedIncluded.filter {
            repeated.report.trusted[$0] && repeated.report.relativeDB[$0].isFinite
        }
        guard triple.count >= 6 else {
            return Repeatability(repeated: repeated,
                                 included: triple,
                                 repeatRMS: nil,
                                 beforeRMS: nil,
                                 afterRMS: nil)
        }
        let repSq = triple.reduce(0.0) { acc, i in
            let d = repeated.report.relativeDB[i] - reference.report.relativeDB[i]
            return acc + d * d
        }
        let beforeSq = triple.reduce(0.0) { acc, i in
            let d = reference.report.relativeDB[i] - target[i]
            return acc + d * d
        }
        let afterSq = triple.reduce(0.0) { acc, i in
            let d = measured.report.relativeDB[i] - target[i]
            return acc + d * d
        }
        let count = Double(triple.count)
        let repRMS = sqrt(repSq / count)
        let bRMS = sqrt(beforeSq / count)
        let aRMS = sqrt(afterSq / count)
        guard repRMS.isFinite, bRMS.isFinite, aRMS.isFinite else {
            return Repeatability(repeated: repeated,
                                 included: triple,
                                 repeatRMS: nil,
                                 beforeRMS: nil,
                                 afterRMS: nil)
        }
        return Repeatability(repeated: repeated,
                             included: triple,
                             repeatRMS: repRMS,
                             beforeRMS: bRMS,
                             afterRMS: aRMS)
    }

    /// 依据已验证复测残差提出一次保守微调（对标桌面端 review.residual_filters 安全护栏）。
    func residualRefinement(currentGains: [Float], sampleRate: Double,
                            mode: EQPlan.AuditionMode = .full) -> ResidualProposal? {
        guard mode != .original, included.count >= 6, afterRMS >= 0.8 else { return nil }
        let curPlan = EQPlan(gains: currentGains, sampleRate: sampleRate)
        var nextGains = curPlan.gains
        for i in included where curPlan.bandEnabled(i, mode: mode) {
            let hz = SpeakerProbe.bands[i]
            let residual = measured.report.relativeDB[i] - targetDB[i]
            guard abs(residual) >= 0.6 else { continue }
            var step = max(-1.5, min(1.5, -0.5 * residual))
            if hz < 60 || hz > 12_000 { step = min(step, 0) }
            if residual < -5.0 { step = min(step, 0) }
            var candidate = Float(((Double(nextGains[i]) + step) * 10).rounded() / 10)
            candidate = min(3.0, max(-5.0, candidate))
            if hz < 60 || hz > 12_000 { candidate = min(0, candidate) }
            nextGains[i] = candidate
        }
        let newPlan = EQPlan(gains: nextGains, sampleRate: sampleRate)
        var changes: [BandDelta] = []
        for i in SpeakerProbe.bands.indices {
            let d = nextGains[i] - curPlan.gains[i]
            if abs(d) >= 0.2 {
                changes.append(BandDelta(index: i, hz: SpeakerProbe.bands[i], deltaDB: Float((d * 10).rounded() / 10)))
            }
        }
        guard !changes.isEmpty else { return nil }
        var maxShift = 0.0
        for hz in SpeakerProbe.bands {
            let shift = abs(newPlan.responseDB(at: hz, mode: mode) - curPlan.responseDB(at: hz, mode: mode))
            maxShift = max(maxShift, shift)
        }
        guard maxShift <= 2.5 else { return nil }
        let sq = included.reduce(0.0) { acc, i in
            let hz = SpeakerProbe.bands[i]
            let delta = newPlan.responseDB(at: hz, mode: mode) - curPlan.responseDB(at: hz, mode: mode)
            let err = (measured.report.relativeDB[i] + delta) - targetDB[i]
            return acc + err * err
        }
        let predictedRMS = sqrt(sq / Double(included.count))
        guard afterRMS - predictedRMS >= 0.15 else { return nil }
        return ResidualProposal(gains: nextGains, changedBands: changes,
                                currentRMS: afterRMS, predictedRMS: predictedRMS)
    }
}

/// 只能在用户明确看到并确认测试音提示后调用 start。
@MainActor
final class SpeakerCalibration: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var message = ""

    static let maxSystemVolume: Float = 0.75

    private struct Failure: Error { let text: String }
    private let capture = CaptureBuffer()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var tapInstalled = false
    private var observers: [NSObjectProtocol] = []
    private var task: Task<Void, Never>?
    private var token: UUID?
    private var played = false
    private var receiving = false

    func start(outputID: String, correction: [Float]? = nil, mode: EQPlan.AuditionMode = .full,
               reference: SpeakerTake? = nil, onResult: @escaping (SpeakerTake) -> Void) {
        guard !busy else { return }
        task?.cancel()
        let id = UUID()
        token = id
        played = false
        receiving = false
        busy = true
        message = "正在准备测量…"
        task = Task { [weak self] in await self?.run(id, outputID, correction, mode, reference, onResult) }
    }

    func cancel() {
        guard busy else { return }
        abort("已取消测量")
    }

    private func abort(_ text: String) {
        token = nil
        task?.cancel()
        task = nil
        teardown()
        capture.discard()
        busy = false
        message = text
    }

    private func check(_ id: UUID) throws {
        try Task.checkCancellation()
        guard token == id else { throw CancellationError() }
    }

    private func markPlayed(_ id: UUID) {
        if token == id { played = true }
    }

    private func run(_ id: UUID, _ outputID: String, _ correction: [Float]?, _ mode: EQPlan.AuditionMode,
                     _ reference: SpeakerTake?, _ onResult: @escaping (SpeakerTake) -> Void) async {
        do {
            guard await AVAudioApplication.requestRecordPermission() else {
                throw Failure(text: "未获得麦克风权限，请在“设置”中开启")
            }
            try check(id)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.allowBluetoothA2DP])
            try session.setActive(true)
            if session.currentRoute.inputs.first?.portType != .builtInMic,
               let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try session.setPreferredInput(mic)
            }
            // Permission UI and input routing can settle on different turns.
            // Silence until the original A2DP device and the built-in mic agree.
            for _ in 0..<25 {
                if UIApplication.shared.applicationState == .active,
                   Self.routeProblem(session) == nil,
                   session.currentRoute.outputs.first?.uid == outputID { break }
                try await Task.sleep(for: .milliseconds(60))
                try check(id)
            }
            try checkOutput(session, expected: outputID)
            let volume = session.outputVolume
            guard volume > 0, volume <= Self.maxSystemVolume else {
                throw Failure(text: "请先将手机音量调至 20%–75% 的正常听音范围（勿静音或满音量）。")
            }
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            self.engine = engine
            self.player = player
            let input = engine.inputNode
            let inFormat = input.outputFormat(forBus: 0)
            let rate = inFormat.sampleRate
            guard inFormat.channelCount > 0, !inFormat.isInterleaved, inFormat.commonFormat == .pcmFormatFloat32,
                  rate == 44_100 || rate == 48_000 else {
                throw Failure(text: "麦克风采样率不受支持（仅支持 44.1/48 kHz）")
            }
            if let reference {
                guard reference.rate == Int(rate),
                      abs(reference.systemVolume - volume) < 0.01 else {
                    throw Failure(text: "多点补测与复测须保持相同采样率和系统音量。请恢复主听位音量，或重新测量。")
                }
            }
            let stimulus = await Task.detached(priority: .userInitiated) {
                SpeakerProbe.stimulus(rate: Int(rate))
            }.value
            try check(id)
            guard UIApplication.shared.applicationState == .active else { throw CancellationError() }
            guard !stimulus.isEmpty, stimulus.allSatisfy({ abs($0) <= SpeakerProbe.peakCap + 0.001 }),
                  let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
                  let buffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(stimulus.count)),
                  let dst = buffer.floatChannelData?[0] else { throw Failure(text: "无法生成测试信号") }
            stimulus.withUnsafeBufferPointer { dst.update(from: $0.baseAddress!, count: stimulus.count) }
            buffer.frameLength = AVAudioFrameCount(stimulus.count)
            engine.attach(player)
            if let correction {
                let eq = AVAudioUnitEQ(numberOfBands: EQPlan.centers.count)
                engine.attach(eq)
                engine.connect(player, to: eq, format: mono)
                engine.connect(eq, to: engine.mainMixerNode, format: mono)
                EQPlan(gains: correction, sampleRate: rate).apply(to: eq, mode: mode)
            } else {
                engine.connect(player, to: engine.mainMixerNode, format: mono)
            }
            capture.onEvent = { [weak self] event in
                Task { @MainActor in
                    guard let self, self.token == id else { return }
                    switch event {
                    case .started(let take) where take == id.uuidString: self.receiving = true
                    case .failed(let take) where take == id.uuidString: self.abort("采样不连续，请重新测量。")
                    default: break
                    }
                }
            }
            try capture.arm(id: id.uuidString, capacity: Int(rate * 0.8) + stimulus.count + Int(rate * 3))
            input.installTap(onBus: 0, bufferSize: 4096, format: inFormat, block: Self.tapBlock(capture))
            tapInstalled = true
            observe(session: session, engine: engine)
            engine.prepare()
            try engine.start()
            let deadline = ContinuousClock.now + .seconds(13.5)
            let inputDeadline = ContinuousClock.now + .seconds(2)
            while !receiving {
                guard ContinuousClock.now < inputDeadline else { throw Failure(text: "没有收到麦克风采样。") }
                try await Task.sleep(for: .milliseconds(30))
                try check(id)
            }
            message = "正在检查麦克风和环境底噪…"
            try await Task.sleep(for: .milliseconds(800))
            try check(id)
            try checkOutput(session, expected: outputID)
            guard abs(session.outputVolume - volume) < 0.01, session.outputVolume <= Self.maxSystemVolume else {
                throw Failure(text: "检测到音量变化或过高，请保持 20%–75% 稳定音量重新测量。")
            }
            let baseline = capture.snapshot
            guard baseline.frames >= Int(0.6 * rate), baseline.peak > 1e-7 else {
                throw Failure(text: "没有收到有效的麦克风信号，未播放测试音。")
            }
            guard baseline.peak < 0.98 else {
                throw Failure(text: "环境录音已过载，未播放测试音。请在安静时重试。")
            }
            var lastFrame = baseline.frames
            var lastInput = ContinuousClock.now
            player.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack,
                                  completionHandler: { @Sendable [weak self] _ in
                                      Task { @MainActor in self?.markPlayed(id) }
                                  })
            player.play()
            message = "正在播放测试音…"
            while !played {
                guard ContinuousClock.now < deadline else { throw Failure(text: "测量超时，已中止") }
                try await Task.sleep(for: .milliseconds(50))
                try check(id)
                try checkOutput(session, expected: outputID)
                let live = capture.snapshot
                if live.frames > lastFrame { lastFrame = live.frames; lastInput = .now }
                guard lastInput.duration(to: .now) < .milliseconds(700) else {
                    throw Failure(text: "未继续收到麦克风信号，已停止播放测试音。")
                }
                guard live.peak < 0.98 else {
                    throw Failure(text: "麦克风录音过载，已停止测试音。请调低音箱音量。")
                }
                guard abs(session.outputVolume - volume) < 0.01, session.outputVolume <= Self.maxSystemVolume else {
                    throw Failure(text: "检测到音量变化，已停止。请保持相同音量重新测量。")
                }
            }
            message = "正在录制余响…"
            try await Task.sleep(for: .milliseconds(1100))
            try check(id)
            input.removeTap(onBus: 0)
            tapInstalled = false
            let data = try capture.finish(id: id.uuidString)
            teardown()
            message = "正在分析…"
            let r = Int(rate)
            let result = try await Task.detached(priority: .userInitiated) {
                try SpeakerProbe.report(Self.decode(data), rate: r)
            }.value
            try check(id)
            token = nil
            task = nil
            busy = false
            message = ""
            onResult(SpeakerTake(report: result, systemVolume: volume, rate: r))
        } catch {
            guard token == id else { return }
            let text = (error as? Failure)?.text
                ?? (error is CancellationError ? "已取消测量" : "测量失败：\(error.localizedDescription)")
            abort(text)
        }
    }

    private func checkOutput(_ session: AVAudioSession, expected: String) throws {
        guard UIApplication.shared.applicationState == .active else { throw CancellationError() }
        if let problem = Self.routeProblem(session) { throw Failure(text: problem) }
        guard !expected.isEmpty, session.currentRoute.outputs.first?.uid == expected else {
            throw Failure(text: "已切换输出设备。请确认当前音箱后重新测量。")
        }
    }

    private func observe(session: AVAudioSession, engine: AVAudioEngine) {
        let nc = NotificationCenter.default
        func add(_ name: Notification.Name, _ object: AnyObject?, _ text: String,
                 ignore: @escaping @Sendable (Notification) -> Bool = { _ in false }) {
            observers.append(nc.addObserver(forName: name, object: object, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, self.busy, !ignore(note) else { return }
                    self.abort(text)
                }
            })
        }
        add(AVAudioSession.routeChangeNotification, session, "音频路由发生变化，测量已中止") { note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            return reason == AVAudioSession.RouteChangeReason.categoryChange.rawValue
                && Self.routeProblem(AVAudioSession.sharedInstance()) == nil
        }
        add(AVAudioSession.interruptionNotification, session, "音频被中断，测量已中止")
        add(AVAudioSession.mediaServicesWereResetNotification, session, "音频服务已重置，测量已中止")
        add(.AVAudioEngineConfigurationChange, engine, "音频配置发生变化，测量已中止")
        add(UIApplication.willResignActiveNotification, nil, "应用离开前台，测量已中止")
        add(UIApplication.didEnterBackgroundNotification, nil, "应用进入后台，测量已中止")
    }

    private func teardown() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        if tapInstalled { engine?.inputNode.removeTap(onBus: 0); tapInstalled = false }
        capture.onEvent = nil
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private nonisolated static func routeProblem(_ session: AVAudioSession) -> String? {
        let route = session.currentRoute
        guard route.outputs.count == 1, route.outputs.first?.portType == .bluetoothA2DP else {
            return "当前输出不是蓝牙 A2DP 设备，已拒绝测量"
        }
        guard route.inputs.count == 1, route.inputs.first?.portType == .builtInMic else {
            return "当前输入不是 iPhone 内置麦克风，已拒绝测量"
        }
        return nil
    }

    private nonisolated static func tapBlock(_ capture: CaptureBuffer) -> AVAudioNodeTapBlock {
        { buffer, time in
            guard time.isSampleTimeValid, !buffer.format.isInterleaved,
                  let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
            capture.push(channels[0], frames: Int(buffer.frameLength), sampleTime: time.sampleTime)
        }
    }

    private nonisolated static func decode(_ data: Data) -> [Float] {
        data.withUnsafeBytes { raw in
            (0..<raw.count / 4).map {
                Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)))
            }
        }
    }
}
