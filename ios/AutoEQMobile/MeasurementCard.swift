import SwiftUI
import Charts
import UIKit

struct MeasurementCard: View {
    let report: SpeakerProbe.Report
    let verification: Verification?
    var speakerName: String? = nil
    var preampDB: Float? = nil

    @State private var copied = false

    private var bands: [Double] { SpeakerProbe.bands }
    private var count: Int {
        min(bands.count, report.relativeDB.count, report.targetDB.count, report.trusted.count, report.gains.count)
    }
    private var skipped: [Int] { (0..<count).filter { !report.trusted[$0] } }
    private var diagnosis: AcousticSummary { AcousticSummary(report: report, verification: verification) }
    private var exportString: String {
        let effectivePreamp = preampDB ?? EQPlan(gains: report.gains, sampleRate: 48_000).preampDB
        return AcousticSummary.exportText(gains: report.gains, preampDB: effectivePreamp,
                                          speakerName: speakerName, report: report, verification: verification)
    }

    private func hzText(_ hz: Double) -> String {
        hz >= 1000 ? "\(Int(hz / 1000)) kHz" : "\(Int(hz)) Hz"
    }
    private func db(_ v: Double) -> String { String(format: "%+.1f dB", v) }

    private var summary: String {
        var s = "十段相对响应，以中频为基准。"
        let ok = (0..<count).filter { report.trusted[$0] }
        if let worst = ok.max(by: { abs(report.relativeDB[$0] - report.targetDB[$0]) < abs(report.relativeDB[$1] - report.targetDB[$1]) }) {
            let d = report.relativeDB[worst] - report.targetDB[worst]
            s += "偏差最大在\(hzText(bands[worst]))，相差\(String(format: "%.1f", abs(d))) 分贝。"
        }
        if !skipped.isEmpty { s += "\(skipped.count) 个频段信号不足或不稳定，已跳过。" }
        return s
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Label("测量结果", systemImage: "chart.xyaxis.line").font(.headline)
                Text("每段取 3 个频点，500 Hz 至 2 kHz 的平均值为 0 dB。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            chart
                .frame(height: 170)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("频响图")
                .accessibilityValue(summary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    legendItems
                    Spacer()
                    Text("dB").foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    legendItems
                    Text("dB").foregroundStyle(.secondary)
                }
            }.font(.caption)
            if let verification {
                let count = verification.included.count
                Text(String(format: "%.1f → %.1f dB", verification.beforeDB, verification.afterDB))
                    .font(.title3.bold().monospacedDigit())
                Text("初测 → 带 EQ 复测。仅比较两次都稳定的 \(count) 段与目标之间的平均绝对偏差，越小越接近目标。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            diagnosisBox
            if !skipped.isEmpty {
                Label("信号不足或不稳定，以下频段未调整 \(skipped.map { hzText(bands[$0]) }.joined(separator: "、"))",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
            DisclosureGroup("查看十段建议") { grid.padding(.top, 6) }
                .font(.subheadline)
        }
        .padding(16)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .contain)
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
                    Label("分享体检与 EQ", systemImage: "square.and.arrow.up")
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
        Chart {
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
        Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                Text("频率").gridColumnAlignment(.leading)
                Text("初测")
                Text("目标")
                Text("建议增益")
            }.font(.caption.bold()).foregroundStyle(.secondary)
            Divider()
            ForEach(0..<count, id: \.self) { i in
                let trusted = report.trusted[i]
                GridRow {
                    Text(hzText(bands[i]))
                    Text(trusted ? db(report.relativeDB[i]) : "—")
                    Text(db(report.targetDB[i]))
                    Text(trusted ? db(Double(report.gains[i])) : "跳过")
                        .foregroundStyle(trusted ? Color.mint : Color.orange)
                }
                .font(.caption.monospacedDigit())
                .accessibilityElement(children: .combine)
            }
        }
        .lineLimit(1)
    }
}
