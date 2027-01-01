import SwiftUI
import Charts
import UIKit
import UniformTypeIdentifiers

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
    var repeatability: SpeakerTake.Repeatability? = nil
    var onApplyRefinement: (() -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var copied = false
    @State private var showMeasured = true
    @State private var showTarget = true
    @State private var showPredicted = true
    @State private var showVerified = true
    @State private var frozenSnapshot: MeasurementSnapshotExport?
    @State private var showingSnapshotExporter = false
    @State private var snapshotFeedback: MeasurementSnapshotFeedback?

    private var bands: [Double] { SpeakerProbe.bands }
    private var pointCount: Int { max(1, spatial?.pointCount ?? 1) }
    private var isMultiPoint: Bool { pointCount > 1 }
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
        AcousticSummary(report: report,
                        verification: verification,
                        predictedDB: effectivePredicted,
                        spatial: spatial,
                        repeatability: repeatability)
    }
    private var exportString: String {
        AcousticSummary.exportText(gains: effectiveGains,
                                   preampDB: effectivePreamp,
                                   speakerName: speakerName,
                                   report: report,
                                   verification: verification,
                                   predictedDB: effectivePredicted,
                                   spatial: spatial,
                                   profile: profile,
                                   repeatability: repeatability)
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
        var s = isMultiPoint
            ? "\(pointCount) 点区域平均十段相对频响，以中频为基准。"
            : "十段相对频响，以中频为基准。"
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
            } else if let repSummary = diagnosis.repeatabilitySummary {
                repeatabilityOnlyBanner(repSummary)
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
        .fileExporter(
            isPresented: $showingSnapshotExporter,
            document: frozenSnapshot?.document,
            contentTypes: [.json],
            defaultFilename: MeasurementSnapshotFeedback.defaultFilename
        ) { result in
            let completed = frozenSnapshot
            frozenSnapshot = nil
            snapshotFeedback = MeasurementSnapshotFeedback.from(result: result, snapshot: completed)
        } onCancellation: {
            frozenSnapshot = nil
            snapshotFeedback = .cancelled
        }
        .onChange(of: snapshotJSON) { _, _ in
            if !showingSnapshotExporter {
                snapshotFeedback = nil
            }
        }
    }

    private var layerToggleBar: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 116), spacing: 8)], spacing: 8) {
            layerChip(title: isMultiPoint ? "区域初测" : "实测", color: StudioTheme.accent, active: $showMeasured)
            layerChip(title: "目标", color: StudioTheme.amber, active: $showTarget)
            layerChip(title: isMultiPoint ? "区域预估" : "预估", color: .white.opacity(0.85), active: $showPredicted)
            if verification != nil {
                layerChip(title: "主听位复测", color: StudioTheme.sky, active: $showVerified)
            }
        }
        .padding(.vertical, 2)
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
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 44)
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

    private func verificationBanner(_ verification: Verification) -> some View {
        let guidance = AcousticSummary.verificationGuidance(
            for: verification,
            pointCount: pointCount
        )
        let titleText = "主听位复测 · 平均绝对误差（MAE）"
        return VStack(alignment: .leading, spacing: 6) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    Text(titleText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(StudioTheme.sky)
                        .fixedSize(horizontal: false, vertical: true)
                    verificationBadge(guidance, allowWrap: true)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 8) {
                        Text(titleText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(StudioTheme.sky)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        verificationBadge(guidance, allowWrap: false)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(titleText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(StudioTheme.sky)
                            .fixedSize(horizontal: false, vertical: true)
                        verificationBadge(guidance, allowWrap: true)
                    }
                }
            }

            Text(String(format: "%.1f → %.1f dB", verification.beforeDB, verification.afterDB))
                .font(.title3.bold().monospacedDigit())
                .fixedSize(horizontal: false, vertical: true)

            Text(String(format: "主听位均方根误差（RMS）：%.2f → %.2f dB",
                        verification.beforeRMS, verification.afterRMS))
                .font(.caption.monospacedDigit())
                .foregroundStyle(StudioTheme.sky)
                .fixedSize(horizontal: false, vertical: true)

            if let rep = verification.repeatability {
                Divider().overlay(StudioTheme.divider)
                if rep.hasSufficientBands,
                   let repeatRMS = rep.repeatRMS,
                   let improvementRMS = rep.improvementRMS {
                    Text("同位原声对照 · 三者共同可信 \(rep.included.count)/\(SpeakerProbe.bands.count) 段")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(StudioTheme.sky)
                        .fixedSize(horizontal: false, vertical: true)
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(format: "原声波动 RMS：%.2f dB", repeatRMS))
                            Text(String(format: "同交集改善幅度：%+.2f dB", improvementRMS))
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 12) {
                                Text(String(format: "原声波动 RMS：%.2f dB", repeatRMS))
                                Text(String(format: "同交集改善幅度：%+.2f dB", improvementRMS))
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(format: "原声波动 RMS：%.2f dB", repeatRMS))
                                Text(String(format: "同交集改善幅度：%+.2f dB", improvementRMS))
                            }
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("同位原声对照 · 三者共同可信 \(rep.included.count)/\(SpeakerProbe.bands.count) 段（不足 6 段，证据不足）")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(StudioTheme.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let repeatNote = guidance.repeatNote {
                    Text(repeatNote)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text(guidance.scopeNote)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("下一步：\(guidance.nextStep)")
                .font(.caption)
                .foregroundStyle(guidance.status == .improved ? StudioTheme.accent : StudioTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioTheme.sky.opacity(0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(StudioTheme.sky.opacity(0.28), lineWidth: 0.8)
                .allowsHitTesting(false)
        )
    }

    @ViewBuilder
    private func verificationBadge(_ guidance: AcousticSummary.VerificationGuidance, allowWrap: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: allowWrap ? 10 : 999, style: .continuous)
        let label = Text(guidance.badgeText)
            .font(.caption2.bold().monospacedDigit())
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: !allowWrap, vertical: true)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)

        switch guidance.status {
        case .improved:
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
        case .divergent, .worsened, .withinRepeatNoise, .insufficientEvidence:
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

    private func repeatabilityOnlyBanner(_ repSummary: AcousticSummary.RepeatabilitySummary) -> some View {
        let titleText = "主听位原声重复波动"
        func statusBadge(allowWrap: Bool) -> some View {
            let shape = RoundedRectangle(cornerRadius: allowWrap ? 10 : 999, style: .continuous)
            return Text("待带 EQ 复测")
                .font(.caption2.bold())
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: !allowWrap, vertical: true)
                .foregroundStyle(StudioTheme.muted)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(StudioTheme.field, in: shape)
                .overlay(
                    shape
                        .strokeBorder(StudioTheme.divider, lineWidth: 0.8)
                        .allowsHitTesting(false)
                )
        }

        return VStack(alignment: .leading, spacing: 6) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    Text(titleText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(StudioTheme.sky)
                        .fixedSize(horizontal: false, vertical: true)
                    statusBadge(allowWrap: true)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 8) {
                        Text(titleText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(StudioTheme.sky)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        statusBadge(allowWrap: false)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(titleText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(StudioTheme.sky)
                            .fixedSize(horizontal: false, vertical: true)
                        statusBadge(allowWrap: true)
                    }
                }
            }

            Text(String(format: "同位原声波动 RMS：%.2f dB", repSummary.repeatRMSDB))
                .font(.title3.bold().monospacedDigit())
                .fixedSize(horizontal: false, vertical: true)

            Text("两次原声共同可信：\(repSummary.commonBandCount)/\(repSummary.totalBandCount) 段")
                .font(.caption.monospacedDigit())
                .foregroundStyle(StudioTheme.sky)
                .fixedSize(horizontal: false, vertical: true)

            Text(repSummary.scopeNote)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("下一步：\(repSummary.nextStep)")
                .font(.caption)
                .foregroundStyle(StudioTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioTheme.sky.opacity(0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(StudioTheme.sky.opacity(0.28), lineWidth: 0.8)
                .allowsHitTesting(false)
        )
    }

    private var bandMetricsCaption: String {
        if verification != nil {
            return isMultiPoint
                ? "分段 RMS（dB）：主听位复测前→后（蓝，共同可信段）；区域为 \(pointCount) 点平均初测→预估"
                : "分段 RMS（dB）：主听位复测前→后（共同可信段）"
        }
        return isMultiPoint
            ? "分段 RMS（dB）：\(pointCount) 点区域平均初测→预估"
            : "分段 RMS（dB）：初测→预估"
    }

    private var bandMetricsGrid: some View {
        let cols = dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible()), GridItem(.flexible())]
            : [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
        return VStack(alignment: .leading, spacing: 6) {
            Text(bandMetricsCaption)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            LazyVGrid(columns: cols, spacing: 8) {
                ForEach(diagnosis.bandMetrics) { m in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(m.title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        Text(m.range).font(.caption2.monospacedDigit()).foregroundStyle(.secondary.opacity(0.72))
                        if verification != nil {
                            if let before = m.verifiedBeforeRMS, let ver = m.verifiedRMS {
                                Text(String(format: "%.1f→%.1f", before, ver))
                                    .font(.caption.bold().monospacedDigit())
                                    .foregroundStyle(StudioTheme.sky)
                            } else {
                                Text("—")
                                    .font(.caption.bold().monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if isMultiPoint, let orig = m.originalRMS {
                                if let pred = m.predictedRMS {
                                    Text(String(format: "区域 %.1f→%.1f", orig, pred))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text(String(format: "区域 %.1f", orig))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } else if let orig = m.originalRMS {
                            if let pred = m.predictedRMS {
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
    }

    private var diagnosisBox: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    ratingBadge
                    Text(diagnosis.headline)
                        .font(.subheadline.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 6) {
                    ratingBadge
                    Text(diagnosis.headline)
                        .font(.subheadline.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !diagnosis.tips.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(diagnosis.tips, id: \.self) { tip in
                        Text("· \(tip)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let proposal = residualProposal, let onApplyRefinement {
                if !isMultiPoint {
                    VStack(alignment: .leading, spacing: 8) {
                        let changes = proposal.changedBands.prefix(4).map {
                            String(format: "%@ %+.1f dB", hzText($0.hz), $0.deltaDB)
                        }.joined(separator: " · ")
                        Text(String(format: "主听位复测残差微调建议（预估 RMS %.2f → %.2f dB）：%@",
                                    proposal.currentRMS, proposal.predictedRMS, changes))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(StudioTheme.accent)
                            .fixedSize(horizontal: false, vertical: true)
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
                            .allowsHitTesting(false)
                    )
                } else {
                    Text("多点方案暂不提供单点残差自动微调，以免主听位数据覆盖其余测点与抵消保护。")
                        .font(.caption2)
                        .foregroundStyle(StudioTheme.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if snapshotJSON != nil {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        beginSnapshotExport()
                    } label: {
                        Label("保存电脑对比快照", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.sky, active: true))
                    .disabled(showingSnapshotExporter)

                    Text("保存匿名 AutoEQ-Mobile.json 供电脑端对比；仅记录十段相对响应，不含原始录音与设备标识，不是可恢复的工程。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 2)
            }
            if let snapshotFeedback {
                Text(snapshotFeedback.text)
                    .font(.caption)
                    .foregroundStyle(snapshotFeedback.tint)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(StudioTheme.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(snapshotFeedback.tint.opacity(0.45), lineWidth: 0.8)
                            .allowsHitTesting(false)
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
                .disabled(showingSnapshotExporter)

                if let snapshotJSON {
                    ShareLink(item: snapshotJSON) {
                        Label("快照 JSON", systemImage: "curlybraces")
                    }
                    .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.sky))
                    .disabled(showingSnapshotExporter)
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
                .allowsHitTesting(false)
        )
    }

    @MainActor
    private func beginSnapshotExport() {
        guard !showingSnapshotExporter else { return }
        if Self.hasActiveModalPresentation() {
            snapshotFeedback = .failed("已有其他文件窗口或弹窗正在打开，请先关闭后再保存。")
            return
        }
        guard let frozen = MeasurementSnapshotExport.make(
            report: report,
            gains: effectiveGains,
            preampDB: effectivePreamp,
            profile: profile,
            pointCount: spatial?.pointCount ?? 1,
            predictedDB: effectivePredicted,
            verification: verification
        ) else {
            snapshotFeedback = .failed("当前测量数据无效，无法生成快照。")
            return
        }
        snapshotFeedback = nil
        frozenSnapshot = frozen
        showingSnapshotExporter = true
    }

    @MainActor
    private static func hasActiveModalPresentation() -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
        return windows.contains { $0.isKeyWindow && $0.rootViewController?.presentedViewController != nil }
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

    private struct ChartSegment: Identifiable {
        let id: Int
        let indices: [Int]
    }

    /// 将可信频段索引按连续区间分段，避免折线跨过不可信缺口相连。
    static func contiguousSegments(for indices: [Int]) -> [[Int]] {
        let sorted = indices.sorted()
        var segments: [[Int]] = []
        var current: [Int] = []
        for idx in sorted {
            if let last = current.last, idx != last + 1 {
                segments.append(current)
                current = [idx]
            } else {
                current.append(idx)
            }
        }
        if !current.isEmpty {
            segments.append(current)
        }
        return segments
    }

    private var chart: some View {
        let trustedIndices = (0..<count).filter { report.trusted[$0] }
        let verifiedIndices = (0..<count).filter { verification?.included.contains($0) == true }
        let measuredSegments = Self.contiguousSegments(for: trustedIndices)
            .filter { $0.count >= 2 }
            .enumerated()
            .map { ChartSegment(id: $0.offset, indices: $0.element) }
        let verifiedSegments = Self.contiguousSegments(for: verifiedIndices)
            .filter { $0.count >= 2 }
            .enumerated()
            .map { ChartSegment(id: $0.offset, indices: $0.element) }
        return Chart {
            RuleMark(y: .value("基准", 0))
                .foregroundStyle(.white.opacity(0.22))
                .lineStyle(StrokeStyle(lineWidth: 0.9, dash: [4, 4]))

            if showMeasured {
                ForEach(measuredSegments) { seg in
                    ForEach(seg.indices, id: \.self) { i in
                        AreaMark(
                            x: .value("频率", log2(bands[i])),
                            yStart: .value("基准", 0.0),
                            yEnd: .value("实测", report.relativeDB[i]),
                            series: .value("系列", "实测面-\(seg.id)")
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
                    ForEach(seg.indices, id: \.self) { i in
                        LineMark(
                            x: .value("频率", log2(bands[i])),
                            y: .value("实测", report.relativeDB[i]),
                            series: .value("系列", "实测线-\(seg.id)")
                        )
                        .interpolationMethod(.catmullRom)
                        .foregroundStyle(StudioTheme.accent)
                        .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                    }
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
                ForEach(measuredSegments) { seg in
                    ForEach(seg.indices, id: \.self) { i in
                        if effectivePredicted.indices.contains(i) {
                            LineMark(
                                x: .value("频率", log2(bands[i])),
                                y: .value("预估", effectivePredicted[i]),
                                series: .value("系列", "预估线-\(seg.id)")
                            )
                            .interpolationMethod(.catmullRom)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                        }
                    }
                }
            }

            if showVerified, let verification {
                ForEach(verifiedSegments) { seg in
                    if isMultiPoint {
                        ForEach(seg.indices, id: \.self) { i in
                            LineMark(
                                x: .value("频率", log2(bands[i])),
                                y: .value("主位前", verification.reference.report.relativeDB[i]),
                                series: .value("系列", "主位前-\(seg.id)")
                            )
                            .interpolationMethod(.catmullRom)
                            .foregroundStyle(StudioTheme.sky.opacity(0.55))
                            .lineStyle(StrokeStyle(lineWidth: 1.4, dash: [3, 3]))
                        }
                    }
                    ForEach(seg.indices, id: \.self) { i in
                        LineMark(
                            x: .value("频率", log2(bands[i])),
                            y: .value("复测", verification.measured.report.relativeDB[i]),
                            series: .value("系列", "复测线-\(seg.id)")
                        )
                        .interpolationMethod(.catmullRom)
                        .foregroundStyle(StudioTheme.sky)
                        .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round))
                    }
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
                    if isMultiPoint {
                        PointMark(x: .value("频率", x), y: .value("主位前", verification.reference.report.relativeDB[i]))
                            .foregroundStyle(StudioTheme.sky.opacity(0.65))
                            .symbol(.circle)
                            .symbolSize(24)
                    }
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
        VStack(alignment: .leading, spacing: 6) {
            if isMultiPoint {
                Text(verification != nil
                     ? "区域列与增益为 \(pointCount) 点空间平均；主位前/复测仅为主听位共同可信频段。"
                     : "区域列与增益为 \(pointCount) 点空间平均。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                tableGrid.frame(maxWidth: .infinity)
                ScrollView(.horizontal, showsIndicators: true) {
                    tableGrid.fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }

    private var tableGrid: some View {
        Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("频率").gridColumnAlignment(.leading)
                Text(isMultiPoint ? "区域" : "实测")
                Text("目标")
                Text(isMultiPoint ? "区域预估" : "预估")
                if verification != nil {
                    if isMultiPoint {
                        Text("主位前")
                    }
                    Text(isMultiPoint ? "主位复测" : "复测")
                }
                Text("增益")
            }.font(.caption.bold()).foregroundStyle(.secondary)
            Divider().overlay(.white.opacity(0.12))
            ForEach(0..<count, id: \.self) { i in
                let trusted = report.trusted[i]
                let protected = spatial?.nullProtected.indices.contains(i) == true && spatial?.nullProtected[i] == true
                let inVerification = verification?.included.contains(i) == true
                GridRow {
                    Text(hzText(bands[i]))
                    Text(trusted ? db(report.relativeDB[i]) : "—")
                    Text(db(report.targetDB[i]))
                    Text(trusted && effectivePredicted.indices.contains(i) ? db(effectivePredicted[i]) : "—")
                        .foregroundStyle(.secondary)
                    if let verification {
                        if isMultiPoint {
                            Text(inVerification ? db(verification.reference.report.relativeDB[i]) : "—")
                                .foregroundStyle(StudioTheme.sky.opacity(0.8))
                        }
                        Text(inVerification ? db(verification.measured.report.relativeDB[i]) : "—")
                            .foregroundStyle(StudioTheme.sky)
                    }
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

struct MeasurementSnapshotDocument: FileDocument, Equatable, Sendable {
    static var readableContentTypes: [UTType] { [.json] }
    static var writableContentTypes: [UTType] { [.json] }

    let text: String

    init(text: String) {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let decoded = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        text = decoded
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

struct MeasurementSnapshotExport: Equatable, Sendable {
    let jsonText: String
    let includesVerification: Bool
    let document: MeasurementSnapshotDocument

    init(jsonText: String, includesVerification: Bool) {
        self.jsonText = jsonText
        self.includesVerification = includesVerification
        self.document = MeasurementSnapshotDocument(text: jsonText)
    }

    static func make(report: SpeakerProbe.Report,
                     gains: [Float],
                     preampDB: Float,
                     profile: TargetProfile = .default,
                     pointCount: Int = 1,
                     predictedDB: [Double]? = nil,
                     verification: Verification? = nil) -> MeasurementSnapshotExport? {
        guard let json = AcousticSummary.exportSnapshotJSON(
            report: report,
            gains: gains,
            preampDB: preampDB,
            profile: profile,
            pointCount: pointCount,
            predictedDB: predictedDB,
            verification: verification
        ) else { return nil }
        return MeasurementSnapshotExport(jsonText: json, includesVerification: verification != nil)
    }
}

enum MeasurementSnapshotFeedback: Equatable, Sendable {
    case saved(fileName: String, includesVerification: Bool)
    case cancelled
    case failed(String)

    static let defaultFilename = "AutoEQ-Mobile.json"

    static func from(result: Result<URL, Error>, snapshot: MeasurementSnapshotExport?) -> MeasurementSnapshotFeedback {
        switch result {
        case .success(let url):
            guard let snapshot else {
                return .failed("快照状态已失效，请重新保存。")
            }
            let fileName = url.lastPathComponent.isEmpty ? defaultFilename : url.lastPathComponent
            return .saved(fileName: fileName, includesVerification: snapshot.includesVerification)
        case .failure(let error):
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError {
                return .cancelled
            }
            let desc = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(desc.isEmpty ? "请检查存储位置后重试。" : desc)
        }
    }

    var text: String {
        switch self {
        case .saved(let fileName, let includesVerification):
            let scope = includesVerification ? "含初测与主听位复测十段相对响应" : "含十段相对响应"
            return "已保存 \(fileName)（\(scope)，匿名快照）。可在电脑端对比查看，不含原始录音或设备标识，不是可恢复的工程。"
        case .cancelled:
            return "已取消保存电脑对比快照，未写入文件。"
        case .failed(let message):
            return "保存快照失败：\(message)"
        }
    }

    var tint: Color {
        switch self {
        case .saved:
            return StudioTheme.accent
        case .cancelled:
            return StudioTheme.muted
        case .failed:
            return StudioTheme.amber
        }
    }
}
