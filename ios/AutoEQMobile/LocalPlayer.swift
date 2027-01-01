import AVFoundation
import Combine
import Foundation

@MainActor
final class LocalPlayer: ObservableObject {
    enum Source: Equatable, Sendable {
        case builtin(AuditionTrack)
        case file(String)
    }

    enum MeasurementRole: Equatable, Sendable {
        case main
        case repeatMain
        case extraPoint
        case verify
    }

    enum AutoTuneOutcome: Equatable, Sendable {
        case noMeasurement
        case unchanged
        case updated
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
    @Published private(set) var auditionMode: EQPlan.AuditionMode = .full
    @Published private(set) var gains: [Float] = Array(repeating: 0, count: 10)
    @Published private(set) var preampDB: Float = 0
    @Published private(set) var output: Output?
    @Published private(set) var takes: [SpeakerTake] = []
    @Published private(set) var spatial: SpeakerProbe.SpatialReport?
    @Published private(set) var targetProfile: TargetProfile = .default
    @Published private(set) var repeatMeasurement: SpeakerTake?
    @Published private(set) var verification: Verification?
    @Published private(set) var blindTest: BlindTest?
    @Published private(set) var lastBlindResult: BlindTest?
    @Published private(set) var toneTest: TonePreferenceTest?
    @Published private(set) var lastToneResult: TonePreferenceTest.Result?

    var enabled: Bool { auditionMode != .original }
    var isBlindSessionActive: Bool { blindTest != nil || toneTest != nil }
    var measurement: SpeakerTake? { takes.first }
    var report: SpeakerProbe.Report? { spatial?.report ?? takes.first?.report }
    var activePlan: EQPlan { EQPlan(gains: gains, sampleRate: activeSampleRate) }
    var hasMeasuredAutoTuneData: Bool { !takes.isEmpty }
    var willAutoTuneReplaceManualEdits: Bool {
        guard let baseline = spatial?.report.gains ?? takes.first?.report.gains else { return false }
        return gains != baseline
    }
    var canStartVerification: Bool {
        output?.isBluetooth == true && measurement != nil && auditionMode == .full && !isBlindSessionActive
    }
    var canStartRepeatMain: Bool {
        guard let output, output.isBluetooth,
              let main = measurement,
              measuredOutput == output.id,
              !isBlindSessionActive else {
            return false
        }
        return main.hasValidTenBandData
    }
    var mainSeatRepeatability: SpeakerTake.Repeatability? {
        guard let main = measurement, let repeatMeasurement else { return nil }
        return SpeakerTake.Repeatability(reference: main, repeated: repeatMeasurement)
    }

    var predictedRelativeDB: [Double]? {
        guard let report else { return nil }
        return activePlan.predictedRelativeDB(from: report, mode: auditionMode)
    }

    var residualProposal: Verification.ResidualProposal? {
        guard let verification, auditionMode != .original else { return nil }
        return verification.residualRefinement(currentGains: gains,
                                               sampleRate: Double(verification.reference.rate),
                                               mode: auditionMode)
    }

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
    private var preBlindMode: EQPlan.AuditionMode = .full
    private var blindAnchorTime: Double = 0
    private let levelMatcher: @MainActor (AuditionLevel.Request) async -> AuditionLevel
    private var blindEpoch: UInt64 = 0
    nonisolated(unsafe) private var blindLevelTask: Task<Void, Never>?
    private var preToneGains: [Float]?
    private var preToneMode: EQPlan.AuditionMode = .full
    private var toneAnchorTime: Double = 0
    private var activeToneSlotGains: [Float]?
    private var activeToneHeadroomDB: Float?
    nonisolated(unsafe) private var progressTask: Task<Void, Never>?
    nonisolated(unsafe) private var blindListenTask: Task<Void, Never>?

    struct Output: Equatable {
        let id, name: String
        let isBluetooth: Bool
    }

