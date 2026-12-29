import Foundation

/// 三轮随机盲听状态机（对标桌面端偏好盲听：每轮隐藏映射、须两段均听满后再解锁投票）。
struct BlindTest: Equatable, Sendable {
    enum Slot: Int, CaseIterable, Hashable, Sendable {
        case first = 0
        case second = 1

        var label: String {
            switch self {
            case .first: "方案 1"
            case .second: "方案 2"
            }
        }
    }

    enum Vote: Equatable, Sendable {
        case corrected
        case original
        case tie
    }

    static let totalRounds = 3
    static let minimumListenSeconds: Double = 0.6

    let compareMode: EQPlan.AuditionMode
    let roundOrders: [Bool] // true: Slot.first 为校正方案；false: Slot.first 为原声
    private(set) var currentRoundIndex: Int = 0
    private(set) var activeSlot: Slot? = nil
    private(set) var heardSlots: Set<Slot> = []
    private(set) var votes: [Vote] = []

    init(compareMode: EQPlan.AuditionMode = .full, roundOrders: [Bool]? = nil) {
        self.compareMode = compareMode == .original ? .full : compareMode
        if let provided = roundOrders, provided.count == Self.totalRounds {
            self.roundOrders = provided
        } else {
            var rng = SystemRandomNumberGenerator()
            self.roundOrders = (0..<Self.totalRounds).map { _ in Bool.random(using: &rng) }
        }
    }

    var isFinished: Bool { votes.count >= roundOrders.count }
    var currentRoundNumber: Int { min(currentRoundIndex + 1, roundOrders.count) }
    var canVote: Bool { !isFinished && heardSlots.count == Slot.allCases.count }

    var correctedVotes: Int { votes.filter { $0 == .corrected }.count }
    var originalVotes: Int { votes.filter { $0 == .original }.count }
    var tieVotes: Int { votes.filter { $0 == .tie }.count }

    func auditionMode(for slot: Slot) -> EQPlan.AuditionMode {
        guard !isFinished, roundOrders.indices.contains(currentRoundIndex) else { return .original }
        let firstIsCorrected = roundOrders[currentRoundIndex]
        let isCorrected = (slot == .first) ? firstIsCorrected : !firstIsCorrected
        return isCorrected ? compareMode : .original
    }

    mutating func select(_ slot: Slot) -> EQPlan.AuditionMode {
        guard !isFinished else { return .original }
        activeSlot = slot
        return auditionMode(for: slot)
    }

    mutating func markHeard(_ slot: Slot) {
        guard !isFinished else { return }
        heardSlots.insert(slot)
    }

    @discardableResult
    mutating func submit(choiceSlot: Slot?) -> Bool {
        guard canVote, roundOrders.indices.contains(currentRoundIndex) else { return false }
        let vote: Vote
        if let slot = choiceSlot {
            let firstIsCorrected = roundOrders[currentRoundIndex]
            let pickedCorrected = (slot == .first) ? firstIsCorrected : !firstIsCorrected
            vote = pickedCorrected ? .corrected : .original
        } else {
            vote = .tie
        }
        votes.append(vote)
        currentRoundIndex += 1
        activeSlot = nil
        heardSlots.removeAll()
        return true
    }

    var resultHeadline: String {
        let modeName = compareMode == .bassOnly ? "仅低频校正" : "完整方案"
        return "\(modeName) \(correctedVotes) 次 · 原声 \(originalVotes) 次 · 无明显差异 \(tieVotes) 次"
    }

    var conclusion: String {
        guard isFinished else { return "每轮须听满两个方案（各至少 0.6 秒）后再进行选择。" }
        if correctedVotes >= 2 && correctedVotes > originalVotes {
            return "盲听结果倾向校正方案（\(correctedVotes) / \(roundOrders.count) 轮），当前设定在所选素材下听感更均衡。"
        }
        if originalVotes >= 2 && originalVotes > correctedVotes {
            return "盲听结果倾向原声（\(originalVotes) / \(roundOrders.count) 轮），建议降低校正强度或切换「仅低频」模式复听。"
        }
        return "三轮选择未形成一致偏向，仅代表本段参考素材结果；可更换熟悉曲目复核。"
    }
}
