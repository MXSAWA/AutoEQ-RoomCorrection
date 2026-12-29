import Foundation

/// 室内稳态目标曲线与校正强度设定（与桌面端 dsp.target_curve_db 保持同一数学定义）。
struct TargetProfile: Equatable, Hashable, Codable, Sendable {
    enum Slope: String, CaseIterable, Identifiable, Codable, Sendable {
        case flat
        case standard
        case warm

        var id: String { rawValue }

        var dbPerOctave: Double {
            switch self {
            case .flat: -0.3
            case .standard: -0.8
            case .warm: -1.2
            }
        }

        var shortLabel: String {
            switch self {
            case .flat: "−0.3 平直"
            case .standard: "−0.8 标准"
            case .warm: "−1.2 下倾"
            }
        }

        var detailLabel: String {
            switch self {
            case .flat: "−0.3 dB/oct · 近场监听"
            case .standard: "−0.8 dB/oct · 标准室内"
            case .warm: "−1.2 dB/oct · 反射环境"
            }
        }
    }

    enum BassShelf: String, CaseIterable, Identifiable, Codable, Sendable {
        case none
        case mild
        case full

        var id: String { rawValue }

        var db: Double {
            switch self {
            case .none: 0.0
            case .mild: 1.5
            case .full: 3.0
            }
        }

        var shortLabel: String {
            switch self {
            case .none: "0 dB"
            case .mild: "+1.5 dB"
            case .full: "+3.0 dB"
            }
        }
    }

    enum Strength: String, CaseIterable, Identifiable, Codable, Sendable {
        case conservative
        case standard
        case firm

        var id: String { rawValue }

        var factor: Double {
            switch self {
            case .conservative: 0.50
            case .standard: 0.70
            case .firm: 0.90
            }
        }

        var shortLabel: String {
            switch self {
            case .conservative: "50% 保守"
            case .standard: "70% 标准"
            case .firm: "90% 充分"
            }
        }
    }

    static let `default` = TargetProfile(slope: .standard, bassShelf: .none, strength: .standard)

    var slope: Slope
    var bassShelf: BassShelf
    var strength: Strength

    init(slope: Slope = .standard, bassShelf: BassShelf = .none, strength: Strength = .standard) {
        self.slope = slope
        self.bassShelf = bassShelf
        self.strength = strength
    }

    /// 以 1 kHz 为 0 dB 锚点计算各频段目标值（dB）。
    /// 当 slope == .standard 且 bassShelf == .none 时，与默认 −0.8 dB/oct 曲线逐项一致。
    func targetDB(for bands: [Double]) -> [Double] {
        let bassFc = 150.0
        let refFreq = 1000.0
        let refShelf = 1.0 / (1.0 + pow(refFreq / bassFc, 2))
        return bands.map { hz in
            let tilt = min(3.0, max(-3.0, slope.dbPerOctave * log2(hz / refFreq)))
            guard bassShelf.db != 0 else { return tilt }
            let shelf = 1.0 / (1.0 + pow(hz / bassFc, 2))
            let boost = bassShelf.db * (shelf - refShelf)
            return min(4.5, max(-3.0, tilt + boost))
        }
    }

    var summaryLabel: String {
        let base = String(format: "%.1f dB/oct · %d%%", slope.dbPerOctave, Int((strength.factor * 100).rounded()))
        if bassShelf == .none { return base }
        return "\(base) · 低架 \(bassShelf.shortLabel)"
    }
}
