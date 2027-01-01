import Combine
import Foundation
#if canImport(Darwin)
import Darwin
#endif

enum MeasurementHistoryError: LocalizedError, Equatable, Sendable {
    case blindSessionActive
    case noMeasurement
    case invalidName
    case invalidMeasurement(String)

    var errorDescription: String? {
        switch self {
        case .blindSessionActive:
            return "盲听或音色偏好测试进行中，暂不可保存测量历史。"
        case .noMeasurement:
            return "尚未完成有效测量，无法保存历史记录。"
        case .invalidName:
            return "名称长度不能超过 40 个字符，且不能包含控制字符或换行。"
        case .invalidMeasurement(let reason):
            return reason
        }
    }
}

/// 用户显式保存的只读测量历史快照，冻结保存当时的测点、目标、十段方案与可选主听位复测。
/// 不包含设备 UID、设备名称、配对信息、URL、文件路径或原始音频。
struct MeasurementRecord: Codable, Identifiable, Equatable, Sendable {
    enum Position: String, Codable, CaseIterable, Equatable, Sendable {
        case main
        case left
        case right

        var title: String {
            switch self {
            case .main: return "主听音位"
            case .left: return "左补测"
            case .right: return "右补测"
            }
        }
    }

    struct Point: Codable, Identifiable, Equatable, Sendable {
        let position: Position
        let relativeDB: [Double]
        let trusted: [Bool]

        var id: Position { position }
    }

    struct VerificationPoint: Codable, Equatable, Sendable {
        let relativeDB: [Double]
        let trusted: [Bool]
    }

    struct RepeatPoint: Codable, Equatable, Sendable {
        let relativeDB: [Double]
        let trusted: [Bool]
    }

    static let bandCount = SpeakerProbe.bands.count
    static let maxNameLength = 40
    static let maxPointCount = 3
    static let supportedRates: Set<Int> = [44_100, 48_000]
    static let volumeTolerance: Float = 0.01
    static let minSharedVerificationBands = 6
    static let gainRange: ClosedRange<Float> = -6...6
    static let preampRange: ClosedRange<Float> = -60...0
    static let volumeRange: ClosedRange<Float> = 0...1
    static let relativeDBRange: ClosedRange<Double> = -200...200
    static let targetDBRange: ClosedRange<Double> = -30...30
    static let predictedDBRange: ClosedRange<Double> = -250...250
    static let spreadDBRange: ClosedRange<Double> = 0...400

    let id: UUID
    let savedAt: Date
    let name: String?
    let targetProfile: TargetProfile
    let sampleRate: Int
    let systemVolume: Float
    let points: [Point]
    let relativeDB: [Double]
    let targetDB: [Double]
    let trusted: [Bool]
    let suggestedGains: [Float]
    let spreadDB: [Double]
    let nullProtected: [Bool]
    let gains: [Float]
    let predictedRelativeDB: [Double]
    let preampDB: Float
    let repeatPoint: RepeatPoint?
    let verificationPoint: VerificationPoint?

    private enum CodingKeys: String, CodingKey {
        case id
        case savedAt
        case name
        case targetProfile
        case sampleRate
        case systemVolume
        case points
        case relativeDB
        case targetDB
        case trusted
        case suggestedGains
        case spreadDB
        case nullProtected
        case gains
        case predictedRelativeDB
        case preampDB
        case repeatPoint
        case verificationPoint
    }

