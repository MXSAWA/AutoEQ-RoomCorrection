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

    enum LevelState: Equatable, Sendable {
        case ready
        case preparing
        case matched(AuditionLevel)
        case unavailable(AuditionLevel)
        case equalPreampFallback(AuditionLevel)

        var isPreparing: Bool {
            if case .preparing = self { return true }
            return false
        }

        var isUnavailablePendingChoice: Bool {
            if case .unavailable = self { return true }
            return false
        }

        var canAudition: Bool {
            switch self {
            case .ready, .matched, .equalPreampFallback: true
            case .preparing, .unavailable: false
            }
        }

        var matchedLevel: AuditionLevel? {
            if case .matched(let level) = self, level.isAvailable { return level }
            return nil
        }

        var unavailableLevel: AuditionLevel? {
            switch self {
            case .unavailable(let level), .equalPreampFallback(let level): return level
            case .ready, .preparing, .matched: return nil
            }
        }
    }

    static let totalRounds = 3
    static let minimumListenSeconds: Double = 0.6

    let compareMode: EQPlan.AuditionMode
    let roundOrders: [Bool] // true: Slot.first 为校正方案；false: Slot.first 为原声
    private(set) var levelState: LevelState
    private(set) var currentRoundIndex: Int = 0
    private(set) var activeSlot: Slot? = nil
    private(set) var heardSlots: Set<Slot> = []
    private(set) var listenedSeconds: [Slot: Double] = [:]
    private(set) var votes: [Vote] = []

    init(compareMode: EQPlan.AuditionMode = .full,
         roundOrders: [Bool]? = nil,
         levelState: LevelState = .ready) {
        self.compareMode = compareMode == .original ? .full : compareMode
        self.levelState = levelState
        if let provided = roundOrders, provided.count == Self.totalRounds {
            self.roundOrders = provided
        } else {
            var rng = SystemRandomNumberGenerator()
            self.roundOrders = (0..<Self.totalRounds).map { _ in Bool.random(using: &rng) }
        }
    }

    var isFinished: Bool { votes.count >= roundOrders.count }
    var isPreparing: Bool { levelState.isPreparing }
    var isUnavailablePendingChoice: Bool { levelState.isUnavailablePendingChoice }
    var canAudition: Bool { !isFinished && levelState.canAudition }
    var currentRoundNumber: Int { min(currentRoundIndex + 1, roundOrders.count) }
    var canVote: Bool { canAudition && heardSlots.count == Slot.allCases.count }
    var matchedLevel: AuditionLevel? { levelState.matchedLevel }

    var correctedVotes: Int { votes.filter { $0 == .corrected }.count }
    var originalVotes: Int { votes.filter { $0 == .original }.count }
    var tieVotes: Int { votes.filter { $0 == .tie }.count }

    func extraGainDB(for mode: EQPlan.AuditionMode) -> Float {
        guard let level = matchedLevel, level.compareMode == compareMode else { return 0 }
        let extra = level.extraGainDB(for: mode)
        return (extra.isFinite && extra < 0) ? extra : 0
    }

    var resultLevelSummary: String? {
        guard isFinished else { return nil }
        switch levelState {
        case .matched(let level):
            return "\(level.statusSummary)。实际听感音量仍可能有差异。"
        case .equalPreampFallback:
            return "本次未启用音量估计，按原有等前级余量完成对比。"
        case .ready, .preparing, .unavailable:
            return nil
        }
    }

    mutating func applyLevelResult(_ level: AuditionLevel) {
        guard !isFinished, levelState.isPreparing else { return }
        if level.isAvailable && level.compareMode == compareMode {
            levelState = .matched(level)
        } else {
            levelState = .unavailable(level)
        }
    }

    mutating func useEqualPreampFallback() {
        guard !isFinished, case .unavailable(let level) = levelState else { return }
        levelState = .equalPreampFallback(level)
    }

    func auditionMode(for slot: Slot) -> EQPlan.AuditionMode {
        guard !isFinished, roundOrders.indices.contains(currentRoundIndex) else { return .original }
        let firstIsCorrected = roundOrders[currentRoundIndex]
        let isCorrected = (slot == .first) ? firstIsCorrected : !firstIsCorrected
        return isCorrected ? compareMode : .original
    }

    mutating func select(_ slot: Slot) -> EQPlan.AuditionMode {
        guard canAudition else { return .original }
        activeSlot = slot
        if !heardSlots.contains(slot) {
            listenedSeconds[slot] = 0
        }
        return auditionMode(for: slot)
    }

    mutating func recordListenProgress(for slot: Slot, elapsedSeconds: Double) {
        guard canAudition, activeSlot == slot, elapsedSeconds.isFinite, elapsedSeconds >= 0 else { return }
        let updated = max(listenedSeconds[slot] ?? 0, elapsedSeconds)
        listenedSeconds[slot] = updated
        if updated >= Self.minimumListenSeconds {
            heardSlots.insert(slot)
        }
    }

    mutating func markHeard(_ slot: Slot) {
        guard canAudition else { return }
        listenedSeconds[slot] = max(listenedSeconds[slot] ?? 0, Self.minimumListenSeconds)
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
        listenedSeconds.removeAll()
        return true
    }

    var resultHeadline: String {
        let modeName = compareMode == .bassOnly ? "仅低频校正" : "完整方案"
        return "\(modeName) \(correctedVotes) 次 · 原声 \(originalVotes) 次 · 无明显差异 \(tieVotes) 次"
    }

    var conclusion: String {
        guard isFinished else { return "每轮须听满两个方案（各至少 0.6 秒）后再进行选择。" }
        if correctedVotes >= 2 && correctedVotes > originalVotes {
            return "盲听结果倾向校正方案（\(correctedVotes) / \(roundOrders.count) 轮），结果仅代表你在这段音频上的偏好。"
        }
        if originalVotes >= 2 && originalVotes > correctedVotes {
            return "盲听结果倾向原声（\(originalVotes) / \(roundOrders.count) 轮），建议降低校正强度或切换「仅低频」模式复听。"
        }
        return "三轮选择未形成一致偏向，可换一段熟悉的音乐复听。"
    }
}
