import Foundation

/// 将十段频响测量数据转化为声学量化指标、分段 RMS 摘要与可归档的通用 EQ 配置。
struct AcousticSummary: Equatable, Sendable {
    struct BandMetric: Equatable, Identifiable, Sendable {
        let id: String
        let title: String
        let range: String
        let originalRMS: Double?
        let predictedRMS: Double?
        let verifiedBeforeRMS: Double?
        let verifiedRMS: Double?
    }

    struct VerificationGuidance: Equatable, Sendable {
        enum Status: Equatable, Sendable {
            case improved
            case unchanged
            case divergent
            case worsened
            case withinRepeatNoise
            case insufficientEvidence
        }

        let status: Status
        let badgeText: String
        let scopeNote: String
        let nextStep: String
        let commonBandCount: Int
        let totalBandCount: Int
        let pointCount: Int
        let trustMasksDiffer: Bool
        let repeatCommonBandCount: Int?
        let repeatRMSDB: Double?
        let repeatImprovementRMSDB: Double?
        let repeatNote: String?
    }

    struct RepeatabilitySummary: Equatable, Sendable {
        let commonBandCount: Int
        let totalBandCount: Int
        let repeatRMSDB: Double
        let pointCount: Int
        let scopeNote: String
        let nextStep: String
    }

    let ratingLabel: String
    let headline: String
    let tips: [String]
    let bandMetrics: [BandMetric]
    let lowPeakExcessDB: Double?
    let verificationGuidance: VerificationGuidance?
    let repeatabilitySummary: RepeatabilitySummary?

