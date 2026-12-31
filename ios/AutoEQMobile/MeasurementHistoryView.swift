import SwiftUI

/// 测量历史「载入十段参数」二步确认会话：预览/取消不改动 player，仅在核对实时输出后经 `LocalPlayer.loadPreset` 应用。
struct MeasurementHistoryLoadSession: Equatable, Sendable {
    struct PendingLoad: Identifiable, Equatable, Sendable {
        let id: UUID
        let recordID: UUID
        let recordDisplayName: String
        let expectedOutputID: String
        let expectedOutputName: String
        let localPreampDB: Float
        let hasExistingMeasurement: Bool
        let gains: [Float]
    }

    private(set) var pending: PendingLoad?
    private(set) var notice: String?

    @MainActor
    @discardableResult
    mutating func prepareLoad(
        record: MeasurementRecord,
        player: LocalPlayer,
        isMeasurementBusy: Bool
    ) -> PendingLoad? {
        notice = nil
        pending = nil
        guard !isMeasurementBusy, !player.isBlindSessionActive else {
            notice = "测量或盲听进行中，暂不可载入十段参数。"
            return nil
        }
        player.refreshOutput()
        guard let currentOutput = player.output else {
            notice = "未检测到已连接的音频输出，暂不可载入十段参数。"
            return nil
        }
        guard record.gains.count == EQPlan.centers.count,
              record.gains.allSatisfy({ $0.isFinite && (-6...6).contains($0) }) else {
            notice = "历史记录中的十段参数无效，无法载入。"
            return nil
        }
        let rawPreamp = EQPlan(gains: record.gains, sampleRate: player.activeSampleRate).preampDB
        let localPreamp: Float = rawPreamp == 0 ? 0 : rawPreamp
        let request = PendingLoad(
            id: UUID(),
            recordID: record.id,
            recordDisplayName: record.displayName,
            expectedOutputID: currentOutput.id,
            expectedOutputName: currentOutput.name,
            localPreampDB: localPreamp,
            hasExistingMeasurement: player.hasMeasuredAutoTuneData || player.verification != nil,
            gains: record.gains
        )
        pending = request
        return request
    }

    mutating func cancel(clearNotice: Bool = false) {
        pending = nil
        if clearNotice { notice = nil }
    }

    mutating func invalidateIfOutputChanged(currentOutputID: String?, currentOutputName: String?) {
        guard let req = pending, req.expectedOutputID != currentOutputID else { return }
        pending = nil
        notice = currentOutputName.map {
            "音频输出已变更为「\($0)」，旧确认已失效，请核对后再载入。"
        } ?? "音频输出已断开，旧确认已失效，暂不可载入。"
    }

    mutating func invalidateIfLocked(_ locked: Bool) {
        guard locked, pending != nil else { return }
        pending = nil
        notice = "测量或盲听进行中，已取消载入确认。"
    }

    @MainActor
    @discardableResult
    mutating func confirmLoad(player: LocalPlayer, isMeasurementBusy: Bool) -> Bool {
        guard let req = pending else { return false }
        pending = nil
        guard !isMeasurementBusy, !player.isBlindSessionActive else {
            notice = "测量或盲听进行中，未载入十段参数。"
            return false
        }
        let temporaryPreset = PresetStore.Preset(
            id: UUID(),
            name: req.recordDisplayName,
            gains: req.gains,
            saved: Date(),
            speakerName: nil
        )
        if player.loadPreset(temporaryPreset, expectedOutputID: req.expectedOutputID) {
            notice = nil
            return true
        }
        notice = player.message
        return false
    }

    static func alertTitle(for req: PendingLoad) -> String {
        req.hasExistingMeasurement ? "清除本次测量并载入十段参数？" : "确认载入十段参数？"
    }

    static func alertMessage(for req: PendingLoad) -> String {
        let preamp = ParametricEQImport.formatPreampDB(req.localPreampDB)
        let clearNote = req.hasExistingMeasurement
            ? "确认后将清空本次测量与复测数据"
            : "确认后将替换当前十段参数并清空本次测量与复测"
        return "将仅载入「\(req.recordDisplayName)」的十段 EQ 到当前实时输出「\(req.expectedOutputName)」（本机重算前级 \(preamp)）。\n\(clearNote)，不会把历史档案恢复为有效实测，也不会创建持久预设或自动播放。更换音箱或摆位请重新测量。"
    }
}