    private static func currentOutput() -> Output? {
        let route = AVAudioSession.sharedInstance().currentRoute
        guard route.outputs.count == 1, let port = route.outputs.first else { return nil }
        return Output(id: port.uid, name: port.portName, isBluetooth: port.portType == .bluetoothA2DP)
    }

    private let outputProvider: () -> Output?

    func refreshOutput() {
        let next = outputProvider()
        if (isBlindSessionActive && (next?.id != output?.id || next?.isBluetooth != output?.isBluetooth))
            || ((isPlaying || isPaused) && next?.id != playingOutput) {
            cancelAllBlindSessions(silent: true)
            stop()
            message = "输出设备已切换，已停止播放。"
        }
        output = next
        if let measuredOutput, next?.id != measuredOutput {
            reset()
            message = "输出设备已切换，已清除前一台音箱的校准数据。"
        }
    }

    func prepare() {
        if !isPlaying && !isPaused {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        }
        refreshOutput()
    }

    func apply(_ result: SpeakerTake, outputID: String, verifying: Bool) {
        apply(result, outputID: outputID, role: verifying ? .verify : .main)
    }

    func apply(_ result: SpeakerTake, outputID: String, role: MeasurementRole) {
        if role == .repeatMain, isBlindSessionActive {
            message = "盲听测试进行中，暂不可执行主听位原声再测。"
            return
        }
        refreshOutput()
        guard output?.id == outputID, output?.isBluetooth == true else {
            message = "输出设备已变更，未应用测量结果。"
            return
        }
        if role != .repeatMain {
            cancelAllBlindSessions(silent: true)
        }
        switch role {
        case .main:
            let nextTakes = [result]
            takes = nextTakes
            spatial = SpeakerProbe.combine(takes: nextTakes, profile: targetProfile)
            repeatMeasurement = nil
            verification = nil
            lastBlindResult = nil
            lastToneResult = nil
            measuredOutput = outputID
            gains = spatial?.report.gains ?? result.report.gains
            auditionMode = .full
            applyEQ()
            message = "主听音位测量完成，已生成十段建议（\(targetProfile.summaryLabel)）。"

        case .repeatMain:
            guard let main = takes.first, measuredOutput == outputID else {
                message = "请先完成同一输出设备的主听音位测量，再执行原声再测。"
                return
            }
            guard main.hasValidTenBandData, result.hasValidTenBandData else {
                message = "主听位原声再测数据不完整或含无效数值，已保留原有记录与当前方案。"
                return
            }
            guard main.rate == result.rate, abs(main.systemVolume - result.systemVolume) < 0.01 else {
                message = "原声再测采样率或系统音量与主听位不一致，已保留原有记录与当前方案。"
                return
            }
            guard let rep = SpeakerTake.Repeatability(reference: main, repeated: result) else {
                message = "原声再测与主听位共同可信频段不足 6 段，已保留原有记录与当前方案。"
                return
            }
            repeatMeasurement = result
            if let existing = verification,
               let refreshed = Verification(reference: existing.reference,
                                            measured: existing.measured,
                                            targetDB: existing.targetDB,
                                            repeated: result) {
                verification = refreshed
                let guidance = AcousticSummary.verificationGuidance(for: refreshed,
                                                                    pointCount: spatial?.pointCount ?? 1)
                if let comp = refreshed.repeatability, comp.hasSufficientBands {
                    message = String(format: "已完成主听位原声再测（原声波动 RMS %.2f dB），已刷新复测提示：%@。",
                                     rep.rmsDB, guidance.badgeText)
                } else {
                    let tripleCount = refreshed.repeatability?.included.count ?? 0
                    message = String(format: "已完成主听位原声再测（原声波动 RMS %.2f dB），但与带 EQ 复测三者共同可信仅 %d/10 段，对比证据不足。",
                                     rep.rmsDB, tripleCount)
                }
            } else {
                message = String(format: "已完成主听位原声再测（共同可信 %d/10 段，同位波动 RMS %.2f dB），未修改当前参数与空间测点。",
                                 rep.included.count, rep.rmsDB)
            }

        case .extraPoint:
            guard let main = takes.first, measuredOutput == outputID, takes.count < 3 else {
                message = "请先完成主听音位测量，再进行左右空间补测。"
                return
            }
            guard main.rate == result.rate, abs(main.systemVolume - result.systemVolume) < 0.01 else {
                message = "补测采样率或音量与主听音位不一致，未纳入多点平均。"
                return
            }
            let nextTakes = takes + [result]
            guard let combined = SpeakerProbe.combine(takes: nextTakes, profile: targetProfile) else {
                message = "补测与主听音位共同有效频段不足，已保留原有测点。"
                return
            }
            takes = nextTakes
            spatial = combined
            verification = nil
            lastBlindResult = nil
            gains = combined.report.gains
            auditionMode = .full
            applyEQ()
            message = "已完成 \(takes.count) 点空间平均，并更新十段建议。"

        case .verify:
            guard let main = takes.first, let activeReport = report, measuredOutput == outputID else {
                message = "初测结果已失效，请重新测量。"
                return
            }
            verification = Verification(reference: main,
                                        measured: result,
                                        targetDB: activeReport.targetDB,
                                        repeated: repeatMeasurement)
            message = verification == nil
                ? "主听位初测与复测共同可信频段不足，请放回主听位并保持同一音量与朝向后重试。"
                : (takes.count > 1
                    ? "已完成主听位带 EQ 复测（仅对比原主听位，不推及其余测点），保留当前均衡参数。"
                    : "已完成主听位带 EQ 复测，保留当前均衡参数。")
        }
    }