    private init(
        id: UUID,
        savedAt: Date,
        name: String?,
        targetProfile: TargetProfile,
        sampleRate: Int,
        systemVolume: Float,
        points: [Point],
        relativeDB: [Double],
        targetDB: [Double],
        trusted: [Bool],
        suggestedGains: [Float],
        spreadDB: [Double],
        nullProtected: [Bool],
        gains: [Float],
        predictedRelativeDB: [Double],
        preampDB: Float,
        repeatPoint: RepeatPoint?,
        verificationPoint: VerificationPoint?
    ) {
        self.id = id
        self.savedAt = savedAt
        self.name = name
        self.targetProfile = targetProfile
        self.sampleRate = sampleRate
        self.systemVolume = systemVolume
        self.points = points
        self.relativeDB = relativeDB
        self.targetDB = targetDB
        self.trusted = trusted
        self.suggestedGains = suggestedGains
        self.spreadDB = spreadDB
        self.nullProtected = nullProtected
        self.gains = gains
        self.predictedRelativeDB = predictedRelativeDB
        self.preampDB = preampDB
        self.repeatPoint = repeatPoint
        self.verificationPoint = verificationPoint
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        savedAt = try c.decode(Date.self, forKey: .savedAt)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        targetProfile = try c.decode(TargetProfile.self, forKey: .targetProfile)
        sampleRate = try c.decode(Int.self, forKey: .sampleRate)
        systemVolume = try c.decode(Float.self, forKey: .systemVolume)
        points = try c.decode([Point].self, forKey: .points)
        relativeDB = try c.decode([Double].self, forKey: .relativeDB)
        targetDB = try c.decode([Double].self, forKey: .targetDB)
        trusted = try c.decode([Bool].self, forKey: .trusted)
        suggestedGains = try c.decode([Float].self, forKey: .suggestedGains)
        spreadDB = try c.decode([Double].self, forKey: .spreadDB)
        nullProtected = try c.decode([Bool].self, forKey: .nullProtected)
        gains = try c.decode([Float].self, forKey: .gains)
        predictedRelativeDB = try c.decode([Double].self, forKey: .predictedRelativeDB)
        preampDB = try c.decode(Float.self, forKey: .preampDB)
        repeatPoint = try c.decodeIfPresent(RepeatPoint.self, forKey: .repeatPoint)
        verificationPoint = try c.decodeIfPresent(VerificationPoint.self, forKey: .verificationPoint)
        try validate()
    }

    static func defaultDisplayName(for date: Date) -> String {
        date.formatted(date: .numeric, time: .shortened)
    }

