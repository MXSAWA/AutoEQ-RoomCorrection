import Foundation

/// 把十段测量数据转成人话声学诊断与可复制/分享的通用 EQ 处方。
struct AcousticSummary: Equatable, Sendable {
    let ratingLabel: String
    let headline: String
    let tips: [String]

    init(report: SpeakerProbe.Report, verification: Verification? = nil) {
        let bands = SpeakerProbe.bands
        let count = min(bands.count, report.relativeDB.count, report.targetDB.count, report.trusted.count, report.gains.count)
        let valid = (0..<count).filter { report.trusted[$0] }
        let deviations = (0..<count).map { report.relativeDB[$0] - report.targetDB[$0] }

        func hzLabel(_ hz: Double) -> String {
            hz >= 1000 ? "\(Int(hz / 1000)) kHz" : "\(Int(hz)) Hz"
        }

        let lowIndices = valid.filter { bands[$0] <= 250 }
        let midIndices = valid.filter { bands[$0] >= 500 && bands[$0] <= 2000 }
        let highIndices = valid.filter { bands[$0] >= 4000 }

        let lowPeak = lowIndices.max(by: { deviations[$0] < deviations[$1] })
        let lowDip = lowIndices.filter { bands[$0] >= 60 }.min(by: { deviations[$0] < deviations[$1] })
        let highPeak = highIndices.max(by: { deviations[$0] < deviations[$1] })
        let highDip = highIndices.filter { bands[$0] <= 8000 }.min(by: { deviations[$0] < deviations[$1] })
        let midWorst = midIndices.max(by: { abs(deviations[$0]) < abs(deviations[$1]) })

        let meanAbs = valid.isEmpty ? 0.0 : valid.reduce(0.0) { $0 + abs(deviations[$1]) } / Double(valid.count)

        var rating = "均衡"
        var title = "整体频响较均衡，仅需轻微润色。"

        if let i = lowPeak, deviations[i] >= 3.0 {
            rating = "低频偏重"
            title = String(format: "低频偏重（%@ 偏高 %+.1f dB），容易发闷或轰头。", hzLabel(bands[i]), deviations[i])
        } else if let i = highPeak, deviations[i] >= 3.0 {
            rating = "高频偏亮"
            title = String(format: "高频偏亮（%@ 偏高 %+.1f dB），久听容易偏刺。", hzLabel(bands[i]), deviations[i])
        } else if let i = lowDip, deviations[i] <= -3.5 {
            rating = "低频偏薄"
            title = String(format: "低频偏薄（%@ 偏低 %.1f dB），听感容易发干。", hzLabel(bands[i]), abs(deviations[i]))
        } else if let i = highDip, deviations[i] <= -3.5 {
            rating = "高频偏暗"
            title = String(format: "高频偏暗（%@ 偏低 %.1f dB），细节与通透感偏弱。", hzLabel(bands[i]), abs(deviations[i]))
        } else if let i = midWorst, abs(deviations[i]) >= 3.0 {
            rating = "中频起伏"
            let trend = deviations[i] > 0 ? "偏凸" : "偏薄"
            title = String(format: "中频人声%@（%@ %+.1f dB），已自动压平起伏。", trend, hzLabel(bands[i]), deviations[i])
        } else if meanAbs > 1.8, let worst = valid.max(by: { abs(deviations[$0]) < abs(deviations[$1]) }) {
            rating = "轻度偏差"
            title = String(format: "存在局部频响起伏（%@ %+.1f dB），已生成针对性 EQ。", hzLabel(bands[worst]), deviations[worst])
        }

        var notes: [String] = []
        if let i = lowPeak, deviations[i] >= 3.5 {
            notes.append("摆位建议：将音箱适当远离后墙或墙角 10–20 cm，有助于减弱低频驻波。")
        }
        if let i = highPeak, deviations[i] >= 3.0 {
            notes.append("调音方向：已自动衰减偏亮频段，可在下方直接试听人声齿音是否更柔和。")
        } else if let i = lowDip, deviations[i] <= -3.5 {
            notes.append("调音方向：受小音箱物理下潜限制，已克制提升幅度（≤ +3 dB）以防失真。")
        }

        if let verification {
            let delta = verification.beforeDB - verification.afterDB
            if delta >= 0.3 {
                let pct = verification.beforeDB > 0.1 ? Int(((delta / verification.beforeDB) * 100).rounded()) : 0
                notes.append(String(format: "复测验证：平均目标偏差由 %.1f dB 降至 %.1f dB（改善约 %d%%）。",
                                    verification.beforeDB, verification.afterDB, max(pct, 1)))
            } else if delta > -0.2 {
                notes.append(String(format: "复测验证：偏差变化较小（%.1f → %.1f dB），请核对摆位和音量是否与初测一致。",
                                    verification.beforeDB, verification.afterDB))
            } else {
                notes.append(String(format: "复测提醒：偏差未下降（%.1f → %.1f dB），建议保持位置不变重测或还原原声对比。",
                                    verification.beforeDB, verification.afterDB))
            }
        }

        if notes.isEmpty {
            notes.append("建议点「低音贝斯」或「人声和弦」，在原声与校正间切换听感确认。")
        }

        self.ratingLabel = rating
        self.headline = title
        self.tips = Array(notes.prefix(3))
    }