struct MeasurementHistoryView: View {
    private struct SessionFingerprint: Equatable {
        let takes: [SpeakerTake]
        let targetProfile: TargetProfile
        let gains: [Float]
        let verification: Verification?
        let spatial: SpeakerProbe.SpatialReport?
    }

    @StateObject private var store = MeasurementHistoryStore()
    @ObservedObject var player: LocalPlayer
    let isMeasurementBusy: Bool
    let onLoadedParameters: () -> Void

    @State private var recordName = ""
    @State private var savedBanner: String?
    @State private var actionError: String?
    @State private var lastSavedRecordID: UUID?
    @State private var lastSavedFingerprint: SessionFingerprint?
    @State private var deletingRecord: MeasurementRecord?
    @State private var isStoreReadOnly = false

    init(
        player: LocalPlayer,
        isMeasurementBusy: Bool = false,
        onLoadedParameters: @escaping () -> Void = {}
    ) {
        self.player = player
        self.isMeasurementBusy = isMeasurementBusy
        self.onLoadedParameters = onLoadedParameters
    }

    #if DEBUG && targetEnvironment(simulator)
    /// 模拟器验收静态入口：直接展示真实历史详情视图，不读写默认文件夹，不激活音频。
    @MainActor
    static func previewDetail(record: MeasurementRecord, player: LocalPlayer) -> some View {
        MeasurementHistoryDetailView(
            record: record,
            player: player,
            isMeasurementBusy: false,
            onLoadedParameters: {},
            onDelete: nil,
            deleteErrorProvider: nil,
            previewNotice: "合成样例预览 · 仅用于检验测量历史详情界面，不写入本机档案，不含真实设备信息。"
        )
    }
    #endif

    private var isLocked: Bool { isMeasurementBusy || player.isBlindSessionActive }
    private var isFullCapacity: Bool { store.records.count >= MeasurementHistoryStore.maxCount }
    private var isReadOnlyFailure: Bool {
        isStoreReadOnly || (store.records.isEmpty && store.errorMessage?.contains("已保留原文件") == true)
    }

    private var currentFingerprint: SessionFingerprint? {
        guard player.hasMeasuredAutoTuneData else { return nil }
        return SessionFingerprint(
            takes: player.takes,
            targetProfile: player.targetProfile,
            gains: player.gains,
            verification: player.verification,
            spatial: player.spatial
        )
    }

    private var isCurrentSessionSaved: Bool {
        currentFingerprint != nil && currentFingerprint == lastSavedFingerprint
    }

    var body: some View {
        ZStack {
            StudioCanvas()
            List {
                if isLocked {
                    Text("测量或盲听进行中，暂不可保存本次测量或载入参数；仍可浏览、导出与删除历史。")
                        .font(.caption)
                        .foregroundStyle(StudioTheme.amber)
                        .fixedSize(horizontal: false, vertical: true)
                        .listRowBackground(Color.white.opacity(0.06))
                }

                saveSection
                statusSection
                historyListSection
            }
            .scrollContentBackground(.hidden)
        }
        .navigationTitle("测量历史")
        .navigationBarTitleDisplayMode(.inline)
        .alert(
            "删除测量历史？",
            isPresented: Binding(
                get: { deletingRecord != nil },
                set: { if !$0 { deletingRecord = nil } }
            ),
            presenting: deletingRecord
        ) { record in
            Button("确认删除", role: .destructive) {
                performDelete(record)
            }
            Button("取消", role: .cancel) {}
        } message: { record in
            Text("删除后无法恢复「\(record.displayName)」（\(record.pointCount) 点\(record.verificationPoint != nil ? " · 含复测" : "")）。本机预设不受影响。")
        }
    }