    static func normalizeName(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        if raw.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
                || CharacterSet.newlines.contains($0)
                || CharacterSet.illegalCharacters.contains($0)
        }) {
            throw MeasurementHistoryError.invalidName
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count <= maxNameLength else {
            throw MeasurementHistoryError.invalidName
        }
        return trimmed
    }

    var displayName: String {
        name ?? Self.defaultDisplayName(for: savedAt)
    }

    var pointCount: Int {
        points.count
    }

    var report: SpeakerProbe.Report {
        SpeakerProbe.Report(
            relativeDB: relativeDB,
            targetDB: targetDB,
            trusted: trusted,
            gains: suggestedGains
        )
    }

    var spatialReport: SpeakerProbe.SpatialReport {
        SpeakerProbe.SpatialReport(
            report: report,
            pointCount: points.count,
            spreadDB: spreadDB,
            nullProtected: nullProtected,
            profile: targetProfile
        )
    }

    private var mainTake: SpeakerTake? {
        guard let main = points.first else { return nil }
        let zeroGains = Array(repeating: Float(0), count: Self.bandCount)
        let refReport = SpeakerProbe.Report(
            relativeDB: main.relativeDB,
            targetDB: targetDB,
            trusted: main.trusted,
            gains: zeroGains
        )
        return SpeakerTake(report: refReport, systemVolume: systemVolume, rate: sampleRate)
    }

    private var repeatedTake: SpeakerTake? {
        guard let rep = repeatPoint else { return nil }
        let zeroGains = Array(repeating: Float(0), count: Self.bandCount)
        let repReport = SpeakerProbe.Report(
            relativeDB: rep.relativeDB,
            targetDB: targetDB,
            trusted: rep.trusted,
            gains: zeroGains
        )
        return SpeakerTake(report: repReport, systemVolume: systemVolume, rate: sampleRate)
    }

    /// 按原始主听位（points[0]）与保存的原声再测重建同位重复波动，不依赖当前播放器。
    var repeatability: SpeakerTake.Repeatability? {
        guard let main = mainTake, let repeated = repeatedTake else { return nil }
        return SpeakerTake.Repeatability(reference: main, repeated: repeated)
    }

    /// 按原始主听位（points[0]）、保存的复测曲线与可选原声再测重建共同可信频段复测指标。
    var verification: Verification? {
        guard let main = mainTake, let verified = verificationPoint else { return nil }
        let zeroGains = Array(repeating: Float(0), count: Self.bandCount)
        let measReport = SpeakerProbe.Report(
            relativeDB: verified.relativeDB,
            targetDB: targetDB,
            trusted: verified.trusted,
            gains: zeroGains
        )
        let measTake = SpeakerTake(report: measReport, systemVolume: systemVolume, rate: sampleRate)
        return Verification(
            reference: main,
            measured: measTake,
            targetDB: targetDB,
            repeated: repeatedTake
        )
    }

    var acousticSummary: AcousticSummary {
        AcousticSummary(
            report: report,
            verification: verification,
            predictedDB: predictedRelativeDB,
            spatial: spatialReport,
            repeatability: repeatability
        )
    }

    /// 复用 AutoEQ.mobile.snapshot.1 协议生成匿名对比快照（不含名称、日期、UUID 或设备信息）。
    func makeSnapshotExport() -> MeasurementSnapshotExport? {
        MeasurementSnapshotExport.make(
            report: report,
            gains: gains,
            preampDB: preampDB,
            profile: targetProfile,
            pointCount: points.count,
            predictedDB: predictedRelativeDB,
            verification: verification
        )
    }

    func exportSnapshotJSON() -> String? {
        makeSnapshotExport()?.jsonText
    }

    /// 从 LocalPlayer 当前状态显式捕获只读快照；不修改 player，拒绝盲听态、无测点与任何损坏/不一致数据。
    @MainActor
    static func capture(
        player: LocalPlayer,
        name: String? = nil,
        savedAt: Date = Date(),
        id: UUID = UUID()
    ) throws -> MeasurementRecord {
        guard !player.isBlindSessionActive else {
            throw MeasurementHistoryError.blindSessionActive
        }
        return try make(
            takes: player.takes,
            spatial: player.spatial,
            report: player.report,
            targetProfile: player.targetProfile,
            gains: player.gains,
            verification: player.verification,
            repeatMeasurement: player.repeatMeasurement,
            name: name,
            savedAt: savedAt,
            id: id
        )
    }

    /// 校验并构造不可变快照，确保所有数组长度与数值边界在进入 EQPlan / Verification 前完成检查。
    static func make(
        takes: [SpeakerTake],
        spatial: SpeakerProbe.SpatialReport?,
        report: SpeakerProbe.Report?,
        targetProfile: TargetProfile,
        gains: [Float],
        verification: Verification?,
        repeatMeasurement: SpeakerTake? = nil,
        name: String? = nil,
        savedAt: Date = Date(),
        id: UUID = UUID()
    ) throws -> MeasurementRecord {
        let normalizedName = try normalizeName(name)
        guard savedAt.timeIntervalSinceReferenceDate.isFinite else {
            throw MeasurementHistoryError.invalidMeasurement("保存时间无效。")
        }
        let normalizedSavedAt = Date(timeIntervalSince1970: floor(savedAt.timeIntervalSince1970))
        guard !takes.isEmpty else {
            throw MeasurementHistoryError.noMeasurement
        }
        guard takes.count <= maxPointCount else {
            throw MeasurementHistoryError.invalidMeasurement("测点数量超出 1 到 3 点范围。")
        }
        guard let activeReport = report else {
            throw MeasurementHistoryError.noMeasurement
        }

        let mainTake = takes[0]
        try validateTake(mainTake)
        for take in takes.dropFirst() {
            try validateTake(take)
            guard take.rate == mainTake.rate else {
                throw MeasurementHistoryError.invalidMeasurement("多点测量的采样率不一致。")
            }
            guard abs(take.systemVolume - mainTake.systemVolume) < volumeTolerance else {
                throw MeasurementHistoryError.invalidMeasurement("多点测量的系统音量差异超出允许范围。")
            }
        }

        try validateReport(activeReport)
        let expectedTarget = targetProfile.targetDB(for: SpeakerProbe.bands)
        guard arraysClose(activeReport.targetDB, expectedTarget, tolerance: 1e-6) else {
            throw MeasurementHistoryError.invalidMeasurement("报告目标曲线与当前目标配置不一致。")
        }

        let frozenSpread: [Double]
        let frozenNullProtected: [Bool]
        if let spatial {
            guard spatial.pointCount == takes.count,
                  spatial.profile == targetProfile,
                  spatial.report == activeReport else {
                throw MeasurementHistoryError.invalidMeasurement("空间合成报告与测点或目标配置不一致。")
            }
            try validateDoubleArray(spatial.spreadDB, range: spreadDBRange, label: "空间跨度")
            guard spatial.nullProtected.count == bandCount else {
                throw MeasurementHistoryError.invalidMeasurement("局部抵消保护掩码长度无效。")
            }
            frozenSpread = spatial.spreadDB
            frozenNullProtected = spatial.nullProtected
        } else {
            guard takes.count == 1, activeReport == mainTake.report else {
                throw MeasurementHistoryError.invalidMeasurement("多点测量缺少完整的空间合成报告。")
            }
            frozenSpread = Array(repeating: 0, count: bandCount)
            frozenNullProtected = Array(repeating: false, count: bandCount)
        }

        try validateGains(gains, label: "当前十段增益")
        let cleanGains = gains.map { $0 == 0 ? 0 : $0 }
        let cleanSuggestedGains = activeReport.gains.map { $0 == 0 ? 0 : $0 }

        var repPoint: RepeatPoint?
        if let repeatMeasurement {
            try validateTake(repeatMeasurement)
            guard repeatMeasurement.rate == mainTake.rate else {
                throw MeasurementHistoryError.invalidMeasurement("原声再测采样率与主听位不一致。")
            }
            guard abs(repeatMeasurement.systemVolume - mainTake.systemVolume) < volumeTolerance else {
                throw MeasurementHistoryError.invalidMeasurement("原声再测系统音量与主听位差异过大。")
            }
            let sharedRepeat = (0..<bandCount).filter {
                mainTake.report.trusted[$0] && repeatMeasurement.report.trusted[$0]
            }
            guard sharedRepeat.count >= minSharedVerificationBands,
                  SpeakerTake.Repeatability(reference: mainTake, repeated: repeatMeasurement) != nil else {
                throw MeasurementHistoryError.invalidMeasurement("原声再测与主听位共同可信频段不足 6 段或波动指标无效。")
            }
            repPoint = RepeatPoint(
                relativeDB: repeatMeasurement.report.relativeDB,
                trusted: repeatMeasurement.report.trusted
            )
        }

        var verPoint: VerificationPoint?
        if let verification {
            try validateTake(verification.reference)
            try validateTake(verification.measured)
            guard verification.reference.rate == mainTake.rate,
                  verification.measured.rate == mainTake.rate else {
                throw MeasurementHistoryError.invalidMeasurement("复测采样率与主听位不一致。")
            }
            guard abs(verification.reference.systemVolume - mainTake.systemVolume) < volumeTolerance,
                  abs(verification.measured.systemVolume - mainTake.systemVolume) < volumeTolerance else {
                throw MeasurementHistoryError.invalidMeasurement("复测系统音量与主听位差异过大。")
            }
            guard verification.reference.report.relativeDB == mainTake.report.relativeDB,
                  verification.reference.report.trusted == mainTake.report.trusted else {
                throw MeasurementHistoryError.invalidMeasurement("复测基准与主听位测量不一致。")
            }
            try validateDoubleArray(verification.targetDB, range: targetDBRange, label: "复测目标")
            guard arraysClose(verification.targetDB, activeReport.targetDB, tolerance: 1e-6) else {
                throw MeasurementHistoryError.invalidMeasurement("复测目标曲线与当前报告不一致。")
            }
            let expectedIncluded = (0..<bandCount).filter {
                mainTake.report.trusted[$0] && verification.measured.report.trusted[$0]
            }
            guard expectedIncluded.count >= minSharedVerificationBands,
                  verification.included == expectedIncluded,
                  verification.beforeDB.isFinite,
                  verification.afterDB.isFinite,
                  verification.beforeRMS.isFinite,
                  verification.afterRMS.isFinite else {
                throw MeasurementHistoryError.invalidMeasurement("复测共同可信频段或误差指标无效。")
            }
            if let verRep = verification.repeatability {
                guard let repeatMeasurement else {
                    throw MeasurementHistoryError.invalidMeasurement("复测包含原声对照，但缺少主听位原声再测数据。")
                }
                try validateTake(verRep.repeated)
                guard verRep.repeated.rate == mainTake.rate,
                      abs(verRep.repeated.systemVolume - mainTake.systemVolume) < volumeTolerance,
                      verRep.repeated.report.relativeDB == repeatMeasurement.report.relativeDB,
                      verRep.repeated.report.trusted == repeatMeasurement.report.trusted else {
                    throw MeasurementHistoryError.invalidMeasurement("复测原声对照与主听位原声再测不一致。")
                }
                let expectedTriple = expectedIncluded.filter { repeatMeasurement.report.trusted[$0] }
                guard verRep.included == expectedTriple else {
                    throw MeasurementHistoryError.invalidMeasurement("复测三者共同可信频段不一致。")
                }
            }
            verPoint = VerificationPoint(
                relativeDB: verification.measured.report.relativeDB,
                trusted: verification.measured.report.trusted
            )
        }

        // 所有输入均已通过严格校验，基于实际测量采样率计算完整模式前级与预估曲线。
        let fullPlan = EQPlan(gains: cleanGains, sampleRate: Double(mainTake.rate))
        let rawPreamp = fullPlan.preampDB
        let fullPreamp: Float = rawPreamp == 0 ? 0 : rawPreamp
        let fullPredicted = fullPlan.predictedRelativeDB(from: activeReport, mode: .full)

        let orderedPositions: [Position] = [.main, .left, .right]
        let points = takes.enumerated().map { index, take in
            Point(
                position: orderedPositions[index],
                relativeDB: take.report.relativeDB,
                trusted: take.report.trusted
            )
        }

        let record = MeasurementRecord(
            id: id,
            savedAt: normalizedSavedAt,
            name: normalizedName,
            targetProfile: targetProfile,
            sampleRate: mainTake.rate,
            systemVolume: mainTake.systemVolume,
            points: points,
            relativeDB: activeReport.relativeDB,
            targetDB: activeReport.targetDB,
            trusted: activeReport.trusted,
            suggestedGains: cleanSuggestedGains,
            spreadDB: frozenSpread,
            nullProtected: frozenNullProtected,
            gains: cleanGains,
            predictedRelativeDB: fullPredicted,
            preampDB: fullPreamp,
            repeatPoint: repPoint,
            verificationPoint: verPoint
        )
        try record.validate()
        return record
    }

    func validate() throws {
        guard savedAt.timeIntervalSinceReferenceDate.isFinite else {
            throw MeasurementHistoryError.invalidMeasurement("保存时间无效。")
        }
        if let name {
            guard name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty,
                  name.count <= Self.maxNameLength,
                  !name.unicodeScalars.contains(where: {
                      CharacterSet.controlCharacters.contains($0)
                          || CharacterSet.newlines.contains($0)
                          || CharacterSet.illegalCharacters.contains($0)
                  }) else {
                throw MeasurementHistoryError.invalidName
            }
        }
        guard Self.supportedRates.contains(sampleRate) else {
            throw MeasurementHistoryError.invalidMeasurement("采样率仅支持 44100 Hz 或 48000 Hz。")
        }
        guard systemVolume.isFinite && Self.volumeRange.contains(systemVolume) else {
            throw MeasurementHistoryError.invalidMeasurement("系统音量超出有效范围。")
        }
        guard (1...Self.maxPointCount).contains(points.count) else {
            throw MeasurementHistoryError.invalidMeasurement("测点数量必须为 1 到 3 个。")
        }
        let expectedPositions = Array(Position.allCases.prefix(points.count))
        guard points.map(\.position) == expectedPositions else {
            throw MeasurementHistoryError.invalidMeasurement("测点顺序必须为主位、左补测、右补测。")
        }
        for point in points {
            try Self.validateDoubleArray(point.relativeDB, range: Self.relativeDBRange, label: "测点频响")
            guard point.trusted.count == Self.bandCount, point.trusted.contains(true) else {
                throw MeasurementHistoryError.invalidMeasurement("测点可信掩码无效。")
            }
        }
        try Self.validateDoubleArray(relativeDB, range: Self.relativeDBRange, label: "合成频响")
        try Self.validateDoubleArray(targetDB, range: Self.targetDBRange, label: "目标曲线")
        guard trusted.count == Self.bandCount, trusted.contains(true) else {
            throw MeasurementHistoryError.invalidMeasurement("合成报告可信掩码无效。")
        }
        try Self.validateGains(suggestedGains, label: "建议增益")
        try Self.validateDoubleArray(spreadDB, range: Self.spreadDBRange, label: "空间跨度")
        guard nullProtected.count == Self.bandCount else {
            throw MeasurementHistoryError.invalidMeasurement("抵消保护掩码长度无效。")
        }
        try Self.validateGains(gains, label: "方案增益")
        try Self.validateDoubleArray(predictedRelativeDB, range: Self.predictedDBRange, label: "预估频响")
        guard preampDB.isFinite && Self.preampRange.contains(preampDB) else {
            throw MeasurementHistoryError.invalidMeasurement("前级衰减数值无效。")
        }
        if let rep = repeatPoint {
            try Self.validateDoubleArray(rep.relativeDB, range: Self.relativeDBRange, label: "原声再测频响")
            guard rep.trusted.count == Self.bandCount else {
                throw MeasurementHistoryError.invalidMeasurement("原声再测可信掩码长度无效。")
            }
            let mainTrusted = points[0].trusted
            let sharedCount = (0..<Self.bandCount).filter { mainTrusted[$0] && rep.trusted[$0] }.count
            guard sharedCount >= Self.minSharedVerificationBands else {
                throw MeasurementHistoryError.invalidMeasurement("原声再测与主听位共同可信频段不足 6 段。")
            }
            guard let rebuiltRep = repeatability, rebuiltRep.rmsDB.isFinite else {
                throw MeasurementHistoryError.invalidMeasurement("原声再测波动指标无法重建。")
            }
        }
        if let ver = verificationPoint {
            try Self.validateDoubleArray(ver.relativeDB, range: Self.relativeDBRange, label: "复测频响")
            guard ver.trusted.count == Self.bandCount else {
                throw MeasurementHistoryError.invalidMeasurement("复测可信掩码长度无效。")
            }
            let mainTrusted = points[0].trusted
            let sharedCount = (0..<Self.bandCount).filter { mainTrusted[$0] && ver.trusted[$0] }.count
            guard sharedCount >= Self.minSharedVerificationBands else {
                throw MeasurementHistoryError.invalidMeasurement("复测与主听位共同可信频段不足 6 段。")
            }
            guard let rebuilt = verification,
                  rebuilt.beforeDB.isFinite,
                  rebuilt.afterDB.isFinite,
                  rebuilt.beforeRMS.isFinite,
                  rebuilt.afterRMS.isFinite else {
                throw MeasurementHistoryError.invalidMeasurement("复测指标无法重建。")
            }
        }
    }

    private static func validateTake(_ take: SpeakerTake) throws {
        guard supportedRates.contains(take.rate) else {
            throw MeasurementHistoryError.invalidMeasurement("采样率仅支持 44100 Hz 或 48000 Hz。")
        }
        guard take.systemVolume.isFinite && volumeRange.contains(take.systemVolume) else {
            throw MeasurementHistoryError.invalidMeasurement("系统音量必须在 0 到 1 之间。")
        }
        try validateReport(take.report)
    }

    private static func validateReport(_ report: SpeakerProbe.Report) throws {
        try validateDoubleArray(report.relativeDB, range: relativeDBRange, label: "频响")
        try validateDoubleArray(report.targetDB, range: targetDBRange, label: "目标曲线")
        guard report.trusted.count == bandCount, report.trusted.contains(true) else {
            throw MeasurementHistoryError.invalidMeasurement("可信掩码长度无效或无有效频段。")
        }
        try validateGains(report.gains, label: "报告增益")
    }

    private static func validateGains(_ values: [Float], label: String) throws {
        guard values.count == bandCount,
              values.allSatisfy({ $0.isFinite && gainRange.contains($0) }) else {
            throw MeasurementHistoryError.invalidMeasurement("\(label)必须是 10 个位于 −6 到 +6 dB 之间的有效数值。")
        }
    }

    private static func validateDoubleArray(_ values: [Double], range: ClosedRange<Double>, label: String) throws {
        guard values.count == bandCount,
              values.allSatisfy({ $0.isFinite && range.contains($0) }) else {
            throw MeasurementHistoryError.invalidMeasurement("\(label)必须是 10 个有限且合理的数值。")
        }
    }

    private static func arraysClose(_ lhs: [Double], _ rhs: [Double], tolerance: Double) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { abs($0 - $1) <= tolerance }
    }
}

