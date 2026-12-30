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
    @State private var showMeasured = true
    @State private var showTarget = true
    @State private var showPredicted = true
    @State private var showVerified = true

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
    private var snapshotJSON: String? {
        AcousticSummary.exportSnapshotJSON(report: report,
                                           gains: effectiveGains,
                                           preampDB: effectivePreamp,
                                           profile: profile,
                                           pointCount: spatial?.pointCount ?? 1,
                                           predictedDB: effectivePredicted,
                                           verification: verification)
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
        let pts = spatial?.pointCount ?? 1
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                StudioCardHeader(
                    title: "声学频响分析",
                    systemImage: "chart.xyaxis.line",
                    telemetry: "\(pts) 点 · \(profile.slope.shortLabel)"
                )
                Text("22 Hz–20 kHz 对数正弦扫频分析 · 500 Hz–2 kHz 均值作 0 dB 基准")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            chart
                .frame(height: 186)
                .padding(.horizontal, 10)
                .padding(.vertical, 12)
                .background(StudioTheme.plotWell, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(.white.opacity(0.10), lineWidth: 0.8)
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("频响分析图")
                .accessibilityValue(accessibilitySummary)

            layerToggleBar

            if let verification {
                verificationBanner(verification)
            }

            bandMetricsGrid
            diagnosisBox

            if !skipped.isEmpty {
                Label("信号不足或不稳定，以下频段保持 0 dB：\(skipped.map { hzText(bands[$0]) }.joined(separator: "、"))",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.amber)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(StudioTheme.amber.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            DisclosureGroup("查看十段频响与增益明细") {
                grid.padding(.top, 8)
            }
            .font(.subheadline.weight(.medium))
            .tint(StudioTheme.accent)
        }
        .padding(16)
        .studioGlassCard()
        .accessibilityElement(children: .contain)
    }

    private var layerToggleBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                layerChip(title: "实测", color: StudioTheme.accent, active: $showMeasured)
                layerChip(title: "目标", color: StudioTheme.amber, active: $showTarget)
                layerChip(title: "预估", color: .white.opacity(0.85), active: $showPredicted)
                if verification != nil {
                    layerChip(title: "复测", color: StudioTheme.sky, active: $showVerified)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func layerChip(title: String, color: Color, active: Binding<Bool>) -> some View {
        Button {
            active.wrappedValue.toggle()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(active.wrappedValue ? color : Color.white.opacity(0.24))
                    .frame(width: 7, height: 7)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(active.wrappedValue ? Color.primary : Color.secondary)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 38)
            .background(active.wrappedValue ? color.opacity(0.16) : Color.white.opacity(0.06), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(active.wrappedValue ? color.opacity(0.50) : .white.opacity(0.12), lineWidth: 0.8)
                    .allowsHitTesting(false)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(StudioInstantTapButtonStyle())
        .accessibilityAddTraits(active.wrappedValue ? .isSelected : [])
    }

    private enum VerificationOutcome {
        case reduced(String)
        case unchanged
        case worsened(String)

        var text: String {
            switch self {
            case .reduced(let label): label
            case .unchanged: "偏差无明显改善"
            case .worsened(let label): label
            }
        }
    }

    private func verificationOutcome(for verification: Verification) -> VerificationOutcome {
        let before = verification.beforeDB
        let after = verification.afterDB
        guard before.isFinite, after.isFinite else { return .unchanged }
        let delta = before - after
        if delta >= 0.3 {
            if before >= 0.5 {
                let pct = Int(((delta / before) * 100).rounded())
                if pct >= 1 {
                    return .reduced("偏差降低 \(min(pct, 100))%")
                }
            }
            return .reduced(String(format: "偏差降低 %.1f dB", delta))
        }
        if delta > -0.2 {
            return .unchanged
        }
        return .worsened(String(format: "偏差增大 +%.1f dB", -delta))
    }

    private func verificationBanner(_ verification: Verification) -> some View {
        let outcome = verificationOutcome(for: verification)
        let titleText = "平均绝对误差（MAE）"
        return VStack(alignment: .leading, spacing: 6) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    Text(titleText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(StudioTheme.sky)
                        .fixedSize(horizontal: false, vertical: true)
                    verificationBadge(outcome, allowWrap: true)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 8) {
                        Text(titleText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(StudioTheme.sky)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        verificationBadge(outcome, allowWrap: false)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(titleText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(StudioTheme.sky)
                            .fixedSize(horizontal: false, vertical: true)
                        verificationBadge(outcome, allowWrap: true)
                    }
                }
            }

            Text(String(format: "%.1f → %.1f dB", verification.beforeDB, verification.afterDB))
                .font(.title3.bold().monospacedDigit())
                .fixedSize(horizontal: false, vertical: true)

            Text(String(format: "均方根误差（RMS）：%.2f → %.2f dB",
                        verification.beforeRMS, verification.afterRMS))
                .font(.caption.monospacedDigit())
                .foregroundStyle(StudioTheme.sky)
                .fixedSize(horizontal: false, vertical: true)

            Text("对比初测与复测共同稳定的 \(verification.included.count) 个频段相对目标曲线的偏差；数值越小越接近目标，仅反映频响贴合度而非音质评分。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioTheme.sky.opacity(0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(StudioTheme.sky.opacity(0.28), lineWidth: 0.8)
        )
    }

    @ViewBuilder
    private func verificationBadge(_ outcome: VerificationOutcome, allowWrap: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: allowWrap ? 10 : 999, style: .continuous)
        let label = Text(outcome.text)
            .font(.caption2.bold().monospacedDigit())
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: !allowWrap, vertical: true)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)

        switch outcome {
        case .reduced:
            label
                .foregroundStyle(StudioTheme.inkOnAccent)
                .background(StudioTheme.accent, in: shape)
        case .unchanged:
            label
                .foregroundStyle(StudioTheme.muted)
                .background(StudioTheme.field, in: shape)
                .overlay(
                    shape
                        .strokeBorder(StudioTheme.divider, lineWidth: 0.8)
                        .allowsHitTesting(false)
                )
        case .worsened:
            label
                .foregroundStyle(StudioTheme.amber)
                .background(StudioTheme.amber.opacity(0.14), in: shape)
                .overlay(
                    shape
                        .strokeBorder(StudioTheme.amber.opacity(0.45), lineWidth: 0.8)
                        .allowsHitTesting(false)
                )
        }
    }

    private var bandMetricsGrid: some View {
        let cols = dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible()), GridItem(.flexible())]
            : [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
        return LazyVGrid(columns: cols, spacing: 8) {
            ForEach(diagnosis.bandMetrics) { m in
                VStack(alignment: .leading, spacing: 3) {
                    Text(m.title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Text(m.range).font(.caption2.monospacedDigit()).foregroundStyle(.secondary.opacity(0.72))
                    if let orig = m.originalRMS {
                        if let ver = m.verifiedRMS {
                            Text(String(format: "%.1f→%.1f", orig, ver))
                                .font(.caption.bold().monospacedDigit())
                                .foregroundStyle(StudioTheme.sky)
                        } else if let pred = m.predictedRMS {
                            Text(String(format: "%.1f→%.1f", orig, pred))
                                .font(.caption.bold().monospacedDigit())
                                .foregroundStyle(StudioTheme.accent)
                        } else {
                            Text(String(format: "%.1f dB", orig))
                                .font(.caption.bold().monospacedDigit())
                        }
                    } else {
                        Text("—").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.20), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 0.7)
                )
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var diagnosisBox: some View {
        VStack(alignment: .leading, spacing: 10) {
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
            VStack(alignment: .leading, spacing: 4) {
                ForEach(diagnosis.tips, id: \.self) { tip in
                    Text("· \(tip)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let proposal = residualProposal, let onApplyRefinement {
                VStack(alignment: .leading, spacing: 8) {
                    let changes = proposal.changedBands.prefix(4).map {
                        String(format: "%@ %+.1f dB", hzText($0.hz), $0.deltaDB)
                    }.joined(separator: " · ")
                    Text(String(format: "复测残差微调建议（预估 RMS %.2f → %.2f dB）：%@",
                                proposal.currentRMS, proposal.predictedRMS, changes))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(StudioTheme.accent)
                    Button {
                        onApplyRefinement()
                    } label: {
                        Label("应用复测残差微调", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(StudioPrimaryButtonStyle())
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(StudioTheme.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(StudioTheme.accent.opacity(0.28), lineWidth: 0.8)
                )
            }
            AdaptiveActionRow(spacing: 8) {
                Button {
                    UIPasteboard.general.string = exportString
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        copied = false
                    }
                } label: {
                    Label(copied ? "已复制参数" : "复制 EQ",
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(StudioGlassButtonStyle(active: copied))

                ShareLink(item: exportString) {
                    Label("分享报告", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(StudioGlassButtonStyle())

                if let snapshotJSON {
                    ShareLink(item: snapshotJSON) {
                        Label("快照 JSON", systemImage: "curlybraces")
                    }
                    .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.sky))
                }
            }
            .padding(.top, 2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.08), lineWidth: 0.7)
        )
    }

    private var ratingBadge: some View {
        Text(diagnosis.ratingLabel)
            .font(.caption.bold())
            .foregroundStyle(StudioTheme.accent)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(StudioTheme.accent.opacity(0.16), in: Capsule())
            .overlay(Capsule().strokeBorder(StudioTheme.accent.opacity(0.35), lineWidth: 0.7))
            .fixedSize(horizontal: true, vertical: false)
    }

    private var chart: some View {
        let trustedIndices = (0..<count).filter { report.trusted[$0] }
        let verifiedIndices = (0..<count).filter { verification?.included.contains($0) == true }
        return Chart {
            RuleMark(y: .value("基准", 0))
                .foregroundStyle(.white.opacity(0.22))
                .lineStyle(StrokeStyle(lineWidth: 0.9, dash: [4, 4]))

            if showMeasured {
                ForEach(trustedIndices, id: \.self) { i in
                    AreaMark(
                        x: .value("频率", log2(bands[i])),
                        yStart: .value("基准", 0.0),
                        yEnd: .value("实测", report.relativeDB[i]),
                        series: .value("系列", "实测面")
                    )
                    .interpolationMethod(.catmullRom)
                    .foregroundStyle(
                        LinearGradient(
                            colors: [StudioTheme.accent.opacity(0.24), StudioTheme.accent.opacity(0.03)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
                ForEach(trustedIndices, id: \.self) { i in
                    LineMark(
                        x: .value("频率", log2(bands[i])),
                        y: .value("实测", report.relativeDB[i]),
                        series: .value("系列", "实测线")
                    )
                    .interpolationMethod(.catmullRom)
                    .foregroundStyle(StudioTheme.accent)
                    .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                }
            }

            if showTarget {
                ForEach(0..<count, id: \.self) { i in
                    LineMark(
                        x: .value("频率", log2(bands[i])),
                        y: .value("目标", report.targetDB[i]),
                        series: .value("系列", "目标线")
                    )
                    .foregroundStyle(StudioTheme.amber.opacity(0.85))
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                }
            }

            if showPredicted {
                ForEach(trustedIndices, id: \.self) { i in
                    if effectivePredicted.indices.contains(i) {
                        LineMark(
                            x: .value("频率", log2(bands[i])),
                            y: .value("预估", effectivePredicted[i]),
                            series: .value("系列", "预估线")
                        )
                        .interpolationMethod(.catmullRom)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    }
                }
            }

            if showVerified, let verification {
                ForEach(verifiedIndices, id: \.self) { i in
                    LineMark(
                        x: .value("频率", log2(bands[i])),
                        y: .value("复测", verification.measured.report.relativeDB[i]),
                        series: .value("系列", "复测线")
                    )
                    .interpolationMethod(.catmullRom)
                    .foregroundStyle(StudioTheme.sky)
                    .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round))
                }
            }

            ForEach(0..<count, id: \.self) { i in
                let x = log2(bands[i])
                if showTarget {
                    PointMark(x: .value("频率", x), y: .value("目标", report.targetDB[i]))
                        .foregroundStyle(StudioTheme.amber)
                        .symbol(.diamond)
                        .symbolSize(40)
                }
                if showMeasured && report.trusted[i] {
                    PointMark(x: .value("频率", x), y: .value("实测", report.relativeDB[i]))
                        .foregroundStyle(StudioTheme.accent)
                        .symbolSize(58)
                }
                if showVerified, let verification, verification.included.contains(i) {
                    PointMark(x: .value("频率", x), y: .value("复测", verification.measured.report.relativeDB[i]))
                        .foregroundStyle(StudioTheme.sky)
                        .symbol(.square)
                        .symbolSize(26)
                }
            }
        }
        .chartXScale(domain: log2(31.0) - 0.45 ... log2(16000.0) + 0.85)
        .chartYAxis {
            AxisMarks(position: .trailing) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(.white.opacity(0.10))
                AxisValueLabel()
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .chartXAxis {
            AxisMarks(values: [31.0, 125, 500, 2000, 8000, 16000].map { log2($0) }) { v in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(.white.opacity(0.10))
                AxisValueLabel(anchor: .top) {
                    if let x = v.as(Double.self) {
                        let hz = Int(pow(2.0, x).rounded())
                        Text(hz >= 1000 ? "\(hz / 1000)k" : "\(hz)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
            }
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
            Divider().overlay(.white.opacity(0.12))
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
                        .foregroundStyle(trusted ? StudioTheme.accent : StudioTheme.amber)
                }
                .font(.caption.monospacedDigit())
                .accessibilityElement(children: .combine)
            }
        }
        .lineLimit(1)
    }
}
