import Accelerate
import Foundation

/// SpeakerProbe：iPhone 蓝牙音箱声学扫频测量，离线分析得到 10 段参量 EQ 增益（dB）。
/// 扫频信号与桌面端 room_eq/dsp.py 采用同一 Farina 对数正弦扫频公式（22 Hz–20 kHz，4 秒），
/// 配合三段中频匹配滤波对齐（自动吸收蓝牙 A2DP 延迟与低频底噪）及 Hann 窗 1/4 倍频程带内功率积分（免疫蓝牙时钟频偏和谐波失真）。
/// 使用流程：先开始录音，至少 0.6 秒后再播放 `stimulus(rate:)`；播放结束后继续录音至少 0.8 秒。
/// 然后在后台调用 `analyzeInBackground`，或在非主线程直接调用 `analyze` / `report`。
enum SpeakerProbe {
    static let bands: [Double] = [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let leadSilence = 0.3, toneDuration = 4.0, ramp = 0.05, peakCap: Float = 0.35
    static let sweepF0 = 22.0, sweepF1 = 20_000.0

    struct Report: Sendable, Equatable {
        let relativeDB, targetDB: [Double]
        let trusted: [Bool]
        let gains: [Float]
    }

    enum ProbeError: LocalizedError {
        case unsupportedRate, insufficientData, clipping, silence, lowSNR, weakReference, unstable, mainThread
        var errorDescription: String? {
            switch self {
            case .unsupportedRate: return "不支持的采样率，仅支持 44100 Hz 或 48000 Hz。"
            case .insufficientData: return "录音数据不足：请在播放前至少 0.6 秒开始录音，并在播放结束后继续录音至少 0.8 秒。"
            case .clipping: return "录音出现削波或无效采样，请适当调低音箱音量后重试。"
            case .silence: return "未检测到扫频信号，请检查麦克风权限和蓝牙音箱连接。"
            case .lowSNR: return "扫频信噪比不足。请将音箱或手机音量调至 50%–70%，并将手机置于距音箱 0.5–1 米处重试。"
            case .weakReference: return "500 Hz 至 2 kHz 的中频基准不完整。请检查麦克风无遮挡并适当提高音箱音量后重测。"
            case .unstable: return "扫频期间信号中断或受到突发噪声干扰。请保持手机静止与环境安静后重试。"
            case .mainThread: return "分析不能在主线程运行，请在后台执行。"
            }
        }
    }

    /// 扫频轨迹解析时间：瞬时频率 f 相对于扫频起点的秒数。
    static func sweepTime(for frequency: Double) -> Double {
        toneDuration * log(frequency / sweepF0) / log(sweepF1 / sweepF0)
    }

    /// 与桌面端一致的对数正弦扫频（Farina 方法）：0.3 秒前导静音 + 4.0 秒 22 Hz–20 kHz 对数扫频。
    /// 首尾 50 ms 升余弦渐变防爆音，峰值上限 0.35 FS（−9.1 dBFS）。采样率不受支持时返回空数组。
    static func stimulus(rate: Int) -> [Float] {
        guard rate == 44100 || rate == 48000 else { return [] }
        let fs = Double(rate)
        let lead = Int((leadSilence * fs).rounded())
        let n = Int((toneDuration * fs).rounded())
        let r = Int((ramp * fs).rounded())
        let ln = log(sweepF1 / sweepF0)
        let coeff = 2.0 * .pi * sweepF0 * toneDuration / ln
        var out = [Float](repeating: 0, count: lead + n)
        for k in 0..<n {
            let t = Double(k) / fs
            let phase = coeff * (exp(t * ln / toneDuration) - 1.0)
            let edge = min(k, n - 1 - k)
            let env = edge < r ? 0.5 - 0.5 * cos(.pi * Double(edge) / Double(r)) : 1.0
            out[lead + k] = Float(sin(phase) * env * Double(peakCap))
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

    /// 同一轮扫频录音给出相对响应、目标与建议，界面无需推算测量结果。
    static func report(_ samples: [Float], rate: Int) throws -> Report {
        guard !Thread.isMainThread else { throw ProbeError.mainThread }
        guard rate == 44100 || rate == 48000 else { throw ProbeError.unsupportedRate }
        let fs = Double(rate)
        // 最短录音长度：0.6 秒预录 + 0.3 秒前导静音 + 4 秒扫频 + 0.8 秒尾部。
        guard Double(samples.count) >= 5.7 * fs else { throw ProbeError.insufficientData }
        guard samples.allSatisfy({ $0.isFinite && abs($0) < 0.98 }) else { throw ProbeError.clipping }

        let rawPeak = samples.reduce(Float(0)) { max($0, abs($1)) }
        guard rawPeak > 5e-5 else { throw ProbeError.silence }

        // 参考扫频（去掉前导静音）
        let fullStim = stimulus(rate: rate)
        let leadSamples = Int((leadSilence * fs).rounded())
        let refSweep = Array(fullStim[leadSamples...])

        // 1. 通过三段中频（500 / 1000 / 2000 Hz）短时匹配滤波对齐扫频起点 t0：
        //    自动吸收未知蓝牙 A2DP 延迟、免疫 < 250 Hz 房间低频底噪、免疫小型音箱低频/高频滚降与 ±400 ppm 时钟漂移。
        guard let (t0, corrRatio) = alignSweepStart(samples: samples, refSweep: refSweep, fs: fs) else {
            throw ProbeError.insufficientData
        }
        guard corrRatio >= 4.0 else {
            throw ProbeError.lowSNR
        }
        guard (t0 + toneDuration) * fs <= Double(samples.count) + 0.05 * fs else {
            throw ProbeError.insufficientData
        }

        // 2. 扫频中段连续性检查（250 Hz–6000 Hz）：检测中途掉帧/静音中断或突发冲击噪声。
        let hp = highPass250Hz(samples, fs: fs)
        let segStart = Int(((t0 + sweepTime(for: 250.0)) * fs).rounded())
        let segEnd = min(hp.count, Int(((t0 + sweepTime(for: 6000.0)) * fs).rounded()))
        let frameLen = max(1, rate / 10) // 100 ms 帧
        if segEnd - segStart >= frameLen * 6 {
            var frameRMS: [Double] = []
            var pos = segStart
            while pos + frameLen <= segEnd {
                frameRMS.append(sqrt(power(hp, pos, frameLen)))
                pos += frameLen
            }
            let sorted = frameRMS.sorted()
            let medianRMS = sorted[sorted.count / 2]
            if medianRMS > 1e-6 {
                var consecutiveDrops = 0
                for v in frameRMS {
                    if v < medianRMS * 0.15 {
                        consecutiveDrops += 1
                        if consecutiveDrops >= 3 { throw ProbeError.unstable }
                    } else {
                        consecutiveDrops = 0
                    }
                    if v > medianRMS * 8.0 { throw ProbeError.unstable }
                }
            }
        }

        // 3. 沿扫频轨迹逐段做 Hann 窗 FFT 1/4 倍频程带内功率积分：
        //    每段积分 [fc / 2^(1/8), fc * 2^(1/8)]，强旁瓣抑制（-31.5 dB）天然排除 2/3 次谐波并免疫蓝牙时钟微偏，
        //    同时扣除 0.10–0.75 s 静音基线的同频带底噪功率。
        let nfft = 16_384
        let win = hann(nfft)
        guard let fftSetup = vDSP_create_fftsetupD(vDSP_Length(14), FFTRadix(kFFTRadix2)) else {
            throw ProbeError.insufficientData
        }
        defer { vDSP_destroy_fftsetupD(fftSetup) }

        let b0 = Int((0.10 * fs).rounded())
        let b1 = max(b0, Int((0.75 * fs).rounded()) - nfft)

        var measured = [Double]()
        var lowSNR = [Bool]()
        measured.reserveCapacity(bands.count)
        lowSNR.reserveCapacity(bands.count)

        for fc in bands {
            let tCenter = sweepTime(for: fc)
            let refCenter = Int((tCenter * fs).rounded())
            let sigCenter = Int(((t0 + tCenter) * fs).rounded())

            let refP = bandFFTPower(refSweep, start: refCenter - nfft / 2, nfft: nfft,
                                    log2n: 14, setup: fftSetup, window: win, fs: fs, fc: fc)
            let sigP = bandFFTPower(samples, start: sigCenter - nfft / 2, nfft: nfft,
                                    log2n: 14, setup: fftSetup, window: win, fs: fs, fc: fc)
            let baseP0 = bandFFTPower(samples, start: b0, nfft: nfft,
                                      log2n: 14, setup: fftSetup, window: win, fs: fs, fc: fc)
            let baseP1 = bandFFTPower(samples, start: b1, nfft: nfft,
                                      log2n: 14, setup: fftSetup, window: win, fs: fs, fc: fc)
            let baseP = 0.5 * (baseP0 + baseP1)

            let snrDB = 10.0 * log10((sigP + 1e-20) / (baseP + 1e-20))
            lowSNR.append(snrDB < 9.0)
            let excess = max(sigP - baseP, 1e-20)
            measured.append(10.0 * log10(excess / max(refP, 1e-20)))
        }

        if mids.contains(where: { lowSNR[$0] }) { throw ProbeError.lowSNR }

        // 防止极低频/极高频滚降段的微弱泄漏被当作有效频响。
        let reference = max(mids.map { measured[$0] }.sorted()[1], measured.sorted()[bands.count / 2])
        let poor = bands.indices.map { lowSNR[$0] || measured[$0] < reference - 35.0 }
        if mids.contains(where: { poor[$0] }) { throw ProbeError.weakReference }
        // 允许小型蓝牙音箱在极低频/极高频自然滚降（最多跳过 6 段，保留完整中频锚点及至少 4 个有效段）。
        if poor.filter({ $0 }).count > 6 {
            throw ProbeError.lowSNR
        }

        return makeReport(measured: measured, poor: poor, sampleRate: fs)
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
                           nullProtected: [Bool]? = nil,
                           sampleRate: Double = 48_000) -> Report {
        precondition(measured.count == bands.count && poor.count == bands.count)
        let target = profile.targetDB(for: bands)
        let dev = bands.indices.map { measured[$0] - target[$0] }
        let anchor = mids.map { dev[$0] }.reduce(0, +) / Double(mids.count)  // 相对响应，以中频为基准
        let strength = profile.strength.factor
        let rate = EQPlan.effectiveRate(sampleRate)
        // 期望校正量（未截幅）：strength × (target − relative)；relative = measured − anchor。
        let desired: [Double] = bands.indices.map { strength * (anchor - dev[$0]) }
        // 每段可用性与增益上限：不可信或超出有效采样率的段固定为 0；31/16k 与局部抵消段禁止正增益。
        let usable: [Bool] = bands.indices.map { !poor[$0] && EQPlan.isActive(center: bands[$0], sampleRate: rate) }
        let upper: [Double] = bands.indices.map { i in
            var cap = 3.0
            if bands[i] < 60 || bands[i] > 12000 { cap = 0 }
            if nullProtected?.indices.contains(i) == true, nullProtected?[i] == true { cap = 0 }
            return cap
        }
        // 基准：逐段独立增益（原算法），作为拟合起点与任何恶化时的回退。
        let base: [Float] = bands.indices.map { i in
            guard usable[i] else { return 0 }
            let g = min(upper[i], max(-5, desired[i]))
            return Float((g * 10).rounded() / 10)
        }
        let relative = measured.map { $0 - anchor }
        let gains = stackedFit(base: base, desired: desired, usable: usable, upper: upper,
                               relative: relative, target: target, rate: rate)
        return Report(relativeDB: relative, targetDB: target,
                      trusted: poor.map { !$0 }, gains: gains)
    }

    /// 叠加响应约束拟合：以逐段增益为基准，在可信有效频段上最小化
    /// 真实叠加响应（1 倍频程钟形滤波器 dB 响应之和）与期望校正量的平方误差。
    /// 与桌面端思路相近（考虑相邻滤波器重叠），但不声称与桌面端完全等效。
    /// 约束：需衰减段在 [-5, 0]，需提升段在 [0, upper]，中性段固定为 0——
    /// 不跨符号，故不会为抵消邻段而反向动作。
    /// 性能：各段在 0.1 dB 网格上的响应表只构建一次，坐标下降全部在小表上完成；
    /// 带 480 点余量扫描的 `EQPlan` 不进入搜索循环，仅在最后对基准/候选各构建一次用于验收。
    private static func stackedFit(base: [Float], desired: [Double], usable: [Bool], upper: [Double],
                                   relative: [Double], target: [Double], rate: Double) -> [Float] {
        let idx: [Int] = bands.indices.filter { usable[$0] }
        guard !idx.isEmpty, idx.allSatisfy({ desired[$0].isFinite }),
              idx.contains(where: { abs(desired[$0]) >= 0.05 }) else { return base }
        let n = idx.count
        let want: [Double] = idx.map { desired[$0] }
        // 符号约束：明显需要提升（> 0.05 dB）的段不得变为衰减，明显需要衰减的段不得变为提升；
        // 中性段（|desired| ≤ 0.05 dB）上下界均为 0：不为抵消邻段而在中性段反向校正。
        let lo: [Double] = idx.map { desired[$0] < -0.05 ? -5.0 : 0.0 }
        let hi: [Double] = idx.map { desired[$0] > 0.05 ? upper[$0] : 0.0 }
        // 预建响应表：table[k][q - qLo[k]][j] = 第 k 个有效段增益为 q/10 dB 时在第 j 个有效段中心的响应（dB）。
        // 叠加响应在 dB 域是各段响应之和；按 0.1 dB 网格直接查表，既精确（含滤波器随增益的非线性）又免去搜索中重复求值。
        let qLo: [Int] = lo.map { Int(($0 * 10).rounded()) }
        let qHi: [Int] = hi.map { Int(($0 * 10).rounded()) }
        var table = [[[Double]]](repeating: [], count: n)
        for k in 0..<n {
            var rows: [[Double]] = []
            for step in qLo[k]...qHi[k] {
                var row = [Double](repeating: 0, count: n)
                for j in 0..<n {
                    row[j] = EQPlan.bellResponseDB(center: bands[idx[k]], gainDB: Double(step) / 10,
                                                   frequency: bands[idx[j]], sampleRate: rate)
                }
                rows.append(row)
            }
            table[k] = rows
        }

        // 确定性坐标下降（至多 8 轮）：其余段固定时，对本段在 0.1 dB 网格 [lo, hi] 内穷举取平方误差最小者；
        // 仅在严格改善时移动，因此目标值单调不增，天然满足 0.1 dB 量化。
        var q: [Int] = idx.indices.map { k in
            min(qHi[k], max(qLo[k], Int((Double(base[idx[k]]) * 10).rounded())))
        }
        var pred = [Double](repeating: 0, count: n)
        for k in 0..<n {
            let row = table[k][q[k] - qLo[k]]
            for j in 0..<n { pred[j] += row[j] }
        }
        for _ in 0..<8 {
            var moved = false
            for k in 0..<n {
                let current = q[k]
                let currentRow = table[k][current - qLo[k]]
                let rest: [Double] = (0..<n).map { pred[$0] - currentRow[$0] }
                func errorSum(_ level: Int) -> Double {
                    let row = table[k][level - qLo[k]]
                    var total = 0.0
                    for j in 0..<n {
                        let e = rest[j] + row[j] - want[j]
                        total += e * e
                    }
                    return total
                }
                var best = current
                var bestCost = errorSum(current)
                for level in qLo[k]...qHi[k] {
                    let c = errorSum(level)
                    if c < bestCost - 1e-12 { bestCost = c; best = level }
                }
                if best != current {
                    q[k] = best
                    let row = table[k][best - qLo[k]]
                    for j in 0..<n { pred[j] = rest[j] + row[j] }
                    moved = true
                }
            }
            if !moved { break }
        }

        var candidate = base
        for (k, band) in idx.enumerated() {
            candidate[band] = Float(q[k]) / 10
        }
        guard candidate != base, candidate.allSatisfy({ $0.isFinite }) else { return base }

        // 用真实 EQPlan 验收：期望误差平方和与相对完整目标的 RMS 均不得劣化，否则退回基准。
        func score(_ gains: [Float]) -> (desired: Double, full: Double) {
            let plan = EQPlan(gains: gains, sampleRate: rate)
            var sumDesired = 0.0, sumFull = 0.0
            for band in idx {
                let response = plan.responseDB(at: bands[band])
                let e1 = response - desired[band]
                let e2 = relative[band] + response - target[band]
                sumDesired += e1 * e1
                sumFull += e2 * e2
            }
            return (sumDesired, (sumFull / Double(n)).squareRoot())
        }
        let before = score(base), after = score(candidate)
        guard after.desired < before.desired - 1e-9, after.full <= before.full + 1e-9 else { return base }
        return candidate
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
            let rebuilt = makeReport(measured: r.relativeDB, poor: poor, profile: profile,
                                     sampleRate: Double(main.rate))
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
        let combined = makeReport(measured: averaged, poor: poor, profile: profile,
                                  nullProtected: nullProtected, sampleRate: Double(main.rate))
        return SpatialReport(report: combined,
                             pointCount: validTakes.count,
                             spreadDB: spreads,
                             nullProtected: nullProtected,
                             profile: profile)
    }

    // MARK: - vDSP FFT & Matched-Filter Sweep Alignment

    private static func alignSweepStart(samples: [Float], refSweep: [Float], fs: Double) -> (Double, Double)? {
        let nSig = samples.count
        let chirpLen = Int((0.18 * fs).rounded())
        let minPow2 = nextPow2(nSig + chirpLen)
        let log2n = vDSP_Length(round(log2(Double(minPow2))))
        let half = minPow2 / 2
        guard let setup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetupD(setup) }

        var sigReal = [Double](repeating: 0, count: half)
        var sigImag = [Double](repeating: 0, count: half)
        for k in 0..<(nSig / 2) {
            sigReal[k] = Double(samples[2 * k])
            sigImag[k] = Double(samples[2 * k + 1])
        }
        if nSig % 2 == 1 { sigReal[nSig / 2] = Double(samples[nSig - 1]) }

        sigReal.withUnsafeMutableBufferPointer { rBuf in
            sigImag.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPDoubleSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
            }
        }

        let wChirp = hann(chirpLen)
        var combined = [Double](repeating: 0, count: nSig)
        let smoothK = max(1, Int((0.004 * fs).rounded()))

        var tplReal = [Double](repeating: 0, count: half)
        var tplImag = [Double](repeating: 0, count: half)
        var prodReal = [Double](repeating: 0, count: half)
        var prodImag = [Double](repeating: 0, count: half)

        for fc in [500.0, 1000.0, 2000.0] {
            let offset = Int((sweepTime(for: fc) * fs).rounded()) - chirpLen / 2
            guard offset >= 0, offset + chirpLen <= refSweep.count else { continue }
            for k in 0..<half { tplReal[k] = 0; tplImag[k] = 0 }
            for k in 0..<chirpLen {
                let v = Double(refSweep[offset + k]) * wChirp[k]
                if k % 2 == 0 { tplReal[k / 2] = v } else { tplImag[k / 2] = v }
            }
            tplReal.withUnsafeMutableBufferPointer { rBuf in
                tplImag.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPDoubleSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                }
            }

            // 频域共轭相乘：Sig * conj(Tpl)
            prodReal[0] = sigReal[0] * tplReal[0]
            prodImag[0] = sigImag[0] * tplImag[0]
            for k in 1..<half {
                let ar = sigReal[k], ai = sigImag[k]
                let br = tplReal[k], bi = tplImag[k]
                prodReal[k] = ar * br + ai * bi
                prodImag[k] = ai * br - ar * bi
            }
            prodReal.withUnsafeMutableBufferPointer { rBuf in
                prodImag.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPDoubleSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Inverse))
                }
            }

            // 取相关幅值并做 4 ms 滑动平均包络，再按已知偏移 offset 对齐回 t0 坐标。
            var prefix = [Double](repeating: 0, count: nSig + 1)
            for k in 0..<nSig {
                let val = (k % 2 == 0) ? prodReal[k / 2] : prodImag[k / 2]
                prefix[k + 1] = prefix[k] + abs(val)
            }
            let validCount = min(nSig - smoothK - offset, nSig)
            guard validCount > 0 else { continue }
            var peak = 0.0
            for j in 0..<validCount {
                let idx = offset + j
                let avg = (prefix[idx + smoothK] - prefix[idx]) / Double(smoothK)
                if avg > peak { peak = avg }
            }
            guard peak > 1e-12 else { continue }
            let invPeak = 1.0 / peak
            for j in 0..<validCount {
                let idx = offset + j
                combined[j] += ((prefix[idx + smoothK] - prefix[idx]) / Double(smoothK)) * invPeak
            }
        }

        let loIdx = Int((0.75 * fs).rounded())
        let hiIdx = min(nSig - Int((toneDuration * fs).rounded()) + Int((0.05 * fs).rounded()),
                        Int((2.6 * fs).rounded()))
        guard hiIdx > loIdx else { return nil }
        var bestIdx = loIdx
        var bestVal = -1.0
        var windowVals: [Double] = []
        windowVals.reserveCapacity((hiIdx - loIdx) / 16 + 1)
        for i in loIdx..<hiIdx {
            let v = combined[i]
            if v > bestVal { bestVal = v; bestIdx = i }
            if (i - loIdx) % 16 == 0 { windowVals.append(v) }
        }
        windowVals.sort()
        let med = windowVals.isEmpty ? 0.0 : windowVals[windowVals.count / 2]
        let ratio = bestVal / max(med, 1e-12)
        return (Double(bestIdx) / fs, ratio)
    }

    private static func bandFFTPower(_ x: [Float], start: Int, nfft: Int, log2n: vDSP_Length,
                                     setup: FFTSetupD, window: [Double], fs: Double, fc: Double) -> Double {
        let half = nfft / 2
        var real = [Double](repeating: 0, count: half)
        var imag = [Double](repeating: 0, count: half)
        let s0 = max(0, start)
        let s1 = min(x.count, start + nfft)
        if s1 > s0 {
            for idx in s0..<s1 {
                let j = idx - start
                let v = Double(x[idx]) * window[j]
                if j % 2 == 0 { real[j / 2] = v } else { imag[j / 2] = v }
            }
        }
        real.withUnsafeMutableBufferPointer { rBuf in
            imag.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPDoubleSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
            }
        }
        let df = fs / Double(nfft)
        let eighthOct = pow(2.0, 0.125)
        let lo = max(1, Int(ceil((fc / eighthOct) / df)))
        let hi = min(half - 1, Int(floor((fc * eighthOct) / df)))
        guard hi >= lo else { return 0 }
        var sum = 0.0
        for k in lo...hi {
            sum += 0.25 * (real[k] * real[k] + imag[k] * imag[k])
        }
        return sum / Double(nfft * nfft)
    }

    private static func nextPow2(_ n: Int) -> Int {
        var p = 1
        while p < n { p <<= 1 }
        return p
    }

    /// 二阶 250 Hz 巴特沃斯高通滤波器（仅用于中段连续性检测，不改变原始测量样本）。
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
}