/// 独立本机测量历史存储（Application Support/AutoEQ/MeasurementHistory.json，envelope v1，最多 24 条）。
@MainActor
final class MeasurementHistoryStore: ObservableObject {
    private struct VersionHeader: Decodable {
        let version: Int
    }

    private struct Envelope: Codable {
        var version: Int
        var records: [MeasurementRecord]
    }

    private enum DiskReadResult: Equatable {
        case missing
        case data(Data)
        case oversize
        case unreadable
    }

    @Published private(set) var records: [MeasurementRecord] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var isReadOnly: Bool = false

    static let schemaVersion = 1
    static let maxCount = 24
    static let maxBytes = 512 * 1024
    static let fileName = "MeasurementHistory.json"

    private let directoryURL: URL?
    private let fileURL: URL?
    private var lastDiskData: Data?

    init(directory: URL? = nil) {
        let base: URL?
        if let directory {
            base = directory
        } else {
            base = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first?.appendingPathComponent("AutoEQ", isDirectory: true)
        }
        directoryURL = base
        fileURL = base?.appendingPathComponent(Self.fileName)
        load()
    }

    @discardableResult
    func load() -> Bool {
        guard let fileURL else {
            isReadOnly = true
            lastDiskData = nil
            records = []
            errorMessage = "无法定位应用存储目录，测量历史当前处于只读保护状态，未写入临时目录。"
            return false
        }

        switch Self.readBoundedFile(at: fileURL) {
        case .missing:
            isReadOnly = false
            lastDiskData = nil
            records = []
            errorMessage = nil
            return true

        case .unreadable:
            isReadOnly = true
            lastDiskData = nil
            records = []
            errorMessage = "无法读取测量历史文件（可能受设备锁定保护或权限限制），已保留原文件且暂不允许修改，解锁后可重试加载。"
            return false

        case .oversize:
            isReadOnly = true
            lastDiskData = nil
            records = []
            errorMessage = "测量历史文件超过 512 KiB 上限，已保留原文件且暂不允许修改，请排查异常文件后重试。"
            return false

        case .data(let data):
            if let header = try? JSONDecoder().decode(VersionHeader.self, from: data),
               header.version != Self.schemaVersion {
                isReadOnly = true
                lastDiskData = nil
                records = []
                errorMessage = "测量历史文件版本不受支持（v\(header.version)），已保留原文件且暂不允许覆盖，请更新应用后重试。"
                return false
            }

            do {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let envelope = try decoder.decode(Envelope.self, from: data)
                guard envelope.version == Self.schemaVersion,
                      Self.isValidList(envelope.records) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                isReadOnly = false
                lastDiskData = data
                records = Self.sortedNewestFirst(envelope.records)
                errorMessage = nil
                return true
            } catch {
                isReadOnly = true
                lastDiskData = nil
                records = []
                errorMessage = "测量历史文件已损坏或内容无效，已保留原文件且暂不允许修改，清理异常文件后可重新保存。"
                return false
            }
        }
    }