    func updateTargetProfile(_ profile: TargetProfile) {
        guard targetProfile != profile else { return }
        cancelAllBlindSessions(silent: true)
        targetProfile = profile
        verification = nil
        lastBlindResult = nil
        lastToneResult = nil
        guard !takes.isEmpty, let combined = SpeakerProbe.combine(takes: takes, profile: profile) else {
            message = "已切换目标曲线（\(profile.summaryLabel)）。"
            return
        }
        spatial = combined
        gains = combined.report.gains
        auditionMode = .full
        applyEQ()
        message = "已按新目标曲线重算十段建议（\(profile.summaryLabel)）。"
    }

    func applyResidualRefinement() {
        guard let proposal = residualProposal else { return }
        cancelAllBlindSessions(silent: true)
        gains = proposal.gains
        verification = nil
        lastBlindResult = nil
        lastToneResult = nil
        applyEQ()
        message = String(format: "已应用复测残差微调（预估 RMS %.2f → %.2f dB），建议再次复测确认。",
                         proposal.currentRMS, proposal.predictedRMS)
    }

    @discardableResult
    func loadPreset(_ preset: PresetStore.Preset, expectedOutputID: String? = nil) -> Bool {
        guard !isBlindSessionActive else {
            message = "盲听测试进行中，暂不可载入预设。"
            return false
        }
        guard preset.gains.count == frequencies.count,
              preset.gains.allSatisfy({ $0.isFinite && (-6...6).contains($0) }) else {
            message = "预设参数无效，未修改当前设置。"
            return false
        }
        refreshOutput()
        guard let output else {
            message = "请先选择输出设备。"
            return false
        }
        if let expectedOutputID, output.id != expectedOutputID {
            message = "输出设备已变化，未载入预设。请核对当前输出后再试。"
            return false
        }
        measuredOutput = output.id
        takes = []
        spatial = nil
        repeatMeasurement = nil
        verification = nil
        lastBlindResult = nil
        lastToneResult = nil
        gains = preset.gains
        auditionMode = .full
        applyEQ()
        message = "已载入预设「\(preset.name)」"
        return true
    }

    func restoreSuggestion() {
        guard let report else { return }
        cancelAllBlindSessions(silent: true)
        verification = nil
        lastBlindResult = nil
        lastToneResult = nil
        gains = report.gains
        auditionMode = .full
        applyEQ()
        message = "已恢复当前目标曲线下的测量建议。"
    }

