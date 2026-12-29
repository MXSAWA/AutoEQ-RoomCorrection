import AVFoundation

/// The same filter and trim settings are used for playback and verification.
struct EQPlan: Equatable, Sendable {
    enum AuditionMode: String, CaseIterable, Identifiable, Sendable {
        case original
        case bassOnly
        case full

        var id: String { rawValue }

        var shortLabel: String {
            switch self {
            case .original: "A 原声"
            case .bassOnly: "仅低频"
            case .full: "B 完整"
            }
        }
    }

    static let centers = SpeakerProbe.bands.map(Float.init)
    static let bassCeilingHz: Float = 250
    let sampleRate: Double
    let gains: [Float]
    let active: [Bool]
    let preampDB: Float

    private struct Bell: Equatable, Sendable {
        let index: Int
        let center: Double
        let up: Double
        let down: Double
    }

    private let bells: [Bell]

    init(gains input: [Float], sampleRate: Double) {
        let rate = Self.effectiveRate(sampleRate)
        self.sampleRate = rate
        let enabled = Self.centers.map { Self.isActive(center: Double($0), sampleRate: rate) }
        let settings: [Float] = Self.centers.indices.map { i in
            guard input.indices.contains(i), input[i].isFinite else { return 0 }
            return min(6, max(-6, input[i]))
        }
        active = enabled
        gains = settings
        // Estimate overlap conservatively: ignore cuts, include every center
        // and use an RBJ one-octave bell at 48 samples per octave. Apple does
        // not specify the internal biquads. Keep an extra 1.5 dB of margin.
        var allBells: [Bell] = []
        var boosts: [Bell] = []
        for i in settings.indices where enabled[i] && abs(settings[i]) > 1e-5 {
            let w = 2 * Double.pi * Double(Self.centers[i]) / rate
            let a = pow(10.0, Double(settings[i]) / 40)
            let alpha = sin(w) * sinh(log(2.0) * 0.5 * w / sin(w))
            let bell = Bell(index: i, center: cos(w), up: alpha * a, down: alpha / a)
            allBells.append(bell)
            if settings[i] > 0 { boosts.append(bell) }
        }
        bells = allBells
        guard !boosts.isEmpty else { preampDB = 0; return }
        let frequencies = (0...480).map { 20 * exp2(Double($0) / 48) } + SpeakerProbe.bands
        var peakPower = 1.0
        for frequency in frequencies where frequency < rate / 2 {
            let w = 2 * Double.pi * frequency / rate
            let c = cos(w), s = sin(w)
            var power = 1.0
            for bell in boosts {
                let d = c - bell.center, up = bell.up * s, down = bell.down * s
                power *= (d * d + up * up) / (d * d + down * down)
            }
            peakPower = max(peakPower, power)
        }
        preampDB = -Float(ceil((10 * log10(peakPower) + 1.5) * 10) / 10)
    }

    /// 与 `init` 相同的采样率归一化：非法或低于 32 kHz 时按 48 kHz 处理。
    static func effectiveRate(_ sampleRate: Double) -> Double {
        sampleRate.isFinite && sampleRate >= 32_000 ? sampleRate : 48_000
    }

    /// 某中心频率在该采样率下是否启用（与 `init` 中 `active` 的判据一致）。
    static func isActive(center: Double, sampleRate: Double) -> Bool {
        center < effectiveRate(sampleRate) * 0.49
    }

    /// 单个 1 倍频程 RBJ 钟形滤波器在 `frequency` 处的响应（dB），公式与 `init`/`responseDB` 完全相同。
    /// 供房间校正拟合预建单位增益响应矩阵，避免在搜索循环中重复构造带 480 点余量扫描的 `EQPlan`。
    static func bellResponseDB(center: Double, gainDB: Double, frequency: Double, sampleRate: Double) -> Double {
        let rate = effectiveRate(sampleRate)
        guard abs(gainDB) > 1e-9, frequency > 0, frequency < rate / 2 else { return 0 }
        let wc = 2 * Double.pi * center / rate
        let a = pow(10.0, gainDB / 40)
        let alpha = sin(wc) * sinh(log(2.0) * 0.5 * wc / sin(wc))
        let w = 2 * Double.pi * frequency / rate
        let d = cos(w) - cos(wc), s = sin(w)
        let up = alpha * a * s, down = alpha / a * s
        let power = (d * d + up * up) / (d * d + down * down)
        return 10 * log10(max(power, 1e-12))
    }

    func bandEnabled(_ index: Int, mode: AuditionMode) -> Bool {
        guard active.indices.contains(index), active[index] else { return false }
        switch mode {
        case .original: return false
        case .bassOnly: return Self.centers[index] <= Self.bassCeilingHz
        case .full: return true
        }
    }

    /// 评估当前十段一倍频程参量滤波器在指定频率上的叠加响应（dB，不含前级衰减）。
    func responseDB(at frequency: Double, mode: AuditionMode = .full) -> Double {
        guard mode != .original, frequency > 0, frequency < sampleRate / 2 else { return 0 }
        let w = 2 * Double.pi * frequency / sampleRate
        let c = cos(w), s = sin(w)
        var power = 1.0
        for bell in bells where bandEnabled(bell.index, mode: mode) {
            let d = c - bell.center, up = bell.up * s, down = bell.down * s
            power *= (d * d + up * up) / (d * d + down * down)
        }
        return 10 * log10(max(power, 1e-12))
    }

    /// 基于实测相对响应与滤波器叠加传递函数计算预估校正后频响（dB）。
    func predictedRelativeDB(from report: SpeakerProbe.Report, mode: AuditionMode = .full) -> [Double] {
        let count = min(SpeakerProbe.bands.count, report.relativeDB.count)
        return (0..<count).map { i in
            report.relativeDB[i] + responseDB(at: SpeakerProbe.bands[i], mode: mode)
        }
    }

    func apply(to eq: AVAudioUnitEQ, enabled: Bool) {
        apply(to: eq, mode: enabled ? .full : .original)
    }

    func apply(to eq: AVAudioUnitEQ, mode: AuditionMode, globalGainFloor: Float? = nil) {
        precondition(eq.bands.count == Self.centers.count)
        // Preserve the same trim across original / bass-only / full (or blind-test slots)
        // to avoid level jumps. Apply extra attenuation before a boost and release it after a cut.
        // Avoid touching unrelated filters while the user drags one slider.
        let targetGain = min(preampDB, globalGainFloor ?? preampDB)
        if targetGain < eq.globalGain { eq.globalGain = targetGain }
        for i in Self.centers.indices {
            let band = eq.bands[i]
            let on = bandEnabled(i, mode: mode)
            guard active[i] else {
                if !band.bypass { band.bypass = true }
                continue
            }
            if band.filterType != .parametric { band.filterType = .parametric }
            if band.frequency != Self.centers[i] { band.frequency = Self.centers[i] }
            if band.bandwidth != 1 { band.bandwidth = 1 }
            if band.gain != gains[i] { band.gain = gains[i] }
            if band.bypass == on { band.bypass = !on }
        }
        if eq.globalGain != targetGain { eq.globalGain = targetGain }
    }
}