    @discardableResult
    func add(_ record: MeasurementRecord) -> Bool {
        guard !isReadOnly else {
            errorMessage = errorMessage ?? "测量历史文件当前不可用，已保留原文件且暂不允许写入，请重新加载后重试。"
            return false
        }
        do {
            try record.validate()
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        guard !records.contains(where: { $0.id == record.id }) else {
            errorMessage = "该测量记录已存在，未重复保存。"
            return false
        }
        guard records.count < Self.maxCount else {
            errorMessage = "最多只能保存 24 条测量历史，请先删除旧记录后再保存。"
            return false
        }
        let next = Self.sortedNewestFirst([record] + records)
        return commit(next)
    }

    @discardableResult
    func delete(id: UUID) -> Bool {
        guard !isReadOnly else {
            errorMessage = errorMessage ?? "测量历史文件当前不可用，为避免数据丢失，已禁止修改。"
            return false
        }
        guard records.contains(where: { $0.id == id }) else {
            errorMessage = "未找到要删除的测量历史记录。"
            return false
        }
        let next = records.filter { $0.id != id }
        return commit(next)
    }

    private func commit(_ list: [MeasurementRecord]) -> Bool {
        guard !isReadOnly, let directoryURL, let fileURL else {
            errorMessage = errorMessage ?? "测量历史文件当前处于只读保护状态，请重新加载后再试。"
            return false
        }
        guard Self.isValidList(list) else {
            errorMessage = "测量历史数据无效，未写入文件。"
            return false
        }

        let currentDisk = Self.readBoundedFile(at: fileURL)
        let diskMatches: Bool
        switch (lastDiskData, currentDisk) {
        case (.none, .missing):
            diskMatches = true
        case (.some(let expected), .data(let actual)):
            diskMatches = (actual == expected)
        default:
            diskMatches = false
        }
        guard diskMatches else {
            isReadOnly = true
            switch currentDisk {
            case .unreadable, .oversize:
                errorMessage = "测量历史文件已在外部变更或当前不可读，已拒绝写入并保留原文件，请重新加载后再试。"
            case .missing, .data:
                errorMessage = "测量历史文件已在外部发生变更，为避免覆盖已拒绝本次写入并保留原文件，请重新加载后再试。"
            }
            return false
        }

        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(Envelope(version: Self.schemaVersion, records: list))
            guard data.count <= Self.maxBytes else {
                errorMessage = "测量历史数据超过 512 KiB 上限，未写入文件。"
                return false
            }
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            #if os(iOS)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: fileURL, options: .atomic)
            #endif
            lastDiskData = data
            records = list
            errorMessage = nil
            return true
        } catch {
            errorMessage = "保存测量历史失败，请检查存储空间后重试。"
            return false
        }
    }