    /// 显式基于现有有效测点与目标方案重新拟合十段建议并同步至完整模式。
    /// 若拟合结果与当前状态完全一致，则保留有效复测与盲听记录并返回 `.unchanged`。
    @discardableResult
    func recomputeMeasuredPlan() -> AutoTuneOutcome {
        guard !isBlindSessionActive else { return .unchanged }
        guard !takes.isEmpty,
              let combined = SpeakerProbe.combine(takes: takes, profile: targetProfile) else {
            message = "尚未获取有效主听位测量，请先完成测量后再使用一键调音。"
            return .noMeasurement
        }
        let changed = spatial != combined || gains != combined.report.gains || auditionMode != .full
        guard changed else {
            message = "当前参数已是最新测量方案（\(targetProfile.summaryLabel)），已保留现有复测与盲听记录。"
            return .unchanged
        }
        cancelAllBlindSessions(silent: true)
        spatial = combined
        gains = combined.report.gains
        auditionMode = .full
        verification = nil
        lastBlindResult = nil
        lastToneResult = nil
        applyEQ()
        message = "已按当前测点与目标方案重新拟合十段建议（\(targetProfile.summaryLabel)），并同步至「B 完整」试听。"
        return .updated
    }

    private let player = AVAudioPlayerNode()
    private let eq = AVAudioUnitEQ(numberOfBands: 10)
    private var audioFile: AVAudioFile?
    private var gen: UInt64 = 0
    nonisolated(unsafe) private var scopedURL: URL?
    nonisolated(unsafe) private var hasScope = false
    nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []

    convenience init(outputProvider: (() -> Output?)? = nil) {
        self.init(levelMatcher: { await AuditionLevel.match($0) }, outputProvider: outputProvider)
    }

    init(levelMatcher: @escaping @MainActor (AuditionLevel.Request) async -> AuditionLevel,
         outputProvider: (() -> Output?)? = nil) {
        self.levelMatcher = levelMatcher
        self.outputProvider = outputProvider ?? Self.currentOutput
        engine.attach(player)
        engine.attach(eq)
        observeSession()
        refreshOutput()
    }

    deinit {
        blindLevelTask?.cancel()
        progressTask?.cancel()
        blindListenTask?.cancel()
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
        if hasScope, let url = scopedURL { url.stopAccessingSecurityScopedResource() }
    }

    func setAuditionMode(_ mode: EQPlan.AuditionMode) {
        guard !isBlindSessionActive else { return }
        auditionMode = mode
        applyEQ()
    }

    func setEnabled(_ value: Bool) {
        setAuditionMode(value ? .full : .original)
    }

    func setBand(_ i: Int, _ db: Float) {
        guard !isBlindSessionActive, gains.indices.contains(i), db.isFinite else { return }
        verification = nil
        lastBlindResult = nil
        gains[i] = min(6, max(-6, db))
        applyEQ()
    }

    func resetBand(_ i: Int) {
        setBand(i, 0)
    }

    func reset() {
        cancelAllBlindSessions(silent: true)
        if isPlaying || isPaused { stop() }
        takes = []
        spatial = nil
        repeatMeasurement = nil
        verification = nil
        lastBlindResult = nil
        lastToneResult = nil
        measuredOutput = nil
        gains = Array(repeating: 0, count: 10)
        auditionMode = .full
        applyEQ()
        message = "已重置均衡器与测量数据"
    }

    func cancelAllBlindSessions(silent: Bool = false) {
        cancelBlindTest(silent: silent)
        cancelTonePreferenceTest(silent: silent)
    }

    // MARK: - Blind Test (3-round randomized comparison)

