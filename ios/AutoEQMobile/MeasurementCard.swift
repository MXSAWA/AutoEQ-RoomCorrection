import SwiftUI
import Charts
import UIKit

struct MeasurementCard: View {
    let report: SpeakerProbe.Report
    let verification: Verification?
    var speakerName: String? = nil
    var preampDB: Float? = nil
    var predictedDB: [Double]? = nil
    var spatial: SpeakerProbe.SpatialReport? = nil
    var profile: TargetProfile = .default
    var currentGains: [Float]? = nil
    var residualProposal: Verification.ResidualProposal? = nil
    var onApplyRefinement: (() -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var copied = false

    private var bands: [Double] { SpeakerProbe.bands }
    private var count: Int {
        min(bands.count, report.relativeDB.count, report.targetDB.count, report.trusted.count, report.gains.count)
    }
    private var skipped: [Int] { (0..<count).filter { !report.trusted[$0] } }
    private var effectiveGains: [Float] { currentGains ?? report.gains }
    private var effectivePreamp: Float {
        preampDB ?? EQPlan(gains: effectiveGains, sampleRate: 48_000).preampDB
    }
    private var effectivePredicted: [Double] {
        predictedDB ?? EQPlan(gains: effectiveGains, sampleRate: 48_000).predictedRelativeDB(from: report)
    }
    private var diagnosis: AcousticSummary {
        AcousticSummary(report: report, verification: verification, predictedDB: effectivePredicted, spatial: spatial)
    }
    private var exportString: String {
        AcousticSummary.exportText(gains: effectiveGains,
                                   preampDB: effectivePreamp,
                                   speakerName: speakerName,
                                   report: report,
                                   verification: verification,
                                   predictedDB: effectivePredicted,
                                   spatial: spatial,
                                   profile: profile)
    }

    private func hzText(_ hz: Double) -> String {
        hz >= 1000 ? "\(Int(hz / 1000)) kHz" : "\(Int(hz)) Hz"
    }
    private func db(_ v: Double) -> String { String(format: "%+.1f dB", v) }

    private var accessibilitySummary: String {
        var s = "十段相对频响，以中频为基准。"
        let ok = (0..<count).filter { report.trusted[$0] }
        if let worst = ok.max(by: { abs(report.relativeDB[$0] - report.targetDB[$0]) < abs(report.relativeDB[$1] - report.targetDB[$1]) }) {
            let d = report.relativeDB[worst] - report.targetDB[worst]
            s += "最大偏差位于\(hzText(bands[worst]))，相差\(String(format: "%.1f", abs(d))) 分贝。"
        }
        if !skipped.isEmpty { s += "\(skipped.count) 个频段信号不足或不稳定，已保持零增益。" }
        return s
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) {
                        Label("声学测量结果", systemImage: "chart.xyaxis.line").font(.headline)
                        Spacer()
                        metaBadge
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Label("声学测量结果", systemImage: "chart.xyaxis.line").font(.headline)
                        metaBadge
                    }
                }
                Text("22 Hz–20 kHz 对数正弦扫频分析，以 500 Hz–2 kHz 均值作 0 dB 相对基准。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            chart
                .frame(height: 174)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("频响图")
                .accessibilityValue(accessibilitySummary)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    legendItems
                    Spacer()
                    Text("dB").foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 14) { legendItems }
                    Text("dB").foregroundStyle(.secondary)
                }
            }.font(.caption)

            if let verification {
                VStack(alignment: .leading, spacing: 4) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(String(format: "%.1f → %.1f dB", verification.beforeDB, verification.afterDB))
                                .font(.title3.bold().monospacedDigit())
                            Text(String(format: "RMS %.2f → %.2f dB", verification.beforeRMS, verification.afterRMS))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.cyan)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(format: "%.1f → %.1f dB", verification.beforeDB, verification.afterDB))
                                .font(.title3.bold().monospacedDigit())
                            Text(String(format: "RMS %.2f → %.2f dB", verification.beforeRMS, verification.afterRMS))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.cyan)
                        }
                    }
                    Text("初测 → 带 EQ 复测。仅统计两次共同稳定的 \(verification.included.count) 段相对目标误差，数值越小越接近目标。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            bandMetricsGrid
            diagnosisBox

            if !skipped.isEmpty {
                Label("信号不足或不稳定，以下频段保持 0 dB：\(skipped.map { hzText(bands[$0]) }.joined(separator: "、"))",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
            DisclosureGroup("查看十段明细") { grid.padding(.top, 6) }
                .font(.subheadline)
        }
        .padding(16)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(.white.opacity(0.08), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }

    private var metaBadge: some View {
        let pts = spatial?.pointCount ?? 1
        return Text("\(pts) 点 · \(profile.slope.shortLabel)")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.white.opacity(0.06), in: Capsule())
            .fixedSize(horizontal: true, vertical: false)
    }

    private var bandMetricsGrid: some View {
        let cols = dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible()), GridItem(.flexible())]
            : [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
        return LazyVGrid(columns: cols, spacing: 8) {
            ForEach(diagnosis.bandMetrics) { m in
                VStack(alignment: .leading, spacing: 3) {
                    Text(m.title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Text(m.range).font(.caption2.monospacedDigit()).foregroundStyle(.secondary.opacity(0.75))
                    if let orig = m.originalRMS {
                        if let ver = m.verifiedRMS {
                            Text(String(format: "%.1f→%.1f", orig, ver))
                                .font(.caption.bold().monospacedDigit())
                                .foregroundStyle(.cyan)
                        } else if let pred = m.predictedRMS {
                            Text(String(format: "%.1f→%.1f", orig, pred))
                                .font(.caption.bold().monospacedDigit())
                                .foregroundStyle(.primary)
                        } else {
                            Text(String(format: "%.1f dB", orig))
                                .font(.caption.bold().monospacedDigit())
                        }
                    } else {
                        Text("—").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var diagnosisBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    ratingBadge
                    Text(diagnosis.headline).font(.subheadline.weight(.medium))
                }
                VStack(alignment: .leading, spacing: 6) {
                    ratingBadge
                    Text(diagnosis.headline).font(.subheadline.weight(.medium))
                }
            }
            ForEach(diagnosis.tips, id: \.self) { tip in
                Text("· \(tip)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let proposal = residualProposal, let onApplyRefinement {
                VStack(alignment: .leading, spacing: 6) {
                    let changes = proposal.changedBands.prefix(4).map {
                        String(format: "%@ %+.1f dB", hzText($0.hz), $0.deltaDB)
                    }.joined(separator: " · ")
                    Text(String(format: "复测残差试调建议（预估 RMS %.2f → %.2f dB）：%@",
                                proposal.currentRMS, proposal.predictedRMS, changes))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.mint)
                    Button {
                        onApplyRefinement()
                    } label: {
                        Label("应用复测残差微调", systemImage: "wand.and.stars")
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.mint.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            AdaptiveActionRow {
                Button {
                    UIPasteboard.general.string = exportString
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        copied = false
                    }
                } label: {
                    Label(copied ? "已复制参数" : "复制 EQ 参数",
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                ShareLink(item: exportString) {
                    Label("分享测量报告", systemImage: "square.and.arrow.up")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
            }
            .buttonStyle(.bordered)
            .padding(.top, 2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var ratingBadge: some View {
        Text(diagnosis.ratingLabel)
            .font(.caption.bold())
            .foregroundStyle(.mint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.mint.opacity(0.16), in: Capsule())
            .fixedSize(horizontal: true, vertical: false)
    }

    private var chart: some View {
        let trustedIndices = (0..<count).filter { report.trusted[$0] }
        return Chart {
            ForEach(trustedIndices, id: \.self) { i in
                if effectivePredicted.indices.contains(i) {
                    LineMark(
                        x: .value("频率", log2(bands[i])),
                        y: .value("预估", effectivePredicted[i]),
                        series: .value("系列", "预估")
                    )
                    .foregroundStyle(.white.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1.4, dash: [4, 3]))
                }
            }
            ForEach(0..<count, id: \.self) { i in
                let x = log2(bands[i])
                PointMark(x: .value("频率", x), y: .value("目标", report.targetDB[i]))
                    .foregroundStyle(.orange).symbol(.diamond).symbolSize(28)
                if report.trusted[i] {
                    PointMark(x: .value("频率", x), y: .value("实测", report.relativeDB[i]))
                        .foregroundStyle(Color.mint).symbolSize(55)
                }
                if let verification, verification.included.contains(i) {
                    PointMark(x: .value("频率", x), y: .value("复测", verification.measured.report.relativeDB[i]))
                        .foregroundStyle(.cyan).symbol(.square).symbolSize(22)
                }
            }
            RuleMark(y: .value("基准", 0)).foregroundStyle(.secondary.opacity(0.4))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
        .chartXScale(domain: log2(31.0) - 0.3 ... log2(16000.0) + 0.3)
        .chartXAxis {
            AxisMarks(values: [31.0, 125, 500, 2000, 8000, 16000].map { log2($0) }) { v in
                AxisGridLine()
                AxisValueLabel {
                    if let x = v.as(Double.self) {
                        let hz = Int(pow(2.0, x).rounded())
                        Text(hz >= 1000 ? "\(hz / 1000)k" : "\(hz)").font(.caption2)
                    }
                }
            }
        }
    }

    @ViewBuilder private var legendItems: some View {
        Label("实测", systemImage: "circle.fill").foregroundStyle(.mint)
        Label("目标", systemImage: "diamond.fill").foregroundStyle(.orange)
        Label("预估", systemImage: "line.diagonal").foregroundStyle(.white.opacity(0.65))
        if verification != nil {
            Label("复测", systemImage: "square.fill").foregroundStyle(.cyan)
        }
    }

    private var grid: some View {
        ViewThatFits(in: .horizontal) {
            tableGrid.frame(maxWidth: .infinity)
            ScrollView(.horizontal, showsIndicators: true) {
                tableGrid.fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private var tableGrid: some View {
        Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("频率").gridColumnAlignment(.leading)
                Text("实测")
                Text("目标")
                Text("预估")
                Text("增益")
            }.font(.caption.bold()).foregroundStyle(.secondary)
            Divider()
            ForEach(0..<count, id: \.self) { i in
                let trusted = report.trusted[i]
                let protected = spatial?.nullProtected.indices.contains(i) == true && spatial?.nullProtected[i] == true
                GridRow {
                    Text(hzText(bands[i]))
                    Text(trusted ? db(report.relativeDB[i]) : "—")
                    Text(db(report.targetDB[i]))
                    Text(trusted && effectivePredicted.indices.contains(i) ? db(effectivePredicted[i]) : "—")
                        .foregroundStyle(.secondary)
                    Text(trusted ? (protected ? "\(db(Double(effectiveGains[i])))*" : db(Double(effectiveGains[i]))) : "跳过")
                        .foregroundStyle(trusted ? Color.mint : Color.orange)
                }
                .font(.caption.monospacedDigit())
                .accessibilityElement(children: .combine)
            }
        }
        .lineLimit(1)
    }
}