    init(report: SpeakerProbe.Report,
         verification: Verification? = nil,
         predictedDB: [Double]? = nil,
         spatial: SpeakerProbe.SpatialReport? = nil,
         repeatability: SpeakerTake.Repeatability? = nil) {
        let bands = SpeakerProbe.bands
        let count = min(bands.count, report.relativeDB.count, report.targetDB.count, report.trusted.count, report.gains.count)
        let valid = (0..<count).filter { report.trusted[$0] }
        let deviations = (0..<count).map { report.relativeDB[$0] - report.targetDB[$0] }

        func hzLabel(_ hz: Double) -> String {
            hz >= 1000 ? "\(Int(hz / 1000)) kHz" : "\(Int(hz)) Hz"
        }

        func rms(of values: [Double], against target: [Double], over indices: [Int]) -> Double? {
            guard !indices.isEmpty else { return nil }
            let sq = indices.reduce(0.0) { acc, i in
                guard values.indices.contains(i), target.indices.contains(i) else { return acc }
                let d = values[i] - target[i]
                return acc + d * d
            }
            return sqrt(sq / Double(indices.count))
        }

        let allRange = Array(0..<count)
        let lowAll = allRange.filter { bands[$0] <= 250 }
        let midAll = allRange.filter { bands[$0] >= 500 && bands[$0] <= 2000 }
        let highAll = allRange.filter { bands[$0] >= 4000 }

        let lowIndices = valid.filter { bands[$0] <= 250 }
        let midIndices = valid.filter { bands[$0] >= 500 && bands[$0] <= 2000 }
        let highIndices = valid.filter { bands[$0] >= 4000 }

        let verifiedSet = Set(verification?.included ?? [])
        let verRefValues = verification?.reference.report.relativeDB
        let verMeasValues = verification?.measured.report.relativeDB
        let verTarget = verification?.targetDB ?? report.targetDB

        let segments: [(id: String, title: String, range: String, reportIndices: [Int], allIndices: [Int])] = [
            ("all", "全段", "31–16k", valid, allRange),
            ("low", "低频", "31–250", lowIndices, lowAll),
            ("mid", "中频", "500–2k", midIndices, midAll),
            ("high", "高频", "4k–16k", highIndices, highAll),
        ]
        self.bandMetrics = segments.map { seg in
            let vIdx = seg.allIndices.filter { verifiedSet.contains($0) }
            return BandMetric(
                id: seg.id,
                title: seg.title,
                range: seg.range,
                originalRMS: rms(of: report.relativeDB, against: report.targetDB, over: seg.reportIndices),
                predictedRMS: predictedDB.flatMap { rms(of: $0, against: report.targetDB, over: seg.reportIndices) },
                verifiedBeforeRMS: verRefValues.flatMap { rms(of: $0, against: verTarget, over: vIdx) },
                verifiedRMS: verMeasValues.flatMap { rms(of: $0, against: verTarget, over: vIdx) }
            )
        }

        let lowPeak = lowIndices.max(by: { deviations[$0] < deviations[$1] })
        let lowDip = lowIndices.filter { bands[$0] >= 60 }.min(by: { deviations[$0] < deviations[$1] })
        let highPeak = highIndices.max(by: { deviations[$0] < deviations[$1] })
        let highDip = highIndices.filter { bands[$0] <= 8000 }.min(by: { deviations[$0] < deviations[$1] })
        let midWorst = midIndices.max(by: { abs(deviations[$0]) < abs(deviations[$1]) })
        let meanAbs = valid.isEmpty ? 0.0 : valid.reduce(0.0) { $0 + abs(deviations[$1]) } / Double(valid.count)
        self.lowPeakExcessDB = lowPeak.map { max(0.0, deviations[$0]) }

        var rating = "响应均衡"
        var title = "整体频响贴合当前目标曲线，仅需小幅微调。"

        if let i = lowPeak, deviations[i] >= 3.0 {
            rating = "低频隆起"
            title = String(format: "低频能量偏高（%@ 超出目标 %+.1f dB），存在边界增益或室内驻波特征。", hzLabel(bands[i]), deviations[i])
        } else if let i = highPeak, deviations[i] >= 3.0 {
            rating = "高频偏强"
            title = String(format: "高频响应偏强（%@ 超出目标 %+.1f dB），高频能量相对目标曲线偏亮。", hzLabel(bands[i]), deviations[i])
        } else if let i = lowDip, deviations[i] <= -3.5 {
            rating = "低频滚降"
            title = String(format: "低频响应偏弱（%@ 低于目标 %.1f dB），可能受箱体低频下潜或位置抵消影响。", hzLabel(bands[i]), abs(deviations[i]))
        } else if let i = highDip, deviations[i] <= -3.5 {
            rating = "高频衰减"
            title = String(format: "高频响应衰减（%@ 低于目标 %.1f dB），高频延伸或离轴衰减较明显。", hzLabel(bands[i]), abs(deviations[i]))
        } else if let i = midWorst, abs(deviations[i]) >= 3.0 {
            rating = "中频失衡"
            title = String(format: "中频响应起伏（%@ 偏离目标 %+.1f dB），已按目标斜率进行平滑补偿。", hzLabel(bands[i]), deviations[i])
        } else if meanAbs > 1.8, let worst = valid.max(by: { abs(deviations[$0]) < abs(deviations[$1]) }) {
            rating = "局部偏差"
            title = String(format: "存在局部频响偏差（最大位于 %@，%+.1f dB），已生成针对性十段补偿。", hzLabel(bands[worst]), deviations[worst])
        }

        var notes: [String] = []
        if let i = lowPeak, deviations[i] >= 3.5 {
            notes.append("摆位核查：将音箱远离后墙或墙角 10–20 cm 后复测，有助于降低边界低频隆起。")
        }
        if let spatial, spatial.pointCount > 1 {
            let protected = (0..<count).filter { spatial.nullProtected.indices.contains($0) && spatial.nullProtected[$0] }
            if !protected.isEmpty {
                let list = protected.map { hzLabel(bands[$0]) }.joined(separator: "、")
                notes.append("多点空间保护：\(list) 测点间跨度超过 5 dB，已限制正向提升以避免过度补偿局部抵消。")
            }
        }
        if let i = lowDip, deviations[i] <= -3.5 {
            notes.append("增益约束：受扬声器物理下潜限制，正向补偿已约束在 +3.0 dB 以内且不提升 31 Hz。")
        } else if let i = highPeak, deviations[i] >= 3.0 {
            notes.append("监听建议：可切至「监听与盲听」使用中高频和弦与宽带粉噪，在原声与校正间核对高频衰减。")
        }

        let guidance = verification.map {
            Self.verificationGuidance(for: $0, pointCount: spatial?.pointCount ?? 1)
        }
        let repeatSummary = repeatability.map {
            Self.repeatabilitySummary(for: $0, pointCount: spatial?.pointCount ?? 1)
        }

        if notes.isEmpty && guidance == nil {
            notes.append("建议前往「试听」使用参考信号或熟悉曲目，在原声、仅低频与完整方案间做等响对比确认。")
        }

        self.ratingLabel = rating
        self.headline = title
        self.tips = Array(notes.prefix(3))
        self.verificationGuidance = guidance
        self.repeatabilitySummary = repeatSummary
    }

    /// 仅有两次主听位原声测量（尚无带 EQ 复测）时的同位波动摘要，不给出校正改善结论。
    static func repeatabilitySummary(for repeatability: SpeakerTake.Repeatability,
                                     pointCount: Int = 1) -> RepeatabilitySummary {
        let totalCount = SpeakerProbe.bands.count
        let commonCount = repeatability.included.count
        let points = max(1, pointCount)
        let scopeNote = points > 1
            ? "仅对比第一主听位两次原声共同可信 \(commonCount)/\(totalCount) 段波动，不推及 \(points) 点全区，不含绝对声压。"
            : "仅对比主听位两次原声共同可信 \(commonCount)/\(totalCount) 段波动，不含绝对声压。"
        let nextStep = "尚未执行带 EQ 复测，暂无法给出校正改善结论；完成带 EQ 复测后可对比改善是否超出此原声波动。"
        return RepeatabilitySummary(
            commonBandCount: commonCount,
            totalBandCount: totalCount,
            repeatRMSDB: repeatability.rmsDB,
            pointCount: points,
            scopeNote: scopeNote,
            nextStep: nextStep
        )
    }

