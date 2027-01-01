import AVFoundation
import Foundation

/// 为三轮盲听离线估计原声与校正方案的相对响度差，并输出非正的额外试听衰减。
/// 仅用于估计耳听音量差以降低盲听音量偏差，不声称精确等响，也不改动实际校正、复测或导出参数。
struct AuditionLevel: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case builtin(AuditionTrack)
        case file(URL)
    }

    struct Request: Equatable, Sendable {
        let source: Source
        let startTime: Double
        let gains: [Float]
        let compareMode: EQPlan.AuditionMode
        let loop: Bool

        init(source: Source,
             startTime: Double = 0,
             gains: [Float],
             compareMode: EQPlan.AuditionMode = .full,
             loop: Bool = true) {
            self.source = source
            self.startTime = startTime
            self.gains = gains
            self.compareMode = compareMode
            self.loop = loop
        }
    }

    enum Status: Equatable, Sendable {
        case matched
        case unavailable(Reason)
    }

    enum Reason: Swift.Error, Equatable, Sendable {
        case unsupportedMode
        case invalidGains
        case invalidSource
        case unsupportedFormat
        case tooShort
        case silentOrBelowGate
        case nonFiniteSignal
        case excessiveDelta
        case renderFailed
        case cancelled
    }

    static let minimumExcerptSeconds: Double = 0.4
    static let maximumExcerptSeconds: Double = 8.0
    static let minimumSampleRate: Double = 32_000
    static let maximumSampleRate: Double = 192_000
    static let maxMatchDeltaDB: Float = 12.0

    private static let renderChunkFrames: AVAudioFrameCount = 4096
    private static let maxSampleMagnitude: Float = 1e6
    private static let lkfsOffset: Double = -0.691
    /// 与 `room_eq/dsp.py` 中 `programme_loudness_power` 一致的绝对门限（-70 LKFS）与相对门限（-10 LU）。
    private static let absoluteGatePower: Double = pow(10.0, (-70.0 + 0.691) / 10.0)
    private static let relativeGateFactor: Double = 0.1

    let status: Status
    let compareMode: EQPlan.AuditionMode
    /// 实际分析的有界片段时长（秒）；未完成截取时为 0。
    let analyzedSeconds: Double
    /// 原声试听额外衰减（dB，恒 <= 0，保留现有全局余量）。
    let originalExtraGainDB: Float
    /// 校正试听额外衰减（dB，恒 <= 0，保留现有全局余量）。
    let correctedExtraGainDB: Float
    /// 原声与校正片段的 BS.1770 K 加权门限响度估计（LKFS，仅供诊断，不声称精确等响）。
    let originalLKFS: Double?
    let correctedLKFS: Double?

    var isAvailable: Bool { status == .matched }

    var reason: Reason? {
        if case .unavailable(let reason) = status { return reason }
        return nil
    }

    /// 中性状态说明，仅描述离线音量估计结果，不声称精确等响。
    var statusSummary: String {
        switch status {
        case .matched:
            let delta = Double(abs(originalExtraGainDB - correctedExtraGainDB))
            return String(format: "已按 %.1f 秒片段估计盲听音量差（较响一侧衰减 %.1f dB）", analyzedSeconds, delta)
        case .unavailable(let reason):
            switch reason {
            case .unsupportedMode: return "未启用盲听音量估计：对比模式不支持。"
            case .invalidGains: return "未启用盲听音量估计：均衡参数无效。"
            case .invalidSource: return "未启用盲听音量估计：音频来源不可用。"
            case .unsupportedFormat: return "未启用盲听音量估计：声道数或采样率不支持。"
            case .tooShort: return "未启用盲听音量估计：有效片段不足 0.4 秒。"
            case .silentOrBelowGate: return "未启用盲听音量估计：片段静音或低于响度门限。"
            case .nonFiniteSignal: return "未启用盲听音量估计：音频包含无效或异常数值。"
            case .excessiveDelta: return "未启用盲听音量估计：估计音量差超出合理范围。"
            case .renderFailed: return "未启用盲听音量估计：离线分析未能完成。"
            case .cancelled: return "已取消盲听音量估计。"
            }
        }
    }

    /// 返回对应试听模式的额外衰减 dB（恒 <= 0；不可用或模式不匹配时返回 0）。
    func extraGainDB(for mode: EQPlan.AuditionMode) -> Float {
        guard isAvailable else { return 0 }
        if mode == .original { return originalExtraGainDB }
        if mode == compareMode { return correctedExtraGainDB }
        return 0
    }

    static func unavailable(_ reason: Reason,
                            compareMode: EQPlan.AuditionMode,
                            analyzedSeconds: Double = 0) -> AuditionLevel {
        AuditionLevel(
            status: .unavailable(reason),
            compareMode: compareMode,
            analyzedSeconds: analyzedSeconds.isFinite && analyzedSeconds > 0 ? analyzedSeconds : 0,
            originalExtraGainDB: 0,
            correctedExtraGainDB: 0,
            originalLKFS: nil,
            correctedLKFS: nil
        )
    }

    /// 供 LocalPlayer 在后台任务中调用的主入口（自动脱离主线程并响应 Task 取消）。
    static func match(_ request: Request) async -> AuditionLevel {
        if Task.isCancelled {
            return .unavailable(.cancelled, compareMode: request.compareMode)
        }
        let worker = Task.detached(priority: .utility) {
            evaluate(request, isCancelled: { Task.isCancelled })
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// 离线片段读取、双路独立 AVAudioEngine 渲染与响度匹配核心流程。
    static func evaluate(_ request: Request,
                         isCancelled: () -> Bool = { Task.isCancelled }) -> AuditionLevel {
        if isCancelled() {
            return .unavailable(.cancelled, compareMode: request.compareMode)
        }
        guard request.compareMode == .full || request.compareMode == .bassOnly else {
            return .unavailable(.unsupportedMode, compareMode: request.compareMode)
        }
        guard request.gains.count == EQPlan.centers.count,
              request.gains.allSatisfy({ $0.isFinite && (-6.0...6.0).contains($0) }) else {
            return .unavailable(.invalidGains, compareMode: request.compareMode)
        }
        guard request.startTime.isFinite, request.startTime >= 0 else {
            return .unavailable(.invalidSource, compareMode: request.compareMode)
        }

        let excerptResult = loadExcerpt(
            source: request.source,
            startTime: request.startTime,
            loop: request.loop,
            isCancelled: isCancelled
        )
        let excerpt: AVAudioPCMBuffer
        switch excerptResult {
        case .success(let buffer):
            excerpt = buffer
        case .failure(let reason):
            return .unavailable(reason, compareMode: request.compareMode)
        }

        let sampleRate = excerpt.format.sampleRate
        let analyzedSeconds = Double(excerpt.frameLength) / sampleRate
        guard analyzedSeconds.isFinite, analyzedSeconds >= minimumExcerptSeconds else {
            return .unavailable(.tooShort, compareMode: request.compareMode, analyzedSeconds: analyzedSeconds)
        }

        let plan = EQPlan(gains: request.gains, sampleRate: sampleRate)

        let originalResult = renderAndMeasure(
            excerpt: excerpt,
            plan: plan,
            mode: .original,
            isCancelled: isCancelled
        )
        let originalLKFS: Double
        switch originalResult {
        case .success(let value):
            originalLKFS = value
        case .failure(let reason):
            return .unavailable(reason, compareMode: request.compareMode, analyzedSeconds: analyzedSeconds)
        }

        if isCancelled() {
            return .unavailable(.cancelled, compareMode: request.compareMode, analyzedSeconds: analyzedSeconds)
        }

        let correctedResult = renderAndMeasure(
            excerpt: excerpt,
            plan: plan,
            mode: request.compareMode,
            isCancelled: isCancelled
        )
        let correctedLKFS: Double
        switch correctedResult {
        case .success(let value):
            correctedLKFS = value
        case .failure(let reason):
            return .unavailable(reason, compareMode: request.compareMode, analyzedSeconds: analyzedSeconds)
        }

        return combine(
            originalLKFS: originalLKFS,
            correctedLKFS: correctedLKFS,
            compareMode: request.compareMode,
            analyzedSeconds: analyzedSeconds
        )
    }

    /// 由原声与校正响度估计计算非正的额外试听衰减；超限或异常时明确返回不可用，绝不强行截断。
    static func combine(originalLKFS: Double?,
                        correctedLKFS: Double?,
                        compareMode: EQPlan.AuditionMode,
                        analyzedSeconds: Double) -> AuditionLevel {
        guard compareMode == .full || compareMode == .bassOnly else {
            return .unavailable(.unsupportedMode, compareMode: compareMode, analyzedSeconds: analyzedSeconds)
        }
        guard analyzedSeconds.isFinite, analyzedSeconds >= minimumExcerptSeconds else {
            return .unavailable(.tooShort, compareMode: compareMode, analyzedSeconds: analyzedSeconds)
        }
        guard let originalLKFS, let correctedLKFS else {
            return .unavailable(.silentOrBelowGate, compareMode: compareMode, analyzedSeconds: analyzedSeconds)
        }
        guard originalLKFS.isFinite, correctedLKFS.isFinite else {
            return .unavailable(.nonFiniteSignal, compareMode: compareMode, analyzedSeconds: analyzedSeconds)
        }
        let deltaDB = correctedLKFS - originalLKFS
        guard deltaDB.isFinite else {
            return .unavailable(.nonFiniteSignal, compareMode: compareMode, analyzedSeconds: analyzedSeconds)
        }
        guard abs(deltaDB) <= Double(maxMatchDeltaDB) else {
            return .unavailable(.excessiveDelta, compareMode: compareMode, analyzedSeconds: analyzedSeconds)
        }

        let originalExtra: Float
        let correctedExtra: Float
        if deltaDB > 0 {
            originalExtra = 0
            correctedExtra = normalizeNonPositive(-Float(deltaDB))
        } else if deltaDB < 0 {
            originalExtra = normalizeNonPositive(Float(deltaDB))
            correctedExtra = 0
        } else {
            originalExtra = 0
            correctedExtra = 0
        }

        return AuditionLevel(
            status: .matched,
            compareMode: compareMode,
            analyzedSeconds: analyzedSeconds,
            originalExtraGainDB: originalExtra,
            correctedExtraGainDB: correctedExtra,
            originalLKFS: originalLKFS,
            correctedLKFS: correctedLKFS
        )
    }

    // MARK: - BS.1770 K-Weighting Loudness Analysis

    /// 计算单/双声道 PCM 信号的 BS.1770 门限加权功率（与 `room_eq/dsp.py` 的 `programme_loudness_power` 同口径）。
    static func loudnessPower(channels: [[Float]], sampleRate: Double) -> Double? {
        guard (1...2).contains(channels.count),
              isSupportedSampleRate(sampleRate) else {
            return nil
        }
        let frameCount = channels[0].count
        guard frameCount > 0, channels.allSatisfy({ $0.count == frameCount }) else {
            return nil
        }
        let minFrames = minimumFrames(for: sampleRate)
        guard frameCount >= minFrames,
              var meter = BS1770Meter(sampleRate: sampleRate, channelCount: channels.count) else {
            return nil
        }
        guard meter.feed(channels: channels, frameCount: frameCount) else {
            return nil
        }
        return meter.finishPower()
    }

    /// 计算单/双声道 PCM 信号的 BS.1770 门限响度（`-0.691 + 10 * log10(power)`，单位 LKFS）。
    static func loudnessLKFS(channels: [[Float]], sampleRate: Double) -> Double? {
        guard let power = loudnessPower(channels: channels, sampleRate: sampleRate) else {
            return nil
        }
        let lkfs = lkfsOffset + 10.0 * log10(power)
        return lkfs.isFinite ? lkfs : nil
    }

    // MARK: - Independent Offline AVAudioEngine Render

    /// 使用独立 `AVAudioEngine` 在 `.offline` 手动模式下渲染单个片段并流式计算 BS.1770 响度。
    static func renderAndMeasure(excerpt: AVAudioPCMBuffer,
                                 plan: EQPlan,
                                 mode: EQPlan.AuditionMode,
                                 globalGainFloor: Float? = nil,
                                 isCancelled: () -> Bool = { Task.isCancelled }) -> Swift.Result<Double, Reason> {
        if isCancelled() { return .failure(.cancelled) }

        let format = excerpt.format
        let channelCount = Int(format.channelCount)
        let sampleRate = format.sampleRate
        let totalFrames = excerpt.frameLength
        guard (1...2).contains(channelCount),
              isSupportedSampleRate(sampleRate),
              format.commonFormat == .pcmFormatFloat32,
              !format.isInterleaved else {
            return .failure(.unsupportedFormat)
        }
        if let floor = globalGainFloor, !floor.isFinite {
            return .failure(.nonFiniteSignal)
        }
        let minFrames = AVAudioFrameCount(minimumFrames(for: sampleRate))
        guard totalFrames >= minFrames else {
            return .failure(.tooShort)
        }
        guard var meter = BS1770Meter(sampleRate: sampleRate, channelCount: channelCount) else {
            return .failure(.unsupportedFormat)
        }

        let maxFrames = min(renderChunkFrames, totalFrames)
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let eq = AVAudioUnitEQ(numberOfBands: EQPlan.centers.count)
        engine.attach(player)
        engine.attach(eq)
        engine.connect(player, to: eq, format: format)
        engine.connect(eq, to: engine.mainMixerNode, format: format)

        do {
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: maxFrames)
        } catch {
            return .failure(.renderFailed)
        }

        let renderFormat = engine.manualRenderingFormat
        guard engine.manualRenderingMode == .offline,
              renderFormat.channelCount == format.channelCount,
              renderFormat.commonFormat == .pcmFormatFloat32,
              !renderFormat.isInterleaved,
              abs(renderFormat.sampleRate - sampleRate) < 1e-3 else {
            return .failure(.renderFailed)
        }

        plan.apply(to: eq, mode: mode, globalGainFloor: globalGainFloor)

        do {
            try engine.start()
        } catch {
            return .failure(.renderFailed)
        }
        defer {
            player.stop()
            engine.stop()
        }

        player.scheduleBuffer(excerpt, at: nil, options: [], completionHandler: nil)
        player.play()

        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: renderFormat, frameCapacity: maxFrames) else {
            return .failure(.renderFailed)
        }

        var rendered: AVAudioFrameCount = 0
        var stalledRetries = 0
        var iterations = 0
        let maxIterations = max(2048, Int(totalFrames / 128) + 64)

        while rendered < totalFrames {
            if isCancelled() { return .failure(.cancelled) }
            iterations += 1
            guard iterations <= maxIterations else { return .failure(.renderFailed) }

            let requested = min(maxFrames, totalFrames - rendered)
            outBuffer.frameLength = 0
            let status: AVAudioEngineManualRenderingStatus
            do {
                status = try engine.renderOffline(requested, to: outBuffer)
            } catch {
                return .failure(.renderFailed)
            }

            switch status {
            case .success:
                stalledRetries = 0
                let produced = outBuffer.frameLength
                guard produced > 0,
                      outBuffer.format.channelCount == renderFormat.channelCount,
                      let channelData = outBuffer.floatChannelData else {
                    return .failure(.renderFailed)
                }
                let usable = Int(min(produced, totalFrames - rendered))
                guard meter.feed(channelData: channelData, frameCount: usable) else {
                    return .failure(.nonFiniteSignal)
                }
                rendered += AVAudioFrameCount(usable)
            case .cannotDoInCurrentContext:
                stalledRetries += 1
                guard stalledRetries <= 16 else { return .failure(.renderFailed) }
            case .insufficientDataFromInputNode, .error:
                return .failure(.renderFailed)
            @unknown default:
                return .failure(.renderFailed)
            }
        }

        guard let lkfs = meter.finishLKFS() else {
            return .failure(.silentOrBelowGate)
        }
        return .success(lkfs)
    }

    // MARK: - Bounded Excerpt Loading

    private static func loadExcerpt(source: Source,
                                    startTime: Double,
                                    loop: Bool,
                                    isCancelled: () -> Bool) -> Swift.Result<AVAudioPCMBuffer, Reason> {
        switch source {
        case .builtin(let track):
            return loadBuiltInExcerpt(track: track, startTime: startTime, loop: loop, isCancelled: isCancelled)
        case .file(let url):
            return loadFileExcerpt(url: url, startTime: startTime, loop: loop, isCancelled: isCancelled)
        }
    }

    private static func loadBuiltInExcerpt(track: AuditionTrack,
                                           startTime: Double,
                                           loop: Bool,
                                           isCancelled: () -> Bool) -> Swift.Result<AVAudioPCMBuffer, Reason> {
        if isCancelled() { return .failure(.cancelled) }

        let sampleRate = AuditionTrack.sampleRate
        let mono = track.samples(sampleRate: Int(sampleRate.rounded()))
        let totalFrames = mono.count
        let minFrames = minimumFrames(for: sampleRate)
        let maxFrames = Int((maximumExcerptSeconds * sampleRate).rounded())
        guard totalFrames >= minFrames else {
            return .failure(.tooShort)
        }

        let duration = Double(totalFrames) / sampleRate
        let startFrame: Int
        let targetFrames: Int
        if loop {
            let wrapped = startTime.truncatingRemainder(dividingBy: duration)
            let normalized = wrapped < 0 ? wrapped + duration : wrapped
            guard normalized.isFinite else { return .failure(.invalidSource) }
            let rawCandidate = (normalized * sampleRate).rounded()
            guard rawCandidate.isFinite, rawCandidate >= 0 else { return .failure(.invalidSource) }
            let candidate = rawCandidate >= Double(totalFrames) ? 0 : Int(rawCandidate)
            startFrame = candidate
            targetFrames = min(totalFrames, maxFrames)
        } else {
            guard startTime < duration else { return .failure(.tooShort) }
            let rawCandidate = (startTime * sampleRate).rounded()
            guard rawCandidate.isFinite, rawCandidate >= 0, rawCandidate < Double(totalFrames) else {
                return .failure(.tooShort)
            }
            startFrame = Int(rawCandidate)
            targetFrames = min(totalFrames - startFrame, maxFrames)
        }

        guard targetFrames >= minFrames else {
            return .failure(.tooShort)
        }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(targetFrames)),
              let dst = buffer.floatChannelData else {
            return .failure(.renderFailed)
        }

        let left = dst[0]
        let right = dst[1]
        let firstCount = min(targetFrames, totalFrames - startFrame)
        for i in 0..<firstCount {
            if (i & 4095) == 0, isCancelled() { return .failure(.cancelled) }
            let value = mono[startFrame + i]
            guard value.isFinite, abs(value) <= maxSampleMagnitude else {
                return .failure(.nonFiniteSignal)
            }
            left[i] = value
            right[i] = value
        }
        let remainder = targetFrames - firstCount
        if remainder > 0 {
            for i in 0..<remainder {
                if (i & 4095) == 0, isCancelled() { return .failure(.cancelled) }
                let value = mono[i]
                guard value.isFinite, abs(value) <= maxSampleMagnitude else {
                    return .failure(.nonFiniteSignal)
                }
                left[firstCount + i] = value
                right[firstCount + i] = value
            }
        }
        buffer.frameLength = AVAudioFrameCount(targetFrames)
        return .success(buffer)
    }

    private static func loadFileExcerpt(url: URL,
                                        startTime: Double,
                                        loop: Bool,
                                        isCancelled: () -> Bool) -> Swift.Result<AVAudioPCMBuffer, Reason> {
        if isCancelled() { return .failure(.cancelled) }
        guard url.isFileURL else { return .failure(.invalidSource) }

        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            return .failure(.invalidSource)
        }

        let format = file.processingFormat
        let channelCount = Int(format.channelCount)
        let sampleRate = format.sampleRate
        guard (1...2).contains(channelCount),
              isSupportedSampleRate(sampleRate),
              format.commonFormat == .pcmFormatFloat32,
              !format.isInterleaved else {
            return .failure(.unsupportedFormat)
        }

        let totalFrames = file.length
        let minFrames = AVAudioFramePosition(minimumFrames(for: sampleRate))
        let maxFrames = AVAudioFramePosition(Int((maximumExcerptSeconds * sampleRate).rounded()))
        guard totalFrames >= minFrames else {
            return .failure(.tooShort)
        }

        let duration = Double(totalFrames) / sampleRate
        let startFrame: AVAudioFramePosition
        let targetFrames: AVAudioFramePosition
        if loop {
            let wrapped = startTime.truncatingRemainder(dividingBy: duration)
            let normalized = wrapped < 0 ? wrapped + duration : wrapped
            guard normalized.isFinite else { return .failure(.invalidSource) }
            let rawCandidate = (normalized * sampleRate).rounded()
            guard rawCandidate.isFinite, rawCandidate >= 0 else { return .failure(.invalidSource) }
            let candidate: AVAudioFramePosition = rawCandidate >= Double(totalFrames)
                ? 0
                : AVAudioFramePosition(rawCandidate)
            startFrame = candidate >= totalFrames ? 0 : candidate
            targetFrames = min(totalFrames, maxFrames)
        } else {
            guard startTime < duration else { return .failure(.tooShort) }
            let rawCandidate = (startTime * sampleRate).rounded()
            guard rawCandidate.isFinite, rawCandidate >= 0, rawCandidate < Double(totalFrames) else {
                return .failure(.tooShort)
            }
            startFrame = AVAudioFramePosition(rawCandidate)
            targetFrames = min(totalFrames - startFrame, maxFrames)
        }

        guard targetFrames >= minFrames,
              targetFrames <= AVAudioFramePosition(UInt32.max) else {
            return .failure(.tooShort)
        }

        let targetCount = Int(targetFrames)
        let chunkCapacity = min(renderChunkFrames, AVAudioFrameCount(targetCount))
        guard let excerpt = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(targetCount)),
              let dstChannels = excerpt.floatChannelData,
              let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkCapacity) else {
            return .failure(.renderFailed)
        }

        file.framePosition = startFrame
        var written = 0
        var didWrap = false
        var iterations = 0
        let maxIterations = max(2048, (targetCount / 128) + 64)

        while written < targetCount {
            if isCancelled() { return .failure(.cancelled) }
            iterations += 1
            guard iterations <= maxIterations else { return .failure(.renderFailed) }

            let remainingTarget = targetCount - written
            let currentPos = file.framePosition
            guard currentPos >= 0 else { return .failure(.renderFailed) }
            let remainingInFile = totalFrames - currentPos
            if remainingInFile <= 0 {
                if loop && !didWrap && startFrame > 0 {
                    didWrap = true
                    file.framePosition = 0
                    continue
                }
                break
            }

            let toRead = AVAudioFrameCount(min(Int64(chunkCapacity), Int64(remainingTarget), remainingInFile))
            guard toRead > 0 else { break }

            chunk.frameLength = 0
            do {
                try file.read(into: chunk, frameCount: toRead)
            } catch {
                return .failure(.renderFailed)
            }

            let readCount = Int(chunk.frameLength)
            if readCount == 0 {
                if loop && !didWrap && startFrame > 0 {
                    didWrap = true
                    file.framePosition = 0
                    continue
                }
                break
            }

            guard let srcChannels = chunk.floatChannelData else {
                return .failure(.renderFailed)
            }
            let copyCount = min(readCount, remainingTarget)
            for ch in 0..<channelCount {
                let src = srcChannels[ch]
                let dst = dstChannels[ch].advanced(by: written)
                for i in 0..<copyCount {
                    let value = src[i]
                    guard value.isFinite, abs(value) <= maxSampleMagnitude else {
                        return .failure(.nonFiniteSignal)
                    }
                    dst[i] = value
                }
            }
            written += copyCount
        }

        guard written >= Int(minFrames) else {
            return .failure(.tooShort)
        }
        excerpt.frameLength = AVAudioFrameCount(written)
        return .success(excerpt)
    }

    // MARK: - Helpers & Streaming BS.1770 Meter

    private static func isSupportedSampleRate(_ sampleRate: Double) -> Bool {
        sampleRate.isFinite && sampleRate >= minimumSampleRate && sampleRate <= maximumSampleRate
    }

    private static func minimumFrames(for sampleRate: Double) -> Int {
        max(Int((minimumExcerptSeconds * sampleRate).rounded()),
            Int(ceil(minimumExcerptSeconds * sampleRate)))
    }

    private static func normalizeNonPositive(_ value: Float) -> Float {
        guard value.isFinite, value < 0 else { return 0 }
        return abs(value) < 1e-6 ? 0 : value
    }

    private struct Biquad {
        let b0: Double
        let b1: Double
        let b2: Double
        let a1: Double
        let a2: Double
    }

    private struct ChannelState {
        var s1z1: Double = 0
        var s1z2: Double = 0
        var s2z1: Double = 0
        var s2z2: Double = 0
    }

    private struct ActiveBlock {
        var count: Int
        var energy: Double
    }

    private struct BS1770Meter {
        private let stage1: Biquad
        private let stage2: Biquad
        private let channelCount: Int
        private let blockLength: Int
        private let hopLength: Int
        private var states: [ChannelState]
        private var sampleIndex: Int = 0
        private var active: [ActiveBlock] = []
        private var gatedBlocks: [Double] = []
        private var invalid: Bool = false

        init?(sampleRate: Double, channelCount: Int) {
            guard (1...2).contains(channelCount),
                  AuditionLevel.isSupportedSampleRate(sampleRate) else {
                return nil
            }
            let blockLength = Int((0.4 * sampleRate).rounded())
            let hopLength = Int((0.1 * sampleRate).rounded())
            guard blockLength > 0, hopLength > 0 else { return nil }

            let (s1, s2) = Self.kWeightingStages(sampleRate: sampleRate)
            self.stage1 = s1
            self.stage2 = s2
            self.channelCount = channelCount
            self.blockLength = blockLength
            self.hopLength = hopLength
            self.states = Array(repeating: ChannelState(), count: channelCount)
            self.active.reserveCapacity(6)
        }

        mutating func feed(channels: [[Float]], frameCount: Int) -> Bool {
            for frame in 0..<frameCount {
                var sumSq = 0.0
                for ch in 0..<channelCount {
                    let sample = channels[ch][frame]
                    guard sample.isFinite, abs(sample) <= AuditionLevel.maxSampleMagnitude else {
                        invalid = true
                        return false
                    }
                    let y = filterSample(Double(sample), channel: ch)
                    guard y.isFinite else {
                        invalid = true
                        return false
                    }
                    sumSq += y * y
                }
                guard sumSq.isFinite else {
                    invalid = true
                    return false
                }
                accumulateFrame(power: sumSq)
            }
            return true
        }

        mutating func feed(channelData: UnsafePointer<UnsafeMutablePointer<Float>>, frameCount: Int) -> Bool {
            for frame in 0..<frameCount {
                var sumSq = 0.0
                for ch in 0..<channelCount {
                    let sample = channelData[ch][frame]
                    guard sample.isFinite, abs(sample) <= AuditionLevel.maxSampleMagnitude else {
                        invalid = true
                        return false
                    }
                    let y = filterSample(Double(sample), channel: ch)
                    guard y.isFinite else {
                        invalid = true
                        return false
                    }
                    sumSq += y * y
                }
                guard sumSq.isFinite else {
                    invalid = true
                    return false
                }
                accumulateFrame(power: sumSq)
            }
            return true
        }

        func finishPower() -> Double? {
            guard !invalid, sampleIndex >= blockLength, !gatedBlocks.isEmpty else {
                return nil
            }
            var sumAboveAbs = 0.0
            for power in gatedBlocks {
                sumAboveAbs += power
            }
            guard sumAboveAbs.isFinite, sumAboveAbs > 0 else { return nil }

            let relativeGate = AuditionLevel.relativeGateFactor * (sumAboveAbs / Double(gatedBlocks.count))
            var sumAboveRel = 0.0
            var countAboveRel = 0
            for power in gatedBlocks where power >= relativeGate {
                sumAboveRel += power
                countAboveRel += 1
            }
            guard countAboveRel > 0 else { return nil }

            let meanPower = sumAboveRel / Double(countAboveRel)
            return meanPower.isFinite && meanPower > 0 ? meanPower : nil
        }

        func finishLKFS() -> Double? {
            guard let power = finishPower() else { return nil }
            let lkfs = AuditionLevel.lkfsOffset + 10.0 * log10(power)
            return lkfs.isFinite ? lkfs : nil
        }

        private mutating func filterSample(_ x: Double, channel: Int) -> Double {
            var st = states[channel]
            let y1 = stage1.b0 * x + st.s1z1
            st.s1z1 = stage1.b1 * x - stage1.a1 * y1 + st.s1z2
            st.s1z2 = stage1.b2 * x - stage1.a2 * y1

            let y2 = stage2.b0 * y1 + st.s2z1
            st.s2z1 = stage2.b1 * y1 - stage2.a1 * y2 + st.s2z2
            st.s2z2 = stage2.b2 * y1 - stage2.a2 * y2

            states[channel] = st
            return y2
        }

        private mutating func accumulateFrame(power: Double) {
            if sampleIndex % hopLength == 0 {
                active.append(ActiveBlock(count: 0, energy: 0))
            }
            for i in active.indices {
                active[i].energy += power
                active[i].count += 1
            }
            if let first = active.first, first.count == blockLength {
                active.removeFirst()
                let meanBlockPower = first.energy / Double(blockLength)
                if meanBlockPower.isFinite && meanBlockPower >= AuditionLevel.absoluteGatePower {
                    gatedBlocks.append(meanBlockPower)
                }
            }
            sampleIndex += 1
        }

        /// 48 kHz 复用 `room_eq/dsp.py` 的 ITU-R BS.1770 精确系数；其余受支持采样率（含 44.1 kHz）
        /// 按同一模拟原型经双线性变换生成对应 K 加权两节 IIR 系数，避免把 48 kHz 系数直接套用。
        private static func kWeightingStages(sampleRate fs: Double) -> (Biquad, Biquad) {
            if abs(fs - 48_000.0) < 1e-6 {
                let s1 = Biquad(
                    b0: 1.53512485958697,
                    b1: -2.69169618940638,
                    b2: 1.19839281085285,
                    a1: -1.69065929318241,
                    a2: 0.73248077421585
                )
                let s2 = Biquad(
                    b0: 1.0,
                    b1: -2.0,
                    b2: 1.0,
                    a1: -1.99004745483398,
                    a2: 0.99007225036621
                )
                return (s1, s2)
            }

            // Stage 1: ITU-R BS.1770 头部声学高架预滤波（模拟原型经双线性变换）
            let db = 3.999843853973347
            let f0Shelf = 1681.974450955533
            let qShelf = 0.7071752369554196
            let k1 = tan(.pi * f0Shelf / fs)
            let vh = pow(10.0, db / 20.0)
            let vb = pow(vh, 0.4996667741545416)
            let a0Shelf = 1.0 + k1 / qShelf + k1 * k1
            let s1 = Biquad(
                b0: (vh + vb * k1 / qShelf + k1 * k1) / a0Shelf,
                b1: 2.0 * (k1 * k1 - vh) / a0Shelf,
                b2: (vh - vb * k1 / qShelf + k1 * k1) / a0Shelf,
                a1: 2.0 * (k1 * k1 - 1.0) / a0Shelf,
                a2: (1.0 - k1 / qShelf + k1 * k1) / a0Shelf
            )

            // Stage 2: ITU-R BS.1770 RLB 高通滤波（保持分子 [1, -2, 1] 与 -0.691 偏置口径一致）
            let f0HP = 38.13547087602444
            let qHP = 0.5003270373238773
            let k2 = tan(.pi * f0HP / fs)
            let a0HP = 1.0 + k2 / qHP + k2 * k2
            let s2 = Biquad(
                b0: 1.0,
                b1: -2.0,
                b2: 1.0,
                a1: 2.0 * (k2 * k2 - 1.0) / a0HP,
                a2: (1.0 - k2 / qHP + k2 * k2) / a0HP
            )

            return (s1, s2)
        }
    }
}
