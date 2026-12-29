import Foundation

/// 六轮个人音色偏好盲听状态机（全面对标桌面端 experience.Listening 的六轮偏好学习）。
/// 交替进行 3 轮低频倾向（63–250 Hz）与 3 轮高频倾向（4–8 kHz）双盲对照，
/// 仅在同频带内形成一致选择（至少 2 轮同向净胜）时输出保守音色微调。
struct TonePreferenceTest: Equatable, Sendable {
    enum Axis: String, Equatable, Sendable {
        case bass
        case treble

        var title: String {
            switch self {
            case .bass: "低频量感"
            case .treble: "高频明暗"
            }
        }
    }

    struct RoundSpec: Equatable, Sendable {
        let axis: Axis
        let firstIsBoost: Bool // true: 方案 1 为 +step，方案 2 为 -step；false 相反
    }

    struct Result: Equatable, Sendable {
        let bassDeltaDB: Float
        let trebleDeltaDB: Float
        let bandDeltas: [Float]
        let summary: String
    }

    static let totalRounds = 6
    static let auditionStepDB: Float = 1.5
    static let learnedStepDB: Float = 1.2

    let rounds: [RoundSpec]
    private(set) var currentRoundIndex: Int = 0
    private(set) var activeSlot: BlindTest.Slot? = nil
    private(set) var heardSlots: Set<BlindTest.Slot> = []
    /// 每轮方向投票：+1 倾向增强，-1 倾向减弱，0 无区别
    private(set) var scores: [Int] = []

    init(firstIsBoostOrders: [Bool]? = nil) {
        let axes: [Axis] = [.bass, .treble, .bass, .treble, .bass, .treble]
        let orders: [Bool]
        if let provided = firstIsBoostOrders, provided.count == Self.totalRounds {
            orders = provided
        } else {
            var rng = SystemRandomNumberGenerator()
            orders = (0..<Self.totalRounds).map { _ in Bool.random(using: &rng) }
        }
        self.rounds = zip(axes, orders).map { RoundSpec(axis: $0, firstIsBoost: $1) }
    }

    var isFinished: Bool { scores.count >= rounds.count }
    var currentRoundNumber: Int { min(currentRoundIndex + 1, rounds.count) }
    var currentAxis: Axis { rounds.indices.contains(currentRoundIndex) ? rounds[currentRoundIndex].axis : .bass }
    var canVote: Bool { !isFinished && heardSlots.count == BlindTest.Slot.allCases.count }

    /// 计算当前轮指定槽位相对基准 EQ 的临时监听增益偏移（十段，31 Hz / 16 kHz 不提升）。
    func temporaryGains(from baseGains: [Float], slot: BlindTest.Slot) -> [Float] {
        guard !isFinished, rounds.indices.contains(currentRoundIndex) else { return baseGains }
        let spec = rounds[currentRoundIndex]
        let boost = (slot == .first) ? spec.firstIsBoost : !spec.firstIsBoost
        let delta = boost ? Self.auditionStepDB : -Self.auditionStepDB
        return Self.applyAxisDelta(base: baseGains, axis: spec.axis, delta: delta)
    }

    mutating func select(_ slot: BlindTest.Slot) {
        guard !isFinished else { return }
        activeSlot = slot
    }

    mutating func markHeard(_ slot: BlindTest.Slot) {
        guard !isFinished else { return }
        heardSlots.insert(slot)
    }

    @discardableResult
    mutating func submit(choiceSlot: BlindTest.Slot?) -> Bool {
        guard canVote, rounds.indices.contains(currentRoundIndex) else { return false }
        let spec = rounds[currentRoundIndex]
        let score: Int
        if let slot = choiceSlot {
            let pickedBoost = (slot == .first) ? spec.firstIsBoost : !spec.firstIsBoost
            score = pickedBoost ? 1 : -1
        } else {
            score = 0
        }
        scores.append(score)
        currentRoundIndex += 1
        activeSlot = nil
        heardSlots.removeAll()
        return true
    }

    var result: Result? {
        guard isFinished else { return nil }
        var bassNet = 0
        var trebleNet = 0
        for (spec, score) in zip(rounds, scores) {
            if spec.axis == .bass { bassNet += score } else { trebleNet += score }
        }
        // 仅当同一频带净胜 ≥ 2 轮（一致性校验）时才给出偏好偏移。
        let bassDB: Float = bassNet >= 2 ? Self.learnedStepDB : (bassNet <= -2 ? -Self.learnedStepDB : 0)
        let trebleDB: Float = trebleNet >= 2 ? Self.learnedStepDB : (trebleNet <= -2 ? -Self.learnedStepDB : 0)
        var deltas = [Float](repeating: 0, count: SpeakerProbe.bands.count)
        if bassDB != 0 {
            deltas[1] = bassDB           // 63 Hz
            deltas[2] = bassDB           // 125 Hz
            deltas[3] = bassDB * 0.5     // 250 Hz 平滑过渡
        }
        if trebleDB != 0 {
            deltas[7] = trebleDB * 0.75  // 4 kHz
            deltas[8] = trebleDB         // 8 kHz
        }
        let summary: String
        if bassDB == 0 && trebleDB == 0 {
            summary = "六轮测试未形成单向偏好，建议保留当前目标曲线与均衡参数。"
        } else {
            var parts: [String] = []
            if bassDB != 0 { parts.append(String(format: "低频 %+.1f dB", bassDB)) }
            if trebleDB != 0 { parts.append(String(format: "高频 %+.1f dB", trebleDB)) }
            summary = "已识别一致听感偏好：" + parts.joined(separator: " · ") + "，可一键叠加到当前十段 EQ。"
        }
        return Result(bassDeltaDB: bassDB, trebleDeltaDB: trebleDB, bandDeltas: deltas, summary: summary)
    }

    private static func applyAxisDelta(base: [Float], axis: Axis, delta: Float) -> [Float] {
        var out = (0..<SpeakerProbe.bands.count).map { i in
            base.indices.contains(i) && base[i].isFinite ? base[i] : 0
        }
        switch axis {
        case .bass:
            for (idx, weight) in [(1, Float(1.0)), (2, Float(1.0)), (3, Float(0.5))] {
                out[idx] = min(6, max(-6, out[idx] + delta * weight))
            }
        case .treble:
            for (idx, weight) in [(7, Float(0.75)), (8, Float(1.0))] {
                out[idx] = min(6, max(-6, out[idx] + delta * weight))
            }
        }
        return out
    }
}