    @discardableResult
    func startBlindTest(compareMode: EQPlan.AuditionMode = .full,
                        roundOrders: [Bool]? = nil) -> Task<Void, Never>? {
        guard !isBlindSessionActive else { return nil }
        let previousOutput = output
        refreshOutput()
        guard output?.id == previousOutput?.id, output?.isBluetooth == previousOutput?.isBluetooth else {
            message = "输出已切换，请核对当前方案后重新开始。"
            return nil
        }
        guard canPlay, duration >= BlindTest.minimumListenSeconds else {
            message = "盲听需要至少 0.6 秒的音频，请换一段参考音频。"
            return nil
        }
        let input: AuditionLevel.Source
        switch source {
        case .builtin(let track): input = .builtin(track)
        case .file:
            guard let scopedURL else { return nil }
            input = .file(scopedURL)
        }
        preBlindMode = auditionMode
        blindAnchorTime = currentTime >= max(0, duration - 1.0) ? 0 : currentTime
        lastBlindResult = nil
        stop()
        let session = BlindTest(compareMode: compareMode, roundOrders: roundOrders, levelState: .preparing)
        blindTest = session
        message = "正在估计同一片段的响度差…"
        let request = AuditionLevel.Request(source: input, startTime: blindAnchorTime, gains: gains,
                                             compareMode: session.compareMode, loop: loop)
        blindEpoch &+= 1
        let epoch = blindEpoch
        let work = Task { [weak self, levelMatcher] in
            guard !Task.isCancelled else { return }
            let result = await levelMatcher(request)
            guard let self, self.blindEpoch == epoch else { return }
            self.refreshOutput()
            guard self.blindEpoch == epoch, var current = self.blindTest, current.isPreparing else { return }
            self.blindLevelTask = nil
            guard !Task.isCancelled, self.gains == request.gains, self.loop == request.loop else {
                self.cancelBlindTest()
                return
            }
            current.applyLevelResult(result)
            self.blindTest = current
            self.message = current.canAudition ? "请依次试听两个方案，每段至少 0.6 秒。" : "响度估计不可用，请选择如何继续。"
        }
        blindLevelTask = work
        return work
    }

    func continueBlindWithoutMatching() {
        refreshOutput()
        guard var session = blindTest, session.isUnavailablePendingChoice else { return }
        session.useEqualPreampFallback()
        blindTest = session
        message = "已改用相同前级余量，听感音量可能不同。"
    }

    func auditionBlindSlot(_ slot: BlindTest.Slot) {
        refreshOutput()
        guard var session = blindTest, session.canAudition else { return }
        _ = session.select(slot)
        // Keep the public audition mode and indicators fixed until the identity is revealed.
        blindTest = session
        play(from: blindAnchorTime)
    }

    // Measure rendered player frames. A paused clock or a previous slot cannot unlock voting.
    private func recordRenderedBlindAudio(seconds: Double, generation: UInt64) {
        guard gen == generation, isPlaying, var session = blindTest, let slot = session.activeSlot,
              !session.heardSlots.contains(slot) else { return }
        session.recordListenProgress(for: slot, elapsedSeconds: seconds)
        blindTest = session
    }

    func voteBlind(choiceSlot: BlindTest.Slot?) {
        refreshOutput()
        guard var session = blindTest, session.canVote else { return }
        blindListenTask?.cancel()
        blindListenTask = nil
        stop()
        session.submit(choiceSlot: choiceSlot)
        if session.isFinished {
            lastBlindResult = session
            blindTest = nil
            auditionMode = preBlindMode
            applyEQ()
            message = "三轮盲听完成：\(session.resultHeadline)"
        } else {
            blindTest = session
            applyEQ()
            message = "第 \(session.currentRoundNumber) / \(BlindTest.totalRounds) 轮：请依次监听方案 1 与方案 2"
        }
    }

    func cancelBlindTest(silent: Bool = false) {
        guard blindTest != nil else { return }
        blindEpoch &+= 1
        blindLevelTask?.cancel()
        blindLevelTask = nil
        stop()
        blindTest = nil
        auditionMode = preBlindMode
        applyEQ()
        if !silent {
            message = "已退出盲听，恢复原有监听模式。"
        }
    }

    // MARK: - Tone Preference Test (6-round bass/treble personal learning)