    /// 复用 Verification 的 MAE、RMS 与共同可信频段，生成可测试的复测结论、范围说明与可执行下一步。
    static func verificationGuidance(for verification: Verification,
                                     pointCount: Int = 1) -> VerificationGuidance {
        let totalCount = SpeakerProbe.bands.count
        let commonCount = verification.included.count
        let points = max(1, pointCount)
        let masksDiffer = verification.reference.report.trusted != verification.measured.report.trusted

        let maeBefore = verification.beforeDB
        let maeAfter = verification.afterDB
        let rmsBefore = verification.beforeRMS
        let rmsAfter = verification.afterRMS
        let maeDelta = maeBefore - maeAfter
        let rmsDelta = rmsBefore - rmsAfter

        let baseStatus: VerificationGuidance.Status
        if !maeDelta.isFinite || !rmsDelta.isFinite {
            baseStatus = .unchanged
        } else if maeDelta >= 0.3 && rmsDelta >= 0.3 {
            baseStatus = .improved
        } else if (maeDelta >= 0.3 && rmsDelta <= 0.0) || (rmsDelta >= 0.3 && maeDelta <= 0.0) {
            baseStatus = .divergent
        } else if maeDelta <= -0.2 || rmsDelta <= -0.2 {
            baseStatus = .worsened
        } else {
            baseStatus = .unchanged
        }

        let scopeNote: String = points > 1
            ? "仅对比主听位复测前后共同可信 \(commonCount)/\(totalCount) 段相对目标误差，不推及 \(points) 点全区，非音质评分。"
            : "仅对比主听位复测前后共同可信 \(commonCount)/\(totalCount) 段相对目标误差，非音质评分。"

        guard let rep = verification.repeatability else {
            let badgeText: String
            switch baseStatus {
            case .improved:
                if maeBefore >= 0.5 {
                    let pct = Int(((maeDelta / maeBefore) * 100).rounded())
                    if pct >= 1 {
                        badgeText = "偏差降低 \(min(pct, 100))%"
                    } else {
                        badgeText = String(format: "偏差降低 %.1f dB", maeDelta)
                    }
                } else {
                    badgeText = String(format: "偏差降低 %.1f dB", maeDelta)
                }
            case .unchanged:
                badgeText = "偏差无明显变化"
            case .divergent:
                badgeText = "指标分歧"
            case .worsened:
                if maeDelta <= -0.2 {
                    badgeText = String(format: "偏差增大 +%.1f dB", -maeDelta)
                } else {
                    badgeText = String(format: "RMS 增大 +%.2f dB", -rmsDelta)
                }
            case .withinRepeatNoise:
                badgeText = "变化在原声波动内"
            case .insufficientEvidence:
                badgeText = "证据不足"
            }

            let nextStep: String
            switch baseStatus {
            case .improved:
                nextStep = "主听位实测误差已降，建议到「试听」做等响 A/B 确认听感。"
            case .unchanged:
                nextStep = "主听位误差变化较小，请放回主听位并核对同一音量与朝向后重测，勿盲目叠加。"
            case .divergent:
                nextStep = "MAE 与 RMS 方向不一致，请放回主听位并核对同一音量与朝向后重测，勿盲目叠加。"
            case .worsened:
                nextStep = "主听位误差增大，请先关闭外部 EQ、放回主听位并核对同一音量后重测，勿盲目叠加。"
            case .withinRepeatNoise:
                nextStep = "同交集改善未超过同位原声波动，请固定主听位原位、朝向与同一系统音量后重测，勿盲目叠加。"
            case .insufficientEvidence:
                nextStep = "三者共同可信频段不足 6 段，请固定主听位原位、朝向与同一系统音量后重测。"
            }

            return VerificationGuidance(
                status: baseStatus,
                badgeText: badgeText,
                scopeNote: scopeNote,
                nextStep: nextStep,
                commonBandCount: commonCount,
                totalBandCount: totalCount,
                pointCount: points,
                trustMasksDiffer: masksDiffer,
                repeatCommonBandCount: nil,
                repeatRMSDB: nil,
                repeatImprovementRMSDB: nil,
                repeatNote: nil
            )
        }

        let tripleCount = rep.included.count
        guard rep.hasSufficientBands,
              let repeatRMS = rep.repeatRMS,
              let improvementRMS = rep.improvementRMS else {
            let repeatNote = "两次原声与带 EQ 复测三者共同可信仅 \(tripleCount)/\(totalCount) 段（不足 6 段），证据不足，无法判断变化是否超出同位原声波动。"
            let nextStep = baseStatus == .worsened
                ? "当前复测误差增大且三者共同可信不足 6 段，证据不足；请先关闭外部 EQ、放回主听位并保持同一音量与朝向后重测，勿盲目叠加。"
                : "三者共同可信仅 \(tripleCount)/\(totalCount) 段（不足 6 段），证据不足；请保持手机原位、朝向与同一系统音量后重测，暂勿据此断言改善。"
            return VerificationGuidance(
                status: .insufficientEvidence,
                badgeText: "证据不足",
                scopeNote: scopeNote,
                nextStep: nextStep,
                commonBandCount: commonCount,
                totalBandCount: totalCount,
                pointCount: points,
                trustMasksDiffer: masksDiffer,
                repeatCommonBandCount: tripleCount,
                repeatRMSDB: nil,
                repeatImprovementRMSDB: nil,
                repeatNote: repeatNote
            )
        }

        let status: VerificationGuidance.Status
        let badgeText: String
        let repeatNote: String
        let nextStep: String

        switch baseStatus {
        case .improved:
            if rep.exceedsRepeatRMS {
                status = .improved
                badgeText = "改善超出原声波动"
                repeatNote = String(format: "同位原声对照（三者共同可信 %d/%d 段）：原声波动 RMS %.2f dB，同交集实测改善 %.2f dB，超出本次同位原声波动，不含绝对声压。",
                                    tripleCount, totalCount, repeatRMS, improvementRMS)
                nextStep = "主听位同交集实测改善超出本次原声波动，建议到「试听」做等响 A/B 确认听感。"
            } else {
                status = .withinRepeatNoise
                badgeText = "变化在原声波动内"
                repeatNote = String(format: "同位原声对照（三者共同可信 %d/%d 段）：原声波动 RMS %.2f dB，同交集实测改善 %+.2f dB，未超过本次原声波动，变化在原声波动内。",
                                    tripleCount, totalCount, repeatRMS, improvementRMS)
                nextStep = "同交集改善未超过同位原声波动，请保持手机原位、朝向与同一系统音量后重测，暂勿据此断言改善或继续叠加。"
            }
        case .unchanged:
            status = .unchanged
            badgeText = "偏差无明显变化"
            repeatNote = String(format: "同位原声对照（三者共同可信 %d/%d 段）：原声波动 RMS %.2f dB，同交集实测变化 %+.2f dB。",
                                tripleCount, totalCount, repeatRMS, improvementRMS)
            nextStep = "主听位误差变化较小，请放回主听位并核对同一音量与朝向后重测，勿盲目叠加。"
        case .divergent:
            status = .divergent
            badgeText = "指标分歧"
            repeatNote = String(format: "同位原声对照（三者共同可信 %d/%d 段）：原声波动 RMS %.2f dB，同交集实测变化 %+.2f dB。",
                                tripleCount, totalCount, repeatRMS, improvementRMS)
            nextStep = "MAE 与 RMS 方向不一致，请放回主听位并核对同一音量与朝向后重测，勿盲目叠加。"
        case .worsened:
            status = .worsened
            if maeDelta <= -0.2 {
                badgeText = String(format: "偏差增大 +%.1f dB", -maeDelta)
            } else {
                badgeText = String(format: "RMS 增大 +%.2f dB", -rmsDelta)
            }
            repeatNote = String(format: "同位原声对照（三者共同可信 %d/%d 段）：原声波动 RMS %.2f dB，同交集实测变化 %+.2f dB（误差增大）。",
                                tripleCount, totalCount, repeatRMS, improvementRMS)
            nextStep = "主听位误差增大，请先关闭外部 EQ、放回主听位并核对同一音量后重测，勿盲目叠加。"
        case .withinRepeatNoise:
            status = .withinRepeatNoise
            badgeText = "变化在原声波动内"
            repeatNote = String(format: "同位原声对照（三者共同可信 %d/%d 段）：原声波动 RMS %.2f dB，同交集实测变化 %+.2f dB。",
                                tripleCount, totalCount, repeatRMS, improvementRMS)
            nextStep = "同交集改善未超过同位原声波动，请保持手机原位、朝向与同一系统音量后重测，暂勿据此断言改善或继续叠加。"
        case .insufficientEvidence:
            status = .insufficientEvidence
            badgeText = "证据不足"
            repeatNote = "两次原声与带 EQ 复测三者共同可信不足 6 段，证据不足。"
            nextStep = "三者共同可信频段不足 6 段，请保持手机原位、朝向与同一系统音量后重测。"
        }

        return VerificationGuidance(
            status: status,
            badgeText: badgeText,
            scopeNote: scopeNote,
            nextStep: nextStep,
            commonBandCount: commonCount,
            totalBandCount: totalCount,
            pointCount: points,
            trustMasksDiffer: masksDiffer,
            repeatCommonBandCount: tripleCount,
            repeatRMSDB: repeatRMS,
            repeatImprovementRMSDB: improvementRMS,
            repeatNote: repeatNote
        )
    }