    private static func readBoundedFile(at url: URL) -> DiskReadResult {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            return isNoSuchFileError(error) ? .missing : .unreadable
        }
        defer { try? handle.close() }
        do {
            var buffer = Data()
            let limit = maxBytes + 1
            while buffer.count < limit {
                guard let chunk = try handle.read(upToCount: limit - buffer.count), !chunk.isEmpty else {
                    break
                }
                buffer.append(chunk)
            }
            if buffer.count > maxBytes {
                return .oversize
            }
            return .data(buffer)
        } catch {
            return .unreadable
        }
    }

    private static func isNoSuchFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain {
            #if canImport(Darwin)
            return underlying.code == Int(ENOENT)
            #else
            return underlying.code == 2
            #endif
        }
        if nsError.domain == NSPOSIXErrorDomain {
            #if canImport(Darwin)
            return nsError.code == Int(ENOENT)
            #else
            return nsError.code == 2
            #endif
        }
        return nsError.domain == NSCocoaErrorDomain
            && nsError.code == CocoaError.fileReadNoSuchFile.rawValue
    }

    private static func isValidList(_ list: [MeasurementRecord]) -> Bool {
        guard list.count <= maxCount else { return false }
        var seenIDs = Set<UUID>()
        for record in list {
            guard seenIDs.insert(record.id).inserted else { return false }
            do {
                try record.validate()
            } catch {
                return false
            }
        }
        return true
    }

    private static func sortedNewestFirst(_ list: [MeasurementRecord]) -> [MeasurementRecord] {
        list.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.savedAt != rhs.element.savedAt {
                    return lhs.element.savedAt > rhs.element.savedAt
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }
}