    func startTonePreferenceTest(firstIsBoostOrders: [Bool]? = nil) {
        guard !isBlindSessionActive else { return }
        preToneGains = gains
        preToneMode = auditionMode
        toneAnchorTime = currentTime >= max(0, duration - 1.0) ? 0 : currentTime
        activeToneSlotGains = nil
        activeToneHeadroomDB = nil
        lastToneResult = nil
        stop()
        toneTest = TonePreferenceTest(firstIsBoostOrders: firstIsBoostOrders)
        message = "六轮个人音色偏好测试已就绪：交替评估低频量感与高频明暗（各 ≥ 0.6 秒）"
    }

    func auditionToneSlot(_ slot: BlindTest.Slot) {
        guard var session = toneTest, !session.isFinished else { return }
        let base = preToneGains ?? gains
        session.select(slot)
        let slotGains = session.temporaryGains(from: base, slot: slot)
        let otherSlot: BlindTest.Slot = (slot == .first) ? .second : .first
        let otherGains = session.temporaryGains(from: base, slot: otherSlot)
        let slotPlan = EQPlan(gains: slotGains, sampleRate: activeSampleRate)
        let otherPlan = EQPlan(gains: otherGains, sampleRate: activeSampleRate)
        toneTest = session
        activeToneSlotGains = slotGains
        activeToneHeadroomDB = min(slotPlan.preampDB, otherPlan.preampDB)
        auditionMode = .full
        applyEQ()
        blindListenTask?.cancel()
        play(from: toneAnchorTime)
        guard isPlaying else { return }
        let roundIdx = session.currentRoundIndex
        let playGen = gen
        blindListenTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(BlindTest.minimumListenSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.isPlaying, self.gen == playGen,
                  var current = self.toneTest,
                  current.currentRoundIndex == roundIdx,
                  current.activeSlot == slot else { return }
            current.markHeard(slot)
            self.toneTest = current
        }
    }

    func voteTone(choiceSlot: BlindTest.Slot?) {
        guard var session = toneTest, session.canVote else { return }
        blindListenTask?.cancel()
        blindListenTask = nil
        stop()
        session.submit(choiceSlot: choiceSlot)
        activeToneSlotGains = nil
        activeToneHeadroomDB = nil
        if session.isFinished {
            let outcome = session.result
            lastToneResult = outcome
            toneTest = nil
            if let restored = preToneGains { gains = restored }
            preToneGains = nil
            auditionMode = preToneMode
            applyEQ()
            message = outcome?.summary ?? "六轮音色偏好测试已完成。"
        } else {
            toneTest = session
            message = "第 \(session.currentRoundNumber) / \(TonePreferenceTest.totalRounds) 轮（\(session.currentAxis.title)）：请依次监听方案 1 与方案 2"
        }
    }

    func cancelTonePreferenceTest(silent: Bool = false) {
        blindListenTask?.cancel()
        blindListenTask = nil
        guard toneTest != nil else { return }
        stop()
        toneTest = nil
        activeToneSlotGains = nil
        activeToneHeadroomDB = nil
        if let restored = preToneGains { gains = restored }
        preToneGains = nil
        auditionMode = preToneMode
        applyEQ()
        if !silent {
            message = "已退出音色偏好测试，恢复原有均衡参数。"
        }
    }

    func applyTonePreference(_ deltas: [Float]) {
        guard !isBlindSessionActive else { return }
        var next = gains
        for i in next.indices where deltas.indices.contains(i) && deltas[i].isFinite {
            // 保护 31 Hz 与 16 kHz 不因偏好学习被正向提升
            if (i == 0 || i == 9), deltas[i] > 0 { continue }
            let updated = next[i] + deltas[i]
            next[i] = min(6, max(-6, (updated * 10).rounded() / 10))
        }
        gains = next
        verification = nil
        lastBlindResult = nil
        auditionMode = .full
        applyEQ()
        message = "已将六轮盲听学到的音色偏好叠加至十段均衡。"
    }