    /// 导出可归档及可导入音箱 App / Equalizer APO 的声学摘要与十段 EQ 配置。
    static func exportText(gains: [Float],
                           preampDB: Float,
                           speakerName: String? = nil,
                           report: SpeakerProbe.Report? = nil,
                           verification: Verification? = nil,
                           predictedDB: [Double]? = nil,
                           spatial: SpeakerProbe.SpatialReport? = nil,
                           profile: TargetProfile = .default,
                           repeatability: SpeakerTake.Repeatability? = nil) -> String {
        let bands = SpeakerProbe.bands
        let safeGains: [Float] = bands.indices.map { i in
            guard gains.indices.contains(i), gains[i].isFinite else { return 0 }
            return min(6, max(-6, gains[i]))
        }
        let safePreamp = preampDB.isFinite ? min(0, preampDB) : 0
        let targetName = (speakerName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "当前输出设备"

        var lines: [String] = []
        lines.append("AutoEQ 声学测量摘要与十段 EQ 配置")
        lines.append("输出设备：\(targetName)")
        lines.append("目标曲线：\(profile.slope.detailLabel) · 低频低架 \(profile.bassShelf.shortLabel) · 强度 \(profile.strength.shortLabel)")
        if let spatial {
            lines.append("空间测点：\(spatial.pointCount) 点\(spatial.pointCount > 1 ? "（功率域平均 + 局部抵消保护）" : "（主听音位）")")
        }
        if let report {
            let summary = AcousticSummary(report: report,
                                          verification: verification,
                                          predictedDB: predictedDB,
                                          spatial: spatial,
                                          repeatability: repeatability)
            lines.append("声学结论：[\(summary.ratingLabel)] \(summary.headline)")
            let isMultiPoint = (spatial?.pointCount ?? 1) > 1
            if verification != nil {
                if isMultiPoint {
                    let areaLine = summary.bandMetrics.compactMap { m -> String? in
                        guard let orig = m.originalRMS else { return nil }
                        if let pred = m.predictedRMS {
                            return String(format: "%@ %.2f→%.2f dB(预估)", m.title, orig, pred)
                        }
                        return String(format: "%@ %.2f dB", m.title, orig)
                    }.joined(separator: " · ")
                    if !areaLine.isEmpty {
                        lines.append("分段 RMS 偏差（\(spatial?.pointCount ?? 1) 点区域平均）：\(areaLine)")
                    }
                    let mainLine = summary.bandMetrics.compactMap { m -> String? in
                        guard let before = m.verifiedBeforeRMS, let after = m.verifiedRMS else { return nil }
                        return String(format: "%@ %.2f→%.2f dB", m.title, before, after)
                    }.joined(separator: " · ")
                    if !mainLine.isEmpty {
                        lines.append("主听位复测分段 RMS（共同可信段）：\(mainLine)")
                    }
                } else {
                    let verLine = summary.bandMetrics.compactMap { m -> String? in
                        if let before = m.verifiedBeforeRMS, let after = m.verifiedRMS {
                            return String(format: "%@ %.2f→%.2f dB", m.title, before, after)
                        }
                        guard let orig = m.originalRMS else { return nil }
                        if let pred = m.predictedRMS {
                            return String(format: "%@ %.2f→%.2f dB(预估)", m.title, orig, pred)
                        }
                        return String(format: "%@ %.2f dB", m.title, orig)
                    }.joined(separator: " · ")
                    if !verLine.isEmpty {
                        lines.append("分段 RMS 偏差（主听位复测前→后）：\(verLine)")
                    }
                }
            } else {
                let rmsLine = summary.bandMetrics.compactMap { m -> String? in
                    guard let orig = m.originalRMS else { return nil }
                    if let pred = m.predictedRMS {
                        return String(format: "%@ %.2f→%.2f dB(预估)", m.title, orig, pred)
                    }
                    return String(format: "%@ %.2f dB", m.title, orig)
                }.joined(separator: " · ")
                if !rmsLine.isEmpty {
                    lines.append("分段 RMS 偏差：\(rmsLine)")
                }
            }
            if let verification, let guidance = summary.verificationGuidance {
                let scopeSuffix = guidance.pointCount > 1
                    ? "仅主听位共同可信 \(guidance.commonBandCount)/\(guidance.totalBandCount) 段，不推及 \(guidance.pointCount) 点全区"
                    : "主听位共同可信 \(guidance.commonBandCount)/\(guidance.totalBandCount) 段"
                lines.append(String(format: "主听位复测校验：MAE %.1f → %.1f dB · RMS %.2f → %.2f dB（%@）",
                                    verification.beforeDB, verification.afterDB,
                                    verification.beforeRMS, verification.afterRMS,
                                    scopeSuffix))
                if let repeatNote = guidance.repeatNote {
                    lines.append("复测判定：\(guidance.badgeText)")
                    lines.append("主听位原声重复对照：\(repeatNote)")
                }
                lines.append("复测建议：\(guidance.nextStep)")
            } else if let repSummary = summary.repeatabilitySummary {
                let scopeSuffix = repSummary.pointCount > 1
                    ? "仅第一主听位两次原声共同可信 \(repSummary.commonBandCount)/\(repSummary.totalBandCount) 段，不推及 \(repSummary.pointCount) 点全区"
                    : "主听位两次原声共同可信 \(repSummary.commonBandCount)/\(repSummary.totalBandCount) 段"
                lines.append(String(format: "主听位原声重复波动：RMS %.2f dB（%@）",
                                    repSummary.repeatRMSDB, scopeSuffix))
                lines.append("原声对照说明：\(repSummary.nextStep)")
            }
        }
        lines.append(String(format: "前级衰减余量 (Preamp)：%.1f dB", safePreamp))
        lines.append("")
        lines.append("【十段图示 EQ（适用于音箱控制 App / 车载 / 便携播放器）】")
        for i in bands.indices {
            let label = bands[i] >= 1000 ? "\(Int(bands[i] / 1000)) kHz" : "\(Int(bands[i])) Hz"
            let skipped = report.map { i < $0.trusted.count && !$0.trusted[i] } ?? false
            let suffix = skipped ? "（信号不足，保持 0）" : ""
            lines.append(String(format: "%@: %+.1f dB%@", label, safeGains[i], suffix))
        }
        lines.append("")
        lines.append("【Equalizer APO / 参量 EQ 格式】")
        lines.append(String(format: "Preamp: %.1f dB", safePreamp))
        for i in bands.indices where abs(safeGains[i]) >= 0.05 {
            lines.append(String(format: "Filter %d: ON PK Fc %d Hz Gain %+.1f dB Q 1.41",
                                i + 1, Int(bands[i]), safeGains[i]))
        }
        lines.append("")
        lines.append("说明：iPhone 内置麦克风未经单独标定，结果仅反映相对频响趋势，不含绝对声压级或声道延时。")
        return lines.joined(separator: "\n")
    }

    /// 外部参量 EQ 文件的序列化结果与摘要元数据（供 UI 与导出共用同一真源）。
    struct ParametricEQPayload: Equatable, Sendable {
        /// 直接从已导出载荷派生的 Audiomaxxer 专用视图（仅保留非空 Filter 行，不含 Preamp）。
        struct AudiomaxxerExport: Equatable, Sendable {
            let filterOnlyText: String
            let globalGainDisplayText: String
            let globalGainDB: Float
            let requiresZeroReset: Bool
            let filterCount: Int
        }

        enum AudiomaxxerBlockedReason: Equatable, Sendable {
            case preampOutOfRange
            case invalidPayload
        }

        enum AudiomaxxerResolution: Equatable, Sendable {
            case ready(AudiomaxxerExport)
            case blocked(AudiomaxxerBlockedReason)
        }

        /// Audiomaxxer 全局 Gain 滑块下限（-12.0 dB）、AutoEQ 非正前级上限（0.0 dB）与单次粘贴上限（16 段，AutoEQ 最多 10 段）。
        static let audiomaxxerMinGainDB: Float = -12.0
        static let audiomaxxerMaxPreampDB: Float = 0.0
        static let audiomaxxerMaxBandCount: Int = 16

        let text: String
        let preampDB: Float
        let filterCount: Int
        /// 构造时单次复用 `ParametricEQImport.parse(text:)` 完成校验与派生，避免视图重绘重复解析。
        let audiomaxxerResolution: AudiomaxxerResolution

        init(text: String, preampDB: Float, filterCount: Int) {
            self.text = text
            self.preampDB = preampDB
            self.filterCount = filterCount
            let safePreamp: Float = preampDB.isFinite ? min(0, preampDB) : 0
            let normalized: Float = abs(safePreamp) < 0.05 ? 0 : safePreamp
            let display = ParametricEQImport.formatPreampDB(preampDB)
            self.audiomaxxerResolution = Self.resolveAudiomaxxer(
                text: text,
                preampDB: preampDB,
                filterCount: filterCount,
                preampDisplayText: display,
                normalizedPreampDB: normalized
            )
        }

        /// 规整后的非正预衰减（不向 -12 dB 截断，仅规整非有限值、正值与 -0.0）。
        var normalizedPreampDB: Float {
            let safe: Float = preampDB.isFinite ? min(0, preampDB) : 0
            return abs(safe) < 0.05 ? 0 : safe
        }

        /// 与机器文本首行 `Preamp:` 一致的 POSIX 一位小数展示（例 `"-4.1 dB"` / `"0.0 dB"`）。
        var preampDisplayText: String {
            ParametricEQImport.formatPreampDB(preampDB)
        }

        /// 是否落在有限且非正的 Audiomaxxer 可用前级范围（-12.0 至 0.0 dB）内；正值与低于 -12.0 dB 均返回 false 且不截断。
        var isWithinAudiomaxxerGainRange: Bool {
            preampDB.isFinite
                && preampDB >= Self.audiomaxxerMinGainDB
                && preampDB <= Self.audiomaxxerMaxPreampDB
        }

        /// Audiomaxxer 专用派生载荷；超 [-12, 0]、非有限或不完整/不合规载荷返回 nil。
        var audiomaxxerExport: AudiomaxxerExport? {
            if case .ready(let export) = audiomaxxerResolution { return export }
            return nil
        }

        /// 禁用 Audiomaxxer 专属复制的原因；可用时返回 nil。
        var audiomaxxerBlockedReason: AudiomaxxerBlockedReason? {
            if case .blocked(let reason) = audiomaxxerResolution { return reason }
            return nil
        }

        /// 复用 `ParametricEQImport.parse(text:)` 校验标准十段纯英文载荷，并核对规范 LF、行数、首行、非零段数与前级一致；
        /// 原样保留 Filter 行字符串，不重新拟合，不截断越界前级。
        private static func resolveAudiomaxxer(
            text: String,
            preampDB: Float,
            filterCount: Int,
            preampDisplayText: String,
            normalizedPreampDB: Float
        ) -> AudiomaxxerResolution {
            guard preampDB.isFinite,
                  preampDB <= Self.audiomaxxerMaxPreampDB,
                  filterCount > 0,
                  filterCount <= ParametricEQImport.supportedFrequenciesHz.count,
                  filterCount <= Self.audiomaxxerMaxBandCount,
                  !text.isEmpty,
                  !text.hasPrefix("\u{FEFF}"),
                  !text.contains("\r"),
                  !text.contains("\t"),
                  text.unicodeScalars.allSatisfy(\.isASCII) else {
                return .blocked(.invalidPayload)
            }

            let lines = text.components(separatedBy: "\n")
            guard lines.count == filterCount + 1,
                  lines.allSatisfy({ !$0.isEmpty && $0.first != " " && $0.last != " " }),
                  lines[0] == "Preamp: \(preampDisplayText)" else {
                return .blocked(.invalidPayload)
            }

            guard let parsed = try? ParametricEQImport.parse(text: text),
                  parsed.specifiedBandCount == filterCount,
                  parsed.activeBandCount == filterCount,
                  parsed.activeBandCount == lines.count - 1,
                  ParametricEQImport.formatPreampDB(parsed.sourcePreampDB) == preampDisplayText,
                  abs(Double(parsed.sourcePreampDB) - Double(normalizedPreampDB)) < 0.05 else {
                return .blocked(.invalidPayload)
            }

            guard preampDB >= Self.audiomaxxerMinGainDB else {
                return .blocked(.preampOutOfRange)
            }

            let filterLines = Array(lines.dropFirst())
            return .ready(AudiomaxxerExport(
                filterOnlyText: filterLines.joined(separator: "\n"),
                globalGainDisplayText: preampDisplayText,
                globalGainDB: normalizedPreampDB,
                requiresZeroReset: normalizedPreampDB == 0,
                filterCount: parsed.activeBandCount
            ))
        }
    }

    /// 生成纯英文机器格式参量 EQ（ParametricEQ.txt）及对应预衰减与滤波器数。
    /// 始终使用十段完整校正值（非 A/B 试听模式）；无效、长度不符或全零返回 nil。
    /// 优先沿用测量参考采样率（缺省 48 kHz）的激活判据，并取参考采样率与 44.1/48 kHz 中更保守的非正预衰减。
    /// Q 1.41 仅为一倍频程近似，不保证不同接收 App 的实际硬件响应完全一致。
    static func parametricEQPayload(gains: [Float], referenceSampleRate: Double? = nil) -> ParametricEQPayload? {
        let count = EQPlan.centers.count
        guard gains.count == count, gains.allSatisfy({ $0.isFinite }) else { return nil }
        let rounded: [Float] = gains.map { (min(6, max(-6, $0)) * 10).rounded() / 10 }
        let primaryRate = EQPlan.effectiveRate(referenceSampleRate ?? 48_000)
        let primary = EQPlan(gains: rounded, sampleRate: primaryRate)

        let activeGains: [Float] = (0..<count).map { i in
            (primary.active[i] && abs(primary.gains[i]) >= 0.05) ? primary.gains[i] : 0
        }
        var plans = [primary]
        for rate in [44_100.0, 48_000.0] where abs(rate - primaryRate) > 1 {
            plans.append(EQPlan(gains: activeGains, sampleRate: rate))
        }
        let rawPreamp = plans.map(\.preampDB).min() ?? 0
        let safePreamp: Float = rawPreamp.isFinite ? min(0, rawPreamp) : 0
        let displayPreamp: Float = safePreamp == 0 ? 0 : safePreamp

        let posix = Locale(identifier: "en_US_POSIX")
        var lines = [String(format: "Preamp: %.1f dB", locale: posix, displayPreamp)]
        var number = 0
        for i in 0..<count where primary.active[i] && abs(primary.gains[i]) >= 0.05 {
            number += 1
            let gain = primary.gains[i] == 0 ? 0 : primary.gains[i]
            lines.append(String(format: "Filter %d: ON PK Fc %d Hz Gain %.1f dB Q 1.41",
                                locale: posix, number, Int(EQPlan.centers[i]), gain))
        }
        guard number > 0 else { return nil }
        return ParametricEQPayload(
            text: lines.joined(separator: "\n"),
            preampDB: displayPreamp,
            filterCount: number
        )
    }

    /// 纯英文机器格式参量 EQ（ParametricEQ.txt）：仅一行 Preamp 与连续编号的 PK 滤波器，POSIX 小数点与 LF 换行。
    static func exportParametricEQ(gains: [Float], referenceSampleRate: Double? = nil) -> String? {
        parametricEQPayload(gains: gains, referenceSampleRate: referenceSampleRate)?.text
    }

    /// 导出可移植的匿名曲线快照 JSON（对标桌面端 archive：不含原始录音、姓名、设备名、标识或密钥）。
    /// 仅复测存在时附带 verifiedDB 与十个布尔的 verifiedTrusted；当 pointCount > 1 且存在复测时，
    /// 额外附带原始主听位十段 mainDB 与 mainTrusted（此前 relativeDB/trusted 仍为区域平均），其他情况省略。
    static func exportSnapshotJSON(report: SpeakerProbe.Report,
                                   gains: [Float],
                                   preampDB: Float,
                                   profile: TargetProfile = .default,
                                   pointCount: Int = 1,
                                   predictedDB: [Double]? = nil,
                                   verification: Verification? = nil) -> String? {
        struct Payload: Encodable {
            let format: String
            let bandsHz: [Double]
            let pointCount: Int
            let targetSlopeDBPerOct: Double
            let bassShelfDB: Double
            let strength: Double
            let preampDB: Float
            let relativeDB: [Double]
            let targetDB: [Double]
            let trusted: [Bool]
            let gainsDB: [Float]
            let predictedDB: [Double]?
            let mainDB: [Double]?
            let mainTrusted: [Bool]?
            let verifiedDB: [Double]?
            let verifiedTrusted: [Bool]?
        }
        let bandCount = SpeakerProbe.bands.count
        let effectivePoints = max(1, pointCount)
        let includeMainRef = effectivePoints > 1 && verification != nil
        let payload = Payload(
            format: "AutoEQ.mobile.snapshot.1",
            bandsHz: SpeakerProbe.bands,
            pointCount: effectivePoints,
            targetSlopeDBPerOct: profile.slope.dbPerOctave,
            bassShelfDB: profile.bassShelf.db,
            strength: profile.strength.factor,
            preampDB: preampDB.isFinite ? min(0, preampDB) : 0,
            relativeDB: report.relativeDB.map { ($0 * 100).rounded() / 100 },
            targetDB: report.targetDB.map { ($0 * 100).rounded() / 100 },
            trusted: report.trusted,
            gainsDB: gains.prefix(bandCount).map { $0.isFinite ? min(6, max(-6, $0)) : 0 },
            predictedDB: predictedDB?.map { ($0 * 100).rounded() / 100 },
            mainDB: includeMainRef
                ? verification.map { $0.reference.report.relativeDB.prefix(bandCount).map { ($0 * 100).rounded() / 100 } }
                : nil,
            mainTrusted: includeMainRef
                ? verification.map { Array($0.reference.report.trusted.prefix(bandCount)) }
                : nil,
            verifiedDB: verification.map { $0.measured.report.relativeDB.prefix(bandCount).map { ($0 * 100).rounded() / 100 } },
            verifiedTrusted: verification.map { Array($0.measured.report.trusted.prefix(bandCount)) }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