    /// 导出可粘贴至音箱 App、Wavelet、Poweramp 或 Equalizer APO 的通用十段 EQ 处方。
    static func exportText(gains: [Float], preampDB: Float, speakerName: String? = nil,
                           report: SpeakerProbe.Report? = nil, verification: Verification? = nil) -> String {
        let bands = SpeakerProbe.bands
        let safeGains: [Float] = bands.indices.map { i in
            guard gains.indices.contains(i), gains[i].isFinite else { return 0 }
            return min(6, max(-6, gains[i]))
        }
        let safePreamp = preampDB.isFinite ? min(0, preampDB) : 0
        let targetName = (speakerName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "当前音箱"

        var lines: [String] = []
        lines.append("AutoEQ 音箱声学体检与十段 EQ 参数")
        lines.append("设备：\(targetName)")
        if let report {
            let summary = AcousticSummary(report: report, verification: verification)
            lines.append("诊断：[\(summary.ratingLabel)] \(summary.headline)")
            if let verification {
                lines.append(String(format: "复测：%.1f → %.1f dB（共同稳定 %d 段平均绝对偏差）",
                                    verification.beforeDB, verification.afterDB, verification.included.count))
            }
        }
        lines.append(String(format: "建议前级衰减 (Preamp)：%.1f dB", safePreamp))
        lines.append("")
        lines.append("【十段图示 EQ（可直接抄入音箱 App / 车载 / 播放器）】")
        for i in bands.indices {
            let label = bands[i] >= 1000 ? "\(Int(bands[i] / 1000)) kHz" : "\(Int(bands[i])) Hz"
            let skipped = report.map { i < $0.trusted.count && !$0.trusted[i] } ?? false
            let suffix = skipped ? "（信号不足，保持 0）" : ""
            lines.append(String(format: "%@: %+.1f dB%@", label, safeGains[i], suffix))
        }
        lines.append("")
        lines.append("【Equalizer APO / 参量 EQ 参考】")
        lines.append(String(format: "Preamp: %.1f dB", safePreamp))
        for i in bands.indices where abs(safeGains[i]) >= 0.05 {
            lines.append(String(format: "Filter %d: ON PK Fc %d Hz Gain %+.1f dB Q 1.41",
                                i + 1, Int(bands[i]), safeGains[i]))
        }
        lines.append("")
        lines.append("注：iPhone 内置麦克风未经单独标定，结果用于相对音色参考。")
        return lines.joined(separator: "\n")
    }
}