    // MARK: - Playback & Audition Sources

    func selectBuiltIn(_ track: AuditionTrack) {
        let resumePlayback = isPlaying && !isBlindSessionActive
        cancelAllBlindSessions(silent: true)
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
        cancelAllBlindSessions(silent: true)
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
            message = "已载入本地参考音频"
        } catch {
            if access { url.stopAccessingSecurityScopedResource() }
            fallbackToBuiltIn(status: "无法载入该音频文件，已保持内置参考信号。")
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
        blindListenTask?.cancel()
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
        guard isPaused else { return }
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
        message = "正在监听"
    }

    func setLoop(_ value: Bool) {
        guard !isBlindSessionActive, loop != value else { return }
        loop = value
        if isPlaying {
            let pos = sampleProgress()
            play(from: pos)
        }
    }

    func seek(to seconds: Double) {
        guard !isBlindSessionActive, duration > 0, seconds.isFinite else { return }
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
        if let blindTest, !blindTest.canAudition || blindTest.activeSlot == nil { return }
        let wasBlind = isBlindSessionActive
        stopInternal()
        do {
            let expected = output
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playback, mode: .default)
            try s.setActive(true)
            playbackActive = true
            refreshOutput()
            guard !wasBlind || isBlindSessionActive else { return }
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
                    message = "无法生成内置参考信号。"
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
                    let secondsPlayed = Double(clip.frameLength) / format.sampleRate
                    player.scheduleBuffer(clip, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
                        Task { @MainActor in
                            guard let self, self.gen == id else { return }
                            self.recordRenderedBlindAudio(seconds: secondsPlayed, generation: id)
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
                let secondsPlayed = Double(count) / format.sampleRate
                player.scheduleSegment(file, startingFrame: startFrame, frameCount: count, at: nil,
                                       completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.gen == id else { return }
                        self.recordRenderedBlindAudio(seconds: secondsPlayed, generation: id)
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
            message = isBlindSessionActive ? "盲听监听中" : "正在监听"
        } catch {
            stop()
            message = "播放失败，请检查音频源与输出设备。"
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
        if !isBlindSessionActive {
            message = "已停止"
        }
    }

    func close() {
        cancelAllBlindSessions(silent: true)
        stop()
        releaseFile()
        source = .builtin(.bass)
        title = AuditionTrack.bass.title
        duration = AuditionTrack.durationSeconds
        message = "已关闭"
    }

    var topBandAvailable: Bool { activeSampleRate * 0.49 > 16_000 }

    private func applyEQ() {
        let effectiveGains = activeToneSlotGains ?? gains
        let plan = EQPlan(gains: effectiveGains, sampleRate: activeSampleRate)
        let floor = activeToneHeadroomDB
        preampDB = min(plan.preampDB, floor ?? plan.preampDB)
        if let blindTest, let slot = blindTest.activeSlot {
            let mode = blindTest.auditionMode(for: slot)
            let gain = preampDB + blindTest.extraGainDB(for: mode)
            plan.apply(to: eq, mode: mode, globalGainFloor: gain)
        } else {
            plan.apply(to: eq, mode: auditionMode, globalGainFloor: floor)
        }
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
        blindListenTask?.cancel()
        blindListenTask = nil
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
        let generation = gen
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, let self, self.isPlaying, self.gen == generation else { break }
                self.currentTime = self.sampleProgress()
                if self.blindTest != nil, let node = self.player.lastRenderTime,
                   let time = self.player.playerTime(forNodeTime: node),
                   time.isSampleTimeValid, time.sampleRate > 0 {
                    self.recordRenderedBlindAudio(seconds: Double(time.sampleTime) / time.sampleRate,
                                                  generation: generation)
                }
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
                guard let self, self.isPlaying || self.isPaused || self.isBlindSessionActive else { return }
                self.cancelAllBlindSessions(silent: true)
                self.stop()
                self.message = "播放已中断"
            }
        })
        tokens.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshOutput() }
        })
    }
}