    @ViewBuilder
    private var saveSection: some View {
        Section {
            if player.hasMeasuredAutoTuneData {
                currentMeasurementSummary
                TextField("本地名称（可选，留空按时间命名，≤ 40 字）", text: $recordName)
                    .submitLabel(.done)
                Button {
                    saveCurrentMeasurement()
                } label: {
                    Label("保存本次测量", systemImage: "tray.and.arrow.down.fill")
                        .foregroundStyle(StudioTheme.accent)
                        .frame(minHeight: 44, alignment: .leading)
                }
                .disabled(isLocked || isReadOnlyFailure || isFullCapacity)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("当前无待保存测量")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    Text("完成主听音位测量后可在此显式保存档案；离线或无输出设备时仍可浏览、导出与删除旧档。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("本次测量")
        } footer: {
            if player.hasMeasuredAutoTuneData {
                Text("仅存本机只读档案（测点、曲线、十段方案与可选复测），不保存设备名称、设备 ID 或录音，不自动保存。")
            }
        }
        .listRowBackground(Color.white.opacity(0.06))
    }

    private var currentMeasurementSummary: some View {
        let pointText = "\(player.takes.count) 点测量"
        let verifyText = player.verification != nil ? "含主听位复测" : "无复测"
        let statusText = isCurrentSessionSaved ? "已保存" : "未保存"
        let statusColor = isCurrentSessionSaved ? StudioTheme.accent : StudioTheme.amber

        return VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text("\(pointText) · \(verifyText)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 6)
                    statusBadge(statusText, color: statusColor)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(pointText) · \(verifyText)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    statusBadge(statusText, color: statusColor)
                }
            }
            Text("目标：\(player.targetProfile.summaryLabel)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var statusSection: some View {
        let showStatus = savedBanner != nil
            || actionError != nil
            || store.errorMessage != nil
            || (isFullCapacity && !isReadOnlyFailure)

        if showStatus {
            Section {
                if let savedBanner {
                    Label(savedBanner, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(StudioTheme.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if isFullCapacity && !isReadOnlyFailure {
                    Label(
                        "测量历史已满 \(MeasurementHistoryStore.maxCount) / \(MeasurementHistoryStore.maxCount) 条，请先左滑删除旧记录后再保存。",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(StudioTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let storeError = store.errorMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.shield.fill")
                                .foregroundStyle(StudioTheme.amber)
                            Text(isReadOnlyFailure ? "只读保护 · 已保留原文件" : "存储提示")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(StudioTheme.amber)
                        }
                        Text(storeError)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            retryLoad()
                        } label: {
                            Label("重试加载", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.accent, fullWidth: false))
                    }
                    .padding(.vertical, 4)
                }
                if let actionError, actionError != store.errorMessage {
                    Text(actionError)
                        .font(.caption)
                        .foregroundStyle(StudioTheme.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .listRowBackground(Color.white.opacity(0.06))
        }
    }

    private var historyListSection: some View {
        Section {
            if store.records.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(isReadOnlyFailure ? "历史文件当前处于只读保护状态" : "还没有保存的测量历史")
                        .foregroundStyle(.secondary)
                    Text(isReadOnlyFailure
                         ? "未覆盖原文件，修复或解锁后点上方「重试加载」。"
                         : "完成测量后可在此显式保存，随时离线查看曲线与导出匿名快照。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            }
            ForEach(store.records) { record in
                NavigationLink {
                    MeasurementHistoryDetailView(
                        record: record,
                        player: player,
                        isMeasurementBusy: isMeasurementBusy,
                        onLoadedParameters: onLoadedParameters,
                        onDelete: isReadOnlyFailure ? nil : {
                            let removed = store.delete(id: record.id)
                            if removed && lastSavedRecordID == record.id {
                                lastSavedRecordID = nil
                                lastSavedFingerprint = nil
                            }
                            return removed
                        },
                        deleteErrorProvider: { store.errorMessage }
                    )
                } label: {
                    MeasurementHistoryRow(record: record)
                }
                .swipeActions(allowsFullSwipe: false) {
                    if !isReadOnlyFailure {
                        Button(role: .destructive) {
                            deletingRecord = record
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        } header: {
            Text("历史档案 · \(store.records.count) / \(MeasurementHistoryStore.maxCount)")
        } footer: {
            Text("按保存时间倒序排列。仅浏览历史不改动当前播放器；左滑可删除（需二次确认），进入详情可匿名导出或显式载入十段参数。")
        }
        .listRowBackground(Color.white.opacity(0.06))
    }

    private func statusBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
            .fixedSize(horizontal: true, vertical: false)
    }

    private func saveCurrentMeasurement() {
        savedBanner = nil
        actionError = nil
        guard !isReadOnlyFailure else {
            actionError = store.errorMessage ?? "测量历史文件处于只读保护状态，请先重试加载。"
            return
        }
        guard !isMeasurementBusy else {
            actionError = "正在测量中，请等待测量完成后再保存。"
            return
        }
        guard !player.isBlindSessionActive else {
            actionError = MeasurementHistoryError.blindSessionActive.localizedDescription
            return
        }
        player.refreshOutput()
        guard player.output != nil else {
            actionError = "音频输出已断开，当前测量已失效，未保存。"
            return
        }
        guard player.hasMeasuredAutoTuneData else {
            actionError = MeasurementHistoryError.noMeasurement.localizedDescription
            return
        }
        let fingerprint = currentFingerprint
        do {
            let record = try MeasurementRecord.capture(player: player, name: recordName)
            if store.add(record) {
                recordName = ""
                lastSavedRecordID = record.id
                lastSavedFingerprint = fingerprint
                savedBanner = "已保存「\(record.displayName)」（\(record.pointCount) 点\(record.verificationPoint != nil ? " · 含复测" : "")）。"
            } else {
                actionError = store.errorMessage ?? "保存测量历史失败。"
            }
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func retryLoad() {
        savedBanner = nil
        actionError = nil
        let ok = store.load()
        isStoreReadOnly = !ok
        if ok {
            savedBanner = store.records.isEmpty
                ? "已重新加载，当前暂无历史记录。"
                : "已重新加载 \(store.records.count) 条测量历史。"
        }
    }

    private func performDelete(_ record: MeasurementRecord) {
        savedBanner = nil
        actionError = nil
        if store.delete(id: record.id) {
            if lastSavedRecordID == record.id {
                lastSavedRecordID = nil
                lastSavedFingerprint = nil
            }
        } else {
            actionError = store.errorMessage ?? "删除测量历史失败，请重试。"
        }
    }
}

private struct MeasurementHistoryRow: View {
    let record: MeasurementRecord
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let hasVerification = record.verificationPoint != nil
        let verifyLabel = hasVerification ? "含复测" : "无复测"
        let verifyColor = hasVerification ? StudioTheme.sky : StudioTheme.muted

        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Text(record.displayName)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    Spacer(minLength: 4)
                    badge(verifyLabel, color: verifyColor)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.displayName)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    badge(verifyLabel, color: verifyColor)
                }
            }

            Text("\(record.pointCount) 点 · \(record.targetProfile.slope.shortLabel) · \(MeasurementHistoryFormat.sampleRate(record.sampleRate))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if record.name != nil {
                Text(record.savedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .frame(minHeight: 44, alignment: .leading)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .fixedSize(horizontal: true, vertical: false)
    }
}

private struct MeasurementHistoryDetailView: View {
    let record: MeasurementRecord
    @ObservedObject var player: LocalPlayer
    let isMeasurementBusy: Bool
    let onLoadedParameters: () -> Void
    var onDelete: (() -> Bool)? = nil
    var deleteErrorProvider: (() -> String?)? = nil
    var previewNotice: String? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var loadSession = MeasurementHistoryLoadSession()
    @State private var confirmDelete = false
    @State private var deleteError: String?

    private var isLocked: Bool { isMeasurementBusy || player.isBlindSessionActive }

    var body: some View {
        ZStack {
            StudioCanvas()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let previewNotice {
                        previewBanner(previewNotice)
                    }

                    archiveOverviewCard

                    MeasurementCard(
                        report: record.report,
                        verification: record.verification,
                        speakerName: "历史记录（未记录设备）",
                        preampDB: record.preampDB,
                        predictedDB: record.predictedRelativeDB,
                        spatial: record.spatialReport,
                        profile: record.targetProfile,
                        currentGains: record.gains,
                        residualProposal: nil,
                        onApplyRefinement: nil
                    )

                    positionsCard

                    if onDelete != nil {
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Label("删除此条测量历史", systemImage: "trash")
                        }
                        .buttonStyle(StudioGlassButtonStyle(tint: StudioTheme.amber))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
        }
        .navigationTitle("历史详情")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: player.output?.id) { _, nextID in
            loadSession.invalidateIfOutputChanged(
                currentOutputID: nextID,
                currentOutputName: player.output?.name
            )
        }
        .onChange(of: isLocked) { _, locked in
            loadSession.invalidateIfLocked(locked)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                loadSession.cancel(clearNotice: false)
            }
        }
        .onDisappear {
            loadSession.cancel(clearNotice: false)
        }
        .alert(
            loadSession.pending.map(MeasurementHistoryLoadSession.alertTitle(for:)) ?? "确认载入十段参数？",
            isPresented: Binding(
                get: { loadSession.pending != nil },
                set: { if !$0 { loadSession.cancel(clearNotice: false) } }
            ),
            presenting: loadSession.pending
        ) { _ in
            Button("取消", role: .cancel) {
                loadSession.cancel(clearNotice: false)
            }
            Button("确认载入十段参数", role: .destructive) {
                if loadSession.confirmLoad(player: player, isMeasurementBusy: isMeasurementBusy) {
                    onLoadedParameters()
                }
            }
        } message: { req in
            Text(MeasurementHistoryLoadSession.alertMessage(for: req))
        }
        .alert("删除测量历史？", isPresented: $confirmDelete) {
            Button("确认删除", role: .destructive) {
                if onDelete?() == true {
                    dismiss()
                } else {
                    deleteError = deleteErrorProvider?() ?? "删除测量历史失败，请重试。"
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后无法恢复「\(record.displayName)」。本机预设不受影响。")
        }
    }

    private func previewBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "testtube.2")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(StudioTheme.accent)
            Text(text)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .studioGlassCard(cornerRadius: 14, tint: StudioTheme.accent.opacity(0.14))
    }

    private var archiveOverviewCard: some View {
        let verifyLabel = record.verificationPoint != nil ? "含主听位复测" : "无复测"
        let positionList = record.points.map(\.position.title).joined(separator: "、")
        let volumeText = "\(Int((record.systemVolume * 100).rounded()))%"
        let targetText = "\(record.targetProfile.slope.shortLabel) · 低架 \(record.targetProfile.bassShelf.shortLabel) · \(record.targetProfile.strength.shortLabel)"

        return VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    readOnlyBadge
                    Spacer(minLength: 4)
                    telemetryTag("\(record.pointCount) 点 · \(verifyLabel)")
                }
                VStack(alignment: .leading, spacing: 6) {
                    readOnlyBadge
                    telemetryTag("\(record.pointCount) 点 · \(verifyLabel)")
                }
            }

            Text(record.displayName)
                .font(.headline)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                detailMetaRow(label: "保存日期", value: record.savedAt.formatted(date: .abbreviated, time: .shortened))
                detailMetaRow(label: "采样率与音量", value: "\(MeasurementHistoryFormat.sampleRate(record.sampleRate)) · 音量 \(volumeText)")
                detailMetaRow(label: "目标曲线", value: targetText)
                detailMetaRow(label: "记录测点", value: positionList)
                detailMetaRow(label: "档案前级", value: ParametricEQImport.formatPreampDB(record.preampDB))
            }

            Divider().overlay(StudioTheme.divider)

            Button {
                deleteError = nil
                _ = loadSession.prepareLoad(
                    record: record,
                    player: player,
                    isMeasurementBusy: isMeasurementBusy
                )
            } label: {
                Label("载入十段参数", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(StudioPrimaryButtonStyle())
            .disabled(isLocked || player.output == nil)

            loadStatusCaption

            if let feedback = loadSession.notice ?? deleteError {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(StudioTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(StudioTheme.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(14)
        .studioGlassCard()
    }

    private var readOnlyBadge: some View {
        Label("历史记录 · 只读", systemImage: "clock.arrow.circlepath")
            .font(.caption.weight(.semibold))
            .foregroundStyle(StudioTheme.accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(StudioTheme.activeFill, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(StudioTheme.activeBorder, lineWidth: 0.8)
                    .allowsHitTesting(false)
            )
            .fixedSize(horizontal: true, vertical: false)
    }

    private func telemetryTag(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(record.verificationPoint != nil ? StudioTheme.sky : StudioTheme.muted)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(StudioTheme.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var loadStatusCaption: some View {
        if isLocked {
            Text("测量或盲听进行中，暂不可载入十段参数。")
                .font(.caption2)
                .foregroundStyle(StudioTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
        } else if let output = player.output {
            Text("仅载入十段 EQ 到「\(output.name)」（本机重算前级），将清空本次测量与复测，不恢复为实测、不自动播放。")
                .font(.caption2)
                .foregroundStyle(StudioTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text("当前未连接音频输出，仅可离线浏览与匿名导出；连接输出后再载入十段参数。")
                .font(.caption2)
                .foregroundStyle(StudioTheme.amber)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func detailMetaRow(label: String, value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                Text(value)
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.trailing)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var positionsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            StudioCardHeader(
                title: "各测点可信频段与缺口",
                systemImage: "scope",
                telemetry: "\(record.pointCount) 个测点"
            )
            ForEach(record.points) { point in
                MeasurementPointSummaryBlock(
                    title: point.position.title,
                    relativeDB: point.relativeDB,
                    trusted: point.trusted,
                    sharedCount: nil
                )
            }
            if let verPoint = record.verificationPoint {
                MeasurementPointSummaryBlock(
                    title: "主听位复测",
                    relativeDB: verPoint.relativeDB,
                    trusted: verPoint.trusted,
                    sharedCount: record.verification?.included.count
                )
            }
        }
        .padding(14)
        .studioGlassCard()
    }
}

private struct MeasurementPointSummaryBlock: View {
    let title: String
    let relativeDB: [Double]
    let trusted: [Bool]
    let sharedCount: Int?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var count: Int {
        min(SpeakerProbe.bands.count, relativeDB.count, trusted.count)
    }

    private var trustedCount: Int {
        (0..<count).filter { trusted[$0] }.count
    }

    private var gapLabels: [String] {
        (0..<count).compactMap { i in
            trusted[i] ? nil : MeasurementHistoryFormat.hz(SpeakerProbe.bands[i])
        }
    }

    var body: some View {
        let columns = dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.adaptive(minimum: 126), spacing: 6)]

        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    Text(summaryTag)
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(gapLabels.isEmpty ? StudioTheme.accent : StudioTheme.amber)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(summaryTag)
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(gapLabels.isEmpty ? StudioTheme.accent : StudioTheme.amber)
                }
            }

            if gapLabels.isEmpty {
                Text("全部 \(count) 段可信，无信号缺口。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("不可信缺口（已跳过）：\(gapLabels.joined(separator: "、"))")
                    .font(.caption2)
                    .foregroundStyle(StudioTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }

            DisclosureGroup("查看\(title)十段明细") {
                LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(0..<count, id: \.self) { index in
                        bandCell(index: index)
                    }
                }
                .padding(.top, 6)
            }
            .font(.caption.weight(.medium))
            .tint(StudioTheme.accent)
        }
        .padding(10)
        .background(StudioTheme.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(StudioTheme.divider, lineWidth: 0.8)
                .allowsHitTesting(false)
        )
    }

    private var summaryTag: String {
        if let sharedCount {
            return "\(trustedCount)/\(count) 段可信 · 共同 \(sharedCount) 段"
        }
        return "\(trustedCount)/\(count) 段可信"
    }

    private func bandCell(index: Int) -> some View {
        let isTrusted = trusted[index]
        let valueText = isTrusted ? String(format: "%+.1f dB", relativeDB[index]) : "缺口"
        let valueColor = isTrusted ? Color.primary : StudioTheme.amber

        return HStack(spacing: 4) {
            Text(MeasurementHistoryFormat.hz(SpeakerProbe.bands[index]))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 4)
            Text(valueText)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(valueColor)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

private enum MeasurementHistoryFormat {
    static func sampleRate(_ rate: Int) -> String {
        String(format: "%.1f kHz", Double(rate) / 1000.0)
    }

    static func hz(_ value: Double) -> String {
        value >= 1000 ? "\(Int(value / 1000)) kHz" : "\(Int(value)) Hz"
    }
}
