import AVFoundation

/// The same filter and trim settings are used for playback and verification.
struct EQPlan {
    static let centers = SpeakerProbe.bands.map(Float.init)
    let gains: [Float]
    let active: [Bool]
    let preampDB: Float

    init(gains input: [Float], sampleRate: Double) {
        let rate = sampleRate.isFinite && sampleRate >= 32_000 ? sampleRate : 48_000
        let enabled = Self.centers.map { Double($0) < rate * 0.49 }
        let settings: [Float] = Self.centers.indices.map { i in
            guard input.indices.contains(i), input[i].isFinite else { return 0 }
            return min(6, max(-6, input[i]))
        }
        active = enabled
        gains = settings
        // Estimate overlap conservatively: ignore cuts, include every center
        // and use an RBJ one-octave bell at 48 samples per octave. Apple does
        // not specify the internal biquads. Keep an extra 1.5 dB of margin.
        var boosts: [(center: Double, up: Double, down: Double)] = []
        for i in settings.indices where enabled[i] && settings[i] > 0 {
            let w = 2 * Double.pi * Double(Self.centers[i]) / rate
            let a = pow(10.0, Double(settings[i]) / 40)
            let alpha = sin(w) * sinh(log(2.0) * 0.5 * w / sin(w))
            boosts.append((cos(w), alpha * a, alpha / a))
        }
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

    func apply(to eq: AVAudioUnitEQ, enabled: Bool) {
        precondition(eq.bands.count == Self.centers.count)
        // Preserve the same trim during bypass to avoid a sudden level jump.
        // Apply extra attenuation before a boost and release it after a cut.
        // Avoid touching unrelated filters while the user drags one slider.
        if preampDB < eq.globalGain { eq.globalGain = preampDB }
        for i in Self.centers.indices {
            let band = eq.bands[i]
            guard active[i] else {
                if !band.bypass { band.bypass = true }
                continue
            }
            if band.filterType != .parametric { band.filterType = .parametric }
            if band.frequency != Self.centers[i] { band.frequency = Self.centers[i] }
            if band.bandwidth != 1 { band.bandwidth = 1 }
            if band.gain != gains[i] { band.gain = gains[i] }
            if band.bypass == enabled { band.bypass = !enabled }
        }
        if eq.globalGain != preampDB { eq.globalGain = preampDB }
    }
}
