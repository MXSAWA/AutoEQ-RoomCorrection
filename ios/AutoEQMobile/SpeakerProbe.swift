import Foundation

/// SpeakerProbe：iPhone 单机测量蓝牙音箱房间响应，离线分析得到 10 段参量 EQ 增益（dB）。
/// 使用流程：先开始录音，至少 0.6 秒后再播放 `stimulus(rate:)`；播放结束后继续录音至少 0.8 秒。
/// 然后在后台调用 `analyzeInBackground`，或在非主线程直接调用 `analyze`。
/// 时序假设：播放开头有 0.3 秒静音，随后是 4 秒稳态多音信号，播放延迟未知（0–0.8 秒）。
enum SpeakerProbe {
    static let bands: [Double] = [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let leadSilence = 0.3, toneDuration = 4.0, ramp = 0.08, peakCap: Float = 0.28
    struct Report: Sendable, Equatable {
        let relativeDB, targetDB: [Double]
        let trusted: [Bool]
        let gains: [Float]
    }

    /// 每段在中心频率附近采样三个点，减小单个窄谷的影响。
    private static let ratios: [Double] = [0.88, 1.0, 1.14]

    enum ProbeError: LocalizedError {
        case unsupportedRate, insufficientData, clipping, silence, lowSNR, weakReference, unstable, mainThread
        var errorDescription: String? {
            switch self {
            case .unsupportedRate: return "不支持的采样率，仅支持 44100 Hz 或 48000 Hz。"
            case .insufficientData: return "录音数据不足：请在播放前至少 0.6 秒开始录音，并在播放结束后继续录音至少 0.8 秒。"
            case .clipping: return "录音出现削波或无效采样，请降低音箱音量后重试。"
            case .silence: return "未检测到测试音，请检查麦克风权限和蓝牙音箱连接。"
            case .lowSNR: return "测试音信噪比不足。请将音箱或手机音量调至 50%–70%，并将手机置于距音箱 0.5–1 米处重试。"
            case .weakReference: return "500 Hz 至 2 kHz 的中频基准不完整。请检查麦克风无遮挡并适当提高音箱音量后重测。"
            case .unstable: return "测量期间电平起伏较大或受到突发噪声干扰。请保持手机静止与环境安静后重试。"
            case .mainThread: return "分析不能在主线程运行，请在后台执行。"
            }
        }
    }

    /// 第 i 个频段的探测频率。相邻频段错开约 4.5%，避免低阶谐波落到相邻频段的探测频点上。
    static func toneFrequencies(band i: Int) -> [Double] {
        let stagger = i % 2 == 0 ? 1.0 : 1.045
        return ratios.map { bands[i] * $0 * stagger }
    }

    /// 测试信号：0.3 秒静音，加 4 秒稳态多音（共 30 个正弦）。每个音幅度相同，所以每个频段输入功率相等。
    /// 相位用固定种子的伪随机数生成，使各音互不相关。首尾加 20 ms 升余弦渐变，峰值不超过 0.1 FS。
    /// 采样率不受支持时返回空数组。
    static func stimulus(rate: Int) -> [Float] {
        guard rate == 44100 || rate == 48000 else { return [] }
        let fs = Double(rate), lead = Int(leadSilence * fs), n = Int(toneDuration * fs), r = Int(ramp * fs)
        var tone = [Double](repeating: 0, count: n)
        var seed: UInt64 = 0x5EED_1234_ABCD
        for i in bands.indices {
            for f in toneFrequencies(band: i) {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407   // LCG
                let phase = Double(seed >> 11) / 9007199254740992 * 2 * .pi
                let w = 2 * .pi * f / fs
                for k in 0..<n { tone[k] += sin(w * Double(k) + phase) }
            }
        }
        let peak = tone.reduce(0) { max($0, abs($1)) }
        let gain = Double(peakCap) * 0.99 / max(peak, 1e-9)                  // 峰值上限 0.1 FS
        var out = [Float](repeating: 0, count: lead + n)
        for k in 0..<n {
            let e = min(k, n - 1 - k)
            let env = e < r ? 0.5 - 0.5 * cos(.pi * Double(e) / Double(r)) : 1.0
            out[lead + k] = Float(tone[k] * gain * env)
        }
        return out
    }

    /// 便捷方法：在后台分离任务中运行 `analyze`，保证不在主线程。
    static func analyzeInBackground(_ samples: [Float], rate: Int) async throws -> [Float] {
        try await Task.detached(priority: .userInitiated) { try analyze(samples, rate: rate) }.value
    }

    /// 分析单声道录音，返回 10 个增益（dB），顺序为 31 Hz 到 16 kHz。不能在主线程调用。
    static func analyze(_ samples: [Float], rate: Int) throws -> [Float] {
        try report(samples, rate: rate).gains
    }

    /// 同一轮采样给出相对响应、目标与建议，界面无需推算测量结果。
    static func report(_ samples: [Float], rate: Int) throws -> Report {
        guard !Thread.isMainThread else { throw ProbeError.mainThread }
        guard rate == 44100 || rate == 48000 else { throw ProbeError.unsupportedRate }
        let fs = Double(rate)
        // 最短录音长度：0.6 秒预录 + 0.3 秒前导静音 + 4 秒测试音 + 0.8 秒尾部。
        guard Double(samples.count) >= 5.7 * fs else { throw ProbeError.insufficientData }
        guard samples.allSatisfy({ $0.isFinite && abs($0) < 0.98 }) else { throw ProbeError.clipping }

        // 10 ms 帧的 250 Hz 高通 RMS 包络：滤除空调/风扇/桌面振动等低频环境底噪，
        // 避免真实房间低频隆隆声掩盖中高频测试信号起振（原始样本保持未滤波，用于各频段精确测量）。
        let filtered = highPass250Hz(samples, fs: fs)
        let frame = rate / 100
        let rms = stride(from: 0, through: filtered.count - frame, by: frame).map { sqrt(power(filtered, $0, frame)) }
        guard let loudest = rms.max(), loudest > 5e-5 else { throw ProbeError.silence }
        let noise = rms[10..<85].sorted()[37]
        let thr = max(noise * 2.5, 5e-5)                                      // 比高通后底噪高 8 dB
        // 起始点：基线之后第一个连续 200 ms 高于阈值的位置（自动吸收蓝牙 A2DP 延迟）。
        guard let on = (85..<(rms.count - 20)).first(where: { j in rms[j..<j + 20].allSatisfy { $0 > thr } })
        else { throw ProbeError.lowSNR }
        let start = Double(on) * 0.01
        guard (start + toneDuration) * fs <= Double(samples.count) else { throw ProbeError.insufficientData }

        // 只分析平台区内部：起始后 0.5–3.5 秒，五个 1 秒窗，步长 0.5 秒。
        let n = rate, b0 = Int(0.1 * fs)
        let starts = (0..<5).map { Int((start + 0.5 + 0.5 * Double($0)) * fs) }
        let levels = starts.map { 10 * log10(power(filtered, $0, n) + 1e-20) }
        guard levels.max()! - levels.min()! < 4.0 else { throw ProbeError.unstable }

        /// 频段平均功率（线性功率）：该频段各探测音 Goertzel 功率的平均值。
        func bandPower(_ i: Int, _ s: Int, _ length: Int, _ window: [Double]) -> Double {
            let freqs = toneFrequencies(band: i)
            let blocks = length / window.count
            guard blocks > 0 else { return 0 }
            var sum = 0.0
            for block in 0..<blocks {
                for f in freqs {
                    let a = amplitude(samples, s + block * window.count, window, f, fs)
                    sum += a * a
                }
            }
            return sum / Double(blocks * freqs.count)
        }
        var measured = [Double](), lowSNR = [Bool](), shaky = [Bool]()
        for i in bands.indices {
            // 手机与蓝牙音箱时钟独立。高频用约 200 个周期的短窗平均功率，
            // 避免小幅频偏在长窗中相消，误把较强的高频判断为凹谷。
            let size = min(n, Int(200 * fs / bands[i]))
            let hw = hann(size)
            let baseline = Int(0.75 * fs)
            let bw = size <= baseline ? hw : hann(baseline)
            let wp = starts.map { bandPower(i, $0, n, hw) }
            let wdb = wp.map { 10 * log10($0 + 1e-20) }
            let meanPower = wp.reduce(0, +) / Double(wp.count)
            let basePower = bandPower(i, b0, baseline, bw)
            let snrDB = 10 * log10((meanPower + 1e-20) / (basePower + 1e-20))
            lowSNR.append(snrDB < 9.0)
            shaky.append((wdb.max() ?? 0) - (wdb.min() ?? 0) > 4.5)
            // 扣除基线底噪功率（与桌面端 dsp.py 一致），在 9–15 dB 信噪比下仍保持无偏估计。
            let excess = max(meanPower - basePower, 1e-20)
            measured.append(10 * log10(excess))
        }
        if mids.contains(where: { lowSNR[$0] }) { throw ProbeError.lowSNR }
        if mids.contains(where: { shaky[$0] }) { throw ProbeError.unstable }
        // A muted band can still have spectral leakage above a quiet ADC's
        // noise floor. Do not try to equalize bands far below midrange.
        // A missing anchor must not pull its own acceptance threshold down.
        let reference = max(mids.map { measured[$0] }.sorted()[1], measured.sorted()[bands.count / 2])
        let poor = bands.indices.map { lowSNR[$0] || shaky[$0] || measured[$0] < reference - 35 }
        if mids.contains(where: { poor[$0] }) { throw ProbeError.weakReference }
        // 允许小型蓝牙音箱在极低频/极高频自然滚降（最多跳过 6 段，但须保留完整中频锚点及至少 4 个有效段）。
        if poor.filter({ $0 }).count > 6 {
            throw shaky.filter({ $0 }).count > 6 ? ProbeError.unstable : ProbeError.lowSNR
        }

        return makeReport(measured: measured, poor: poor)
    }

    private static let mids = [4, 5, 6]                                       // 500 Hz、1 kHz、2 kHz 作为锚点

    /// 多点空间平均结果：记录合成频响、参与测点数、各频段空间跨度及局部抵消保护状态。
    struct SpatialReport: Equatable, Sendable {
        let report: Report
        let pointCount: Int
        let spreadDB: [Double]
        let nullProtected: [Bool]
        let profile: TargetProfile
    }

    /// Pure target/gain step of `report`; both arrays must have `bands.count` entries.
    static func makeReport(measured: [Double], poor: [Bool],
                           profile: TargetProfile = .default,
                           nullProtected: [Bool]? = nil) -> Report {
        precondition(measured.count == bands.count && poor.count == bands.count)
        let target = profile.targetDB(for: bands)
        let dev = bands.indices.map { measured[$0] - target[$0] }
        let anchor = mids.map { dev[$0] }.reduce(0, +) / Double(mids.count)  // 相对响应，以中频为基准
        let strength = profile.strength.factor
        let gains: [Float] = bands.indices.map { i in
            guard !poor[i] else { return 0 }
            var g = min(3, max(-5, strength * (anchor - dev[i])))
            if bands[i] < 60 || bands[i] > 12000 { g = min(g, 0) }
            if nullProtected?.indices.contains(i) == true, nullProtected?[i] == true {
                g = min(g, 0)
            }
            return Float((g * 10).rounded() / 10)
        }
        return Report(relativeDB: measured.map { $0 - anchor }, targetDB: target,
                      trusted: poor.map { !$0 }, gains: gains)
    }

    /// 合并 1–3 个听音位置测量（功率域平均），并在位置方差 > 5 dB 时自动禁止正向提升以防追逐局部抵消。
    static func combine(takes: [SpeakerTake], profile: TargetProfile = .default) -> SpatialReport? {
        guard let main = takes.first else { return nil }
        let validTakes = takes.filter {
            $0.rate == main.rate && abs($0.systemVolume - main.systemVolume) < 0.01
        }
        guard !validTakes.isEmpty else { return nil }
        if validTakes.count == 1 {
            let r = validTakes[0].report
            let poor = r.trusted.map { !$0 }
            let rebuilt = makeReport(measured: r.relativeDB, poor: poor, profile: profile)
            return SpatialReport(report: rebuilt,
                                 pointCount: 1,
                                 spreadDB: Array(repeating: 0, count: bands.count),
                                 nullProtected: Array(repeating: false, count: bands.count),
                                 profile: profile)
        }

        let required = max(2, validTakes.count - 1)
        var averaged = [Double](repeating: 0, count: bands.count)
        var poor = [Bool](repeating: false, count: bands.count)
        var spreads = [Double](repeating: 0, count: bands.count)
        var nullProtected = [Bool](repeating: false, count: bands.count)

        for i in bands.indices {
            let vals = validTakes.compactMap { take -> Double? in
                guard take.report.trusted.indices.contains(i),
                      take.report.relativeDB.indices.contains(i),
                      take.report.trusted[i],
                      take.report.relativeDB[i].isFinite else { return nil }
                return take.report.relativeDB[i]
            }
            guard vals.count >= required else {
                poor[i] = true
                continue
            }
            // 声学能量功率域平均，避免单点深谷拉偏整体空间响应。
            let meanPower = vals.reduce(0.0) { $0 + pow(10.0, $1 / 10.0) } / Double(vals.count)
            averaged[i] = 10.0 * log10(max(meanPower, 1e-12))
            let spread = (vals.max() ?? 0) - (vals.min() ?? 0)
            spreads[i] = spread
            if spread > 5.0 {
                nullProtected[i] = true
            }
        }
        guard mids.allSatisfy({ !poor[$0] }) else { return nil }
        let combined = makeReport(measured: averaged, poor: poor, profile: profile, nullProtected: nullProtected)
        return SpatialReport(report: combined,
                             pointCount: validTakes.count,
                             spreadDB: spreads,
                             nullProtected: nullProtected,
                             profile: profile)
    }

    /// 二阶 250 Hz 巴特沃斯高通滤波器（仅用于起振包络与平台稳定性检测，不改变原始测量样本）。
    private static func highPass250Hz(_ x: [Float], fs: Double) -> [Float] {
        let w0 = 2.0 * .pi * 250.0 / fs
        let cosw = cos(w0)
        let alpha = sin(w0) / sqrt(2.0)
        let a0 = 1.0 + alpha
        let b0 = (1.0 + cosw) / (2.0 * a0)
        let b1 = -(1.0 + cosw) / a0
        let b2 = b0
        let a1 = (-2.0 * cosw) / a0
        let a2 = (1.0 - alpha) / a0
        var out = [Float](repeating: 0, count: x.count)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in x.indices {
            let xi = Double(x[i])
            let yi = b0 * xi + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = xi; y2 = y1; y1 = yi
            out[i] = Float(yi)
        }
        return out
    }

    /// 均方值，范围为 x[s..<s+n]。
    private static func power(_ x: [Float], _ s: Int, _ n: Int) -> Double {
        var acc = 0.0
        for k in s..<(s + n) { acc += Double(x[k]) * Double(x[k]) }
        return acc / Double(n)
    }

    /// 周期型 Hann 窗。
    private static func hann(_ n: Int) -> [Double] {
        (0..<n).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(n)) }
    }

    /// 加 Hann 窗的 Goertzel：估计频率 f 处正弦的峰值幅度（窗的相干增益为 0.5）。
    private static func amplitude(_ x: [Float], _ s: Int, _ w: [Double], _ f: Double, _ fs: Double) -> Double {
        let c = 2 * cos(2 * .pi * f / fs)
        var s1 = 0.0, s2 = 0.0
        for k in 0..<w.count {
            let s0 = Double(x[s + k]) * w[k] + c * s1 - s2
            s2 = s1; s1 = s0
        }
        return sqrt(max(s1 * s1 + s2 * s2 - c * s1 * s2, 0)) * 4 / Double(w.count)
    }
}
