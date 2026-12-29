import AVFoundation
import Foundation

/// 内置免版权试音片段，测完即可零门槛做原声 / 校正 A/B 对比。
enum AuditionTrack: String, CaseIterable, Identifiable, Sendable {
    case bass
    case chords
    case pink

    static let sampleRate: Double = 48_000
    static let durationSeconds: Double = 4.0
    static let peakCeiling: Float = 0.28

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bass: "低音贝斯"
        case .chords: "人声和弦"
        case .pink: "粉红噪声"
        }
    }

    var subtitle: String {
        switch self {
        case .bass: "55–180 Hz 贝斯与鼓点 · 听低频收紧与驻波"
        case .chords: "260 Hz–6 kHz 泛音和弦 · 听人声清晰度与明暗"
        case .pink: "30 Hz–16 kHz 宽带粉噪 · 听整体音色平衡"
        }
    }

    /// 确定性合成 4 秒无缝循环单声道参考信号（峰值不超过 0.28 FS）。
    func samples(sampleRate rate: Int = Int(AuditionTrack.sampleRate)) -> [Float] {
        guard rate >= 32_000 else { return [] }
        let n = Int(Double(rate) * Self.durationSeconds)
        let fs = Double(rate)
        var raw = [Double](repeating: 0, count: n)

        switch self {
        case .bass:
            // 四拍低音贝斯走句（A1/C2/E2/G2/A2/C3），直接覆盖 55–160 Hz 常见房间驻波区。
            let notes: [(start: Double, length: Double, hz: Double)] = [
                (0.00, 0.48, 55.0),
                (0.50, 0.48, 65.41),
                (1.00, 0.48, 82.41),
                (1.50, 0.48, 98.00),
                (2.00, 0.48, 110.0),
                (2.50, 0.48, 130.81),
                (3.00, 0.48, 82.41),
                (3.50, 0.48, 65.41),
            ]
            for note in notes {
                let s0 = Int(note.start * fs)
                let len = min(Int(note.length * fs), n - s0)
                guard len > 0 else { continue }
                for k in 0..<len {
                    let t = Double(k) / fs
                    let attack = min(1.0, t / 0.015)
                    let decay = exp(-t * 4.2)
                    let release = min(1.0, Double(len - 1 - k) / (0.025 * fs))
                    let env = attack * decay * release
                    let w = 2.0 * .pi * note.hz * t
                    // 基频 + 适量 2/3 次谐波，确保小尺寸蓝牙音箱也能清晰听到音高与低频衔接。
                    raw[s0 + k] += env * (0.72 * sin(w) + 0.24 * sin(2 * w) + 0.10 * sin(3 * w))
                }
            }
            // 每拍加入柔和底鼓瞬态（115 Hz -> 52 Hz 扫频），便于听出低频拖尾。
            for beat in 0..<4 {
                let s0 = Int(Double(beat) * fs)
                let len = min(Int(0.18 * fs), n - s0)
                guard len > 0 else { continue }
                var phase = 0.0
                for k in 0..<len {
                    let t = Double(k) / fs
                    let f = 52.0 + 63.0 * exp(-t * 28.0)
                    phase += 2.0 * .pi * f / fs
                    let env = min(1.0, t / 0.004) * exp(-t * 18.0)
                    raw[s0 + k] += 0.45 * env * sin(phase)
                }
            }

        case .chords:
            // 两组温暖电钢/吉他分解和弦 + 中高频泛音，覆盖 250 Hz–8 kHz。
            let hits: [(start: Double, length: Double, freqs: [Double])] = [
                (0.00, 1.95, [261.63, 329.63, 392.00, 523.25, 1046.5]),
                (0.50, 1.45, [659.25, 1318.5, 2637.0]),
                (1.00, 0.95, [783.99, 1567.98, 3135.96]),
                (2.00, 1.95, [220.00, 293.66, 349.23, 440.00, 880.0]),
                (2.50, 1.45, [587.33, 1174.66, 2349.32]),
                (3.00, 0.95, [698.46, 1396.91, 4186.01, 6271.93]),
            ]
            for hit in hits {
                let s0 = Int(hit.start * fs)
                let len = min(Int(hit.length * fs), n - s0)
                guard len > 0 else { continue }
                for k in 0..<len {
                    let t = Double(k) / fs
                    let attack = min(1.0, t / 0.012)
                    let decay = exp(-t * 2.1)
                    let release = min(1.0, Double(len - 1 - k) / (0.04 * fs))
                    let env = attack * decay * release
                    var sample = 0.0
                    for (idx, f) in hit.freqs.enumerated() {
                        let weight = 1.0 / (1.0 + 0.35 * Double(idx))
                        let w = 2.0 * .pi * f * t
                        sample += weight * (sin(w) + 0.18 * sin(2 * w))
                    }
                    raw[s0 + k] += env * sample * 0.25
                }
            }

        case .pink:
            // Paul Kellet 7 极点粉红噪声滤波器 + 30 Hz 一阶高通，确定性种子。
            var seed: UInt64 = 0xA07E_0123_4567_89AB
            var b0 = 0.0, b1 = 0.0, b2 = 0.0, b3 = 0.0, b4 = 0.0, b5 = 0.0, b6 = 0.0
            var hpPrevIn = 0.0, hpPrevOut = 0.0
            let rc = 1.0 / (2.0 * .pi * 30.0)
            let dt = 1.0 / fs
            let alpha = rc / (rc + dt)
            for k in 0..<n {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let white = (Double(seed >> 11) / 9007199254740992.0) * 2.0 - 1.0
                b0 = 0.99886 * b0 + white * 0.0555179
                b1 = 0.99332 * b1 + white * 0.0750759
                b2 = 0.96900 * b2 + white * 0.1538520
                b3 = 0.86650 * b3 + white * 0.3104856
                b4 = 0.55000 * b4 + white * 0.5329522
                b5 = -0.7616 * b5 - white * 0.0168980
                let pink = b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362
                b6 = white * 0.115926
                let hp = alpha * (hpPrevOut + pink - hpPrevIn)
                hpPrevIn = pink
                hpPrevOut = hp
                raw[k] = hp
            }
        }

        // 首尾 20 ms 升余弦渐变，确保循环衔接无爆音。
        let ramp = min(Int(0.02 * fs), n / 4)
        for k in 0..<ramp {
            let env = 0.5 - 0.5 * cos(.pi * Double(k) / Double(ramp))
            raw[k] *= env
            raw[n - 1 - k] *= env
        }

        let peak = raw.reduce(0.0) { max($0, abs($1)) }
        let scale = Double(Self.peakCeiling) * 0.96 / max(peak, 1e-9)
        return raw.map { Float($0 * scale) }
    }

    /// 构造立体声 Float32 缓冲（供 AVAudioPlayerNode 直接播放与循环）。
    func makeBuffer(sampleRate rate: Double = AuditionTrack.sampleRate) -> AVAudioPCMBuffer? {
        let mono = samples(sampleRate: Int(rate.rounded()))
        guard !mono.isEmpty,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(mono.count)),
              let left = buffer.floatChannelData?[0],
              let right = buffer.floatChannelData?[1] else { return nil }
        mono.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            left.update(from: base, count: mono.count)
            right.update(from: base, count: mono.count)
        }
        buffer.frameLength = AVAudioFrameCount(mono.count)
        return buffer
    }
}
