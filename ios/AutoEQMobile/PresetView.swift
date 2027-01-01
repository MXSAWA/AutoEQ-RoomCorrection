import SwiftUI
import UniformTypeIdentifiers

struct PresetView: View {
    fileprivate struct ImportPreviewSession: Identifiable {
        enum Source: Equatable {
            case file
            case qrCode
        }

        let id = UUID()
        let imported: ParametricEQImport
        let source: Source

        init(imported: ParametricEQImport, source: Source = .file) {
            self.imported = imported
            self.source = source
        }
    }

    private enum ActiveSheet: Identifiable {
        case scanner(UUID)
        case preview(ImportPreviewSession)

        var id: UUID {
            switch self {
            case .scanner(let sessionID): return sessionID
            case .preview(let session): return session.id
            }
        }
    }

    private struct PendingPresetLoad: Identifiable {
        let id = UUID()
        let preset: PresetStore.Preset
        let expectedOutput: LocalPlayer.Output
        let match: PresetStore.Preset.OutputMatch
        let hasExistingMeasurement: Bool
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var store = PresetStore()
    @ObservedObject var player: LocalPlayer
    let isMeasurementBusy: Bool

    @State private var name = ""
    @State private var deleting: PresetStore.Preset?
    @State private var showingImporter = false
    @State private var isReadingImport = false
    @State private var importTask: Task<Void, Never>?
    @State private var importGeneration: UInt64 = 0
    @State private var qrTransitionGeneration: UInt64 = 0
    @State private var qrImport = QRImportSessionState()
    @State private var notice: String?
    @State private var activeSheet: ActiveSheet?
    @State private var pendingLoad: PendingPresetLoad?

    @State private var openScannerOnce: Bool

    init(player: LocalPlayer, isMeasurementBusy: Bool = false, startWithScanner: Bool = false) {
        _openScannerOnce = State(initialValue: startWithScanner)
        self.player = player
        self.isMeasurementBusy = isMeasurementBusy
    }

    private var isLocked: Bool { isMeasurementBusy || player.isBlindSessionActive }

    #if DEBUG && targetEnvironment(simulator)
    /// 模拟器验收静态入口：直接展示真实导入预览视图，保留私有实现。
    @MainActor
    static func previewImportSheet(player: LocalPlayer, imported: ParametricEQImport) -> some View {
        ParametricEQPreviewSheet(
            player: player,
            imported: imported,
            isMeasurementBusy: false,
            onLoaded: {}
        )
    }
    #endif

    var body: some View {
        NavigationStack {
            ZStack {
                StudioCanvas()
                List {
                    if isLocked {
                        Text("测量或盲听进行中，暂不可载入预设或导入参数。")
                            .font(.caption)
                            .foregroundStyle(StudioTheme.amber)
                            .fixedSize(horizontal: false, vertical: true)
                            .listRowBackground(Color.white.opacity(0.06))
                    }

                    Section {
                        TextField("例如：书房 · 近场", text: $name)
                            .submitLabel(.done)
                        Button {
                            if !isLocked { player.refreshOutput() }
                            if store.save(name: name, gains: player.gains, speakerName: player.output?.name) {
                                name = ""
                                notice = nil
                                qrImport.clearNotice()
                            }
                        } label: {
                            Label("保存当前十段参数", systemImage: "plus.circle.fill")
                                .foregroundStyle(StudioTheme.accent)
                                .frame(minHeight: 44, alignment: .leading)
                        }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        NavigationLink {
                            MeasurementHistoryView(
                                player: player,
                                isMeasurementBusy: isMeasurementBusy,
                                onLoadedParameters: { dismiss() }
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Label("测量历史", systemImage: "clock.arrow.circlepath")
                                    .foregroundStyle(StudioTheme.accent)
                                Text("保存与查看完整测点、曲线和复测档案（预设仅保存十段增益）")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 4)
                            .frame(minHeight: 44, alignment: .leading)
                        }

                        if isReadingImport {
                            HStack(spacing: 10) {
                                ProgressView().tint(StudioTheme.accent)
                                Text("正在读取文件…").font(.subheadline)
                                Spacer()
                                Button("取消") { cancelImportRead() }
                                    .foregroundStyle(StudioTheme.amber)
                            }
                            .frame(minHeight: 44)
                        } else {
                            Button {
                                startQRImport()
                            } label: {
                                Label("扫码导入十段 EQ", systemImage: "qrcode.viewfinder")
                                    .foregroundStyle(StudioTheme.accent)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(minHeight: 44, alignment: .leading)
                            }
                            .disabled(isLocked)

                            Button {
                                cancelQRImport(clearNotice: true, closePreview: true)
                                notice = nil
                                showingImporter = true
                            } label: {
                                Label("从文件导入 ParametricEQ.txt", systemImage: "square.and.arrow.down")
                                    .foregroundStyle(StudioTheme.accent)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(minHeight: 44, alignment: .leading)
                            }
                            .disabled(isLocked)
                        }
                    } footer: {
                        let speakerNote = player.output.map { "与设备名「\($0.name)」" } ?? ""
                        Text("预设仅存本机十段参数\(speakerNote)（不含录音与设备 ID）；完整测点与复测请用「测量历史」。扫码读取 Windows「AutoEQ」十段码（≤ 2048 B，联测请在主页扫码菜单选择「连接电脑测量」），文件支持 ≤ 64 KiB 纯文本，均在预览确认后载入。")
                    }
                    .listRowBackground(Color.white.opacity(0.06))

                    if let feedback = notice ?? qrImport.notice ?? store.errorMessage {
                        Text(feedback)
                            .font(.caption)
                            .foregroundStyle(StudioTheme.amber)
                            .fixedSize(horizontal: false, vertical: true)
                            .listRowBackground(Color.white.opacity(0.06))
                    }

                    Section {
                        if store.presets.isEmpty {
                            Text("还没有保存的预设").foregroundStyle(.secondary)
                        }
                        ForEach(store.presets) { item in
                            presetRow(item)
                        }
                    } header: {
                        Text("已保存 · \(store.presets.count) / 24")
                    } footer: {
                        if let output = player.output {
                            Text("当前输出：\(output.name)。名称仅作提示，换音箱建议重新测量；确认载入将清除本次测量与复测。左滑删除。")
                        } else {
                            Text("未连接音频输出，连接后再载入预设。左滑删除。")
                        }
                    }
                    .listRowBackground(Color.white.opacity(0.06))
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("预设库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
            .onAppear {
                if !isLocked { player.refreshOutput() }
            }
            .task {
                guard openScannerOnce else { return }
                openScannerOnce = false
                await Task.yield()
                if !Task.isCancelled && !isLocked { startQRImport() }
            }
            .onDisappear {
                cancelImportRead()
                cancelQRImport(clearNotice: false, closePreview: true)
                showingImporter = false
                pendingLoad = nil
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .background else { return }
                cancelImportRead()
                cancelQRImport(clearNotice: false, closePreview: false)
            }
            .onChange(of: isLocked) { _, locked in
                guard locked else { return }
                cancelImportRead()
                cancelQRImport(clearNotice: false, closePreview: true)
                showingImporter = false
                pendingLoad = nil
                activeSheet = nil
            }
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.plainText, .text]) { result in
                handleFileSelection(result)
            }
            .sheet(item: $activeSheet, onDismiss: handleActiveSheetDismiss) { sheet in
                switch sheet {
                case .scanner(let sessionID):
                    ParametricEQQRScannerSheet(
                        onCode: { raw in
                            if qrImport.handleScannedCode(raw, sessionID: sessionID, isLocked: isLocked) {
                                activeSheet = nil
                            }
                        },
                        onError: { error in
                            if qrImport.handleScannerError(error, sessionID: sessionID) {
                                activeSheet = nil
                            }
                        },
                        onCancel: {
                            cancelQRImport(clearNotice: false, closePreview: false)
                        }
                    )
                case .preview(let session):
                    ParametricEQPreviewSheet(
                        player: player,
                        imported: session.imported,
                        source: session.source,
                        isMeasurementBusy: isMeasurementBusy,
                        onLoaded: { dismiss() }
                    )
                }
            }
            .alert(loadAlertTitle, isPresented: Binding(
                get: { pendingLoad != nil }, set: { if !$0 { pendingLoad = nil } }
            ), presenting: pendingLoad) { req in
                Button("取消", role: .cancel) {}
                Button("确认载入") { executePresetLoad(req) }
            } message: { req in
                Text(loadAlertMessage(for: req))
            }
            .alert("删除预设？", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), presenting: deleting) { item in
                Button("删除", role: .destructive) { store.delete(id: item.id) }
                Button("取消", role: .cancel) {}
            } message: { item in Text("删除后无法恢复「\(item.name)」。") }
        }
        .preferredColorScheme(.dark)
        .tint(StudioTheme.accent)
    }

    private func presetRow(_ item: PresetStore.Preset) -> some View {
        let isMismatched: Bool = {
            if case .mismatched = item.outputMatch(currentOutputName: player.output?.name) { return true }
            return false
        }()
        let speakerLabel = item.speakerName.map { "设备：\($0)" } ?? "设备：未记录（旧预设）"
        let actionColor = isMismatched ? StudioTheme.amber : StudioTheme.accent

        return Button {
            requestPresetLoad(item)
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    rowDetails(item: item, speakerLabel: speakerLabel, isMismatched: isMismatched)
                    Spacer(minLength: 6)
                    actionPill(text: isMismatched ? "核对应用" : "应用", color: actionColor)
                }
                VStack(alignment: .leading, spacing: 6) {
                    rowDetails(item: item, speakerLabel: speakerLabel, isMismatched: isMismatched)
                    actionPill(text: isMismatched ? "核对应用" : "应用", color: actionColor)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .disabled(isLocked || isReadingImport || player.output == nil)
        .swipeActions(allowsFullSwipe: false) {
            Button(role: .destructive) { deleting = item } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func rowDetails(item: PresetStore.Preset, speakerLabel: String, isMismatched: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            let nameText = Text(item.name)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            let badge = Text("设备不同")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(StudioTheme.amber)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(StudioTheme.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .fixedSize(horizontal: true, vertical: false)
            if isMismatched {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        nameText.lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        badge
                    }
                    VStack(alignment: .leading, spacing: 3) { nameText; badge }
                }
            } else {
                nameText.lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            }
            Text(speakerLabel)
                .font(.caption)
                .foregroundStyle(isMismatched ? StudioTheme.amber : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(item.saved.formatted(date: .abbreviated, time: .shortened))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func actionPill(text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(color.opacity(0.14), in: Capsule())
            .fixedSize(horizontal: true, vertical: false)
    }

    private func cancelImportRead() {
        importTask?.cancel()
        importTask = nil
        importGeneration &+= 1
        isReadingImport = false
    }

    private func startQRImport() {
        notice = nil
        guard !isLocked, !isReadingImport else {
            notice = "当前操作进行中，暂不可扫码导入。"
            return
        }
        guard activeSheet == nil, let sessionID = qrImport.beginScan(isLocked: isLocked) else { return }
        showingImporter = false
        qrTransitionGeneration &+= 1
        activeSheet = .scanner(sessionID)
    }

    private func cancelQRImport(clearNotice: Bool = false, closePreview: Bool = true) {
        qrTransitionGeneration &+= 1
        switch activeSheet {
        case .scanner:
            activeSheet = nil
            qrImport.cancel(clearNotice: clearNotice)
        case .preview:
            if closePreview {
                activeSheet = nil
                qrImport.cancel(clearNotice: clearNotice)
            } else {
                qrImport.clearPendingTransition()
                if clearNotice { qrImport.clearNotice() }
            }
        case nil:
            qrImport.cancel(clearNotice: clearNotice)
        }
    }

    private func handleActiveSheetDismiss() {
        guard let imported = qrImport.handleSheetDismissed(isLocked: isLocked) else { return }
        let generation = qrTransitionGeneration
        Task { @MainActor in
            await Task.yield()
            guard generation == qrTransitionGeneration else { return }
            guard !isLocked, activeSheet == nil, qrImport.previewImport == imported else {
                qrImport.cancel(clearNotice: false)
                return
            }
            player.refreshOutput()
            activeSheet = .preview(ImportPreviewSession(imported: imported, source: .qrCode))
        }
    }

    private func handleFileSelection(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            guard !isLocked else {
                notice = "测量或盲听进行中，暂不可导入文件。"
                return
            }
            cancelImportRead()
            let generation = importGeneration
            notice = nil
            isReadingImport = true
            importTask = Task { @MainActor in
                let outcome: Result<ParametricEQImport, Error>
                do {
                    outcome = .success(try await ParametricEQImport.loadAsync(from: url))
                } catch {
                    outcome = .failure(error)
                }
                guard !Task.isCancelled, generation == importGeneration else { return }
                isReadingImport = false
                importTask = nil
                guard !isLocked else {
                    notice = "测量或盲听进行中，已取消导入。"
                    return
                }
                switch outcome {
                case .success(let imported):
                    guard activeSheet == nil else { return }
                    player.refreshOutput()
                    activeSheet = .preview(ImportPreviewSession(imported: imported, source: .file))
                case .failure(let error):
                    if error is CancellationError { return }
                    notice = (error as? ParametricEQImport.ImportError)?.localizedDescription
                        ?? "无法读取或解析所选文件。"
                }
            }
        case .failure(let error):
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError { return }
            notice = "无法打开所选文件，请重试。"
        }
    }

    private func requestPresetLoad(_ item: PresetStore.Preset) {
        notice = nil
        qrImport.clearNotice()
        guard !isLocked, !isReadingImport else {
            notice = "当前操作进行中，暂不可载入预设。"
            return
        }
        player.refreshOutput()
        guard let currentOutput = player.output else {
            notice = "未检测到音频输出，暂不可载入预设。"
            return
        }
        pendingLoad = PendingPresetLoad(
            preset: item,
            expectedOutput: currentOutput,
            match: item.outputMatch(currentOutputName: currentOutput.name),
            hasExistingMeasurement: player.hasMeasuredAutoTuneData || player.verification != nil
        )
    }

    private var loadAlertTitle: String {
        guard let req = pendingLoad else { return "确认载入预设？" }
        if case .mismatched = req.match { return "输出设备不同，仍要载入？" }
        return req.hasExistingMeasurement ? "清除测量并载入？" : "确认载入预设？"
    }

    private func loadAlertMessage(for req: PendingPresetLoad) -> String {
        let deviceLine: String
        switch req.match {
        case .mismatched(let presetSpeaker, let currentOutput):
            deviceLine = "预设记录于「\(presetSpeaker)」，当前为「\(currentOutput)」。名称仅作提示，换音箱建议重新测量。"
        case .unrecordedPreset:
            deviceLine = "旧预设未记录设备，将载入到「\(req.expectedOutput.name)」（名称仅作提示）。"
        case .matched:
            deviceLine = "将载入到「\(req.expectedOutput.name)」（名称仅作提示，需同一音箱与相近摆位）。"
        case .noCurrentOutput:
            deviceLine = "未检测到音频输出。"
        }
        let impact = req.hasExistingMeasurement
            ? "注意：当前已有测量或复测数据，载入后将被清除；仅在本应用生效，不自动播放。"
            : "载入将替换当前参数并清除本次测量与复测；仅在本应用生效，不自动播放。"
        return "\(deviceLine)\n\(impact)"
    }

    private func executePresetLoad(_ req: PendingPresetLoad) {
        guard !isLocked else {
            notice = "测量或盲听进行中，未载入预设。"
            return
        }
        if player.loadPreset(req.preset, expectedOutputID: req.expectedOutput.id) {
            dismiss()
        } else {
            notice = player.message
        }
    }
}

private struct ParametricEQQRScannerSheet: View {
    let onCode: (String) -> Void
    let onError: (String) -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                QRScanner(onCode: onCode, onError: onError)
                    .ignoresSafeArea(edges: .bottom)

                VStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("仅扫描 Windows 离线「AutoEQ」十段参数码")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("仅读取本地二维码文本并在预览确认后载入，不联网、不打开链接。电脑联测请在主页的扫码菜单选择「连接电脑测量」。")
                            .font(.caption)
                            .foregroundStyle(StudioTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .studioGlassCard()
                    .padding(.horizontal, 14)
                    .padding(.top, 10)

                    Spacer(minLength: 12)
                }
            }
            .navigationTitle("扫码导入十段 EQ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { onCancel() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(StudioTheme.accent)
    }
}

private struct ParametricEQPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var player: LocalPlayer
    let imported: ParametricEQImport
    let source: PresetView.ImportPreviewSession.Source
    let isMeasurementBusy: Bool
    let onLoaded: () -> Void

    @State private var capturedOutputID: String?
    @State private var notice: String?
    @State private var confirmClearMeasurement = false
    @State private var pendingExpectedOutputID: String?

    init(player: LocalPlayer,
         imported: ParametricEQImport,
         source: PresetView.ImportPreviewSession.Source = .file,
         isMeasurementBusy: Bool,
         onLoaded: @escaping () -> Void) {
        self.player = player
        self.imported = imported
        self.source = source
        self.isMeasurementBusy = isMeasurementBusy
        self.onLoaded = onLoaded
    }

    private var isLocked: Bool { isMeasurementBusy || player.isBlindSessionActive }
    private var hasExistingMeasurement: Bool { player.hasMeasuredAutoTuneData || player.verification != nil }
    private var localPreampDB: Float { imported.localPreampDB(sampleRate: player.activeSampleRate) }

    var body: some View {
        NavigationStack {
            ZStack {
                StudioCanvas()
                ScrollView {
                    VStack(spacing: 12) {
                        summaryCard
                        bandsCard

                        VStack(alignment: .leading, spacing: 5) {
                            Text("• 仅共享十段音色，需同一音箱与相近摆位；换音箱建议重新测量。")
                            Text("• 仅在本应用试听并可随后存至本机，不等于系统全局生效，也不会自动播放。")
                            Text(hasExistingMeasurement
                                 ? "• 注意：确认载入将清除本次已有测量与复测记录。"
                                 : "• 确认载入将替换当前参数，并清除本次测量与复测记录。")
                                .foregroundStyle(hasExistingMeasurement ? StudioTheme.amber : StudioTheme.muted)
                        }
                        .font(.caption)
                        .foregroundStyle(StudioTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 2)

                        if let notice {
                            Text(notice)
                                .font(.caption)
                                .foregroundStyle(StudioTheme.amber)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .studioGlassCard()
                        }

                        AdaptiveActionRow(spacing: 8) {
                            Button {
                                handleConfirmTap()
                            } label: {
                                Label("确认载入参数", systemImage: "checkmark.circle.fill")
                            }
                            .buttonStyle(StudioPrimaryButtonStyle())
                            .disabled(isLocked || player.output == nil)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 24)
                }
            }
            .navigationTitle("导入预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                if !isLocked { player.refreshOutput() }
                capturedOutputID = player.output?.id
            }
            .onChange(of: isLocked) { _, locked in
                if locked {
                    confirmClearMeasurement = false
                    pendingExpectedOutputID = nil
                }
            }
            .onChange(of: player.output?.id) { _, nextID in
                if let capturedOutputID, capturedOutputID != nextID {
                    confirmClearMeasurement = false
                    pendingExpectedOutputID = nil
                    notice = player.output.map {
                        "音频输出已变更为「\($0.name)」，请核对后再确认载入。"
                    } ?? "音频输出已断开，暂不可载入。"
                }
            }
            .alert("清除已有测量并载入？", isPresented: $confirmClearMeasurement) {
                Button("取消", role: .cancel) { pendingExpectedOutputID = nil }
                Button("确认清除并载入", role: .destructive) {
                    if let expected = pendingExpectedOutputID { performLoad(expectedOutputID: expected) }
                }
            } message: {
                Text("当前已有测量或复测记录。确认载入到「\(player.output?.name ?? "当前输出")」后将清除原测量，不开启系统输出或自动播放。")
            }
        }
        .preferredColorScheme(.dark)
        .tint(StudioTheme.accent)
    }

    private var summaryCard: some View {
        let isFromQR = source == .qrCode
        return VStack(alignment: .leading, spacing: 8) {
            StudioCardHeader(
                title: isFromQR ? "扫码导入十段 EQ" : (imported.sourceFileName ?? "ParametricEQ.txt"),
                systemImage: isFromQR ? "qrcode" : "doc.text",
                telemetry: "\(imported.activeBandCount) / 10 段有效"
            )
            if let output = player.output {
                Text("目标输出：\(output.name)")
                    .font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("未检测到已连接的音频输出，暂不可载入。")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider().overlay(StudioTheme.divider)

            metricRow(label: isFromQR ? "二维码前级" : "文件前级", value: ParametricEQImport.formatPreampDB(imported.sourcePreampDB), tint: StudioTheme.muted)
            metricRow(label: "本机重算前级", value: ParametricEQImport.formatPreampDB(localPreampDB), tint: StudioTheme.accent)
            Text(isFromQR
                 ? "载入后由本机重新计算防削波前级，不叠加二维码前级。"
                 : "载入后由本机重新计算防削波前级，不叠加文件前级。")
                .font(.caption2)
                .foregroundStyle(StudioTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .studioGlassCard()
    }

    private var bandsCard: some View {
        let columns = dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.adaptive(minimum: 132), spacing: 8)]

        return VStack(alignment: .leading, spacing: 10) {
            StudioCardHeader(
                title: "十段频率与增益",
                systemImage: "slider.horizontal.3",
                telemetry: "未列出为 0 dB"
            )
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(ParametricEQImport.supportedFrequenciesHz.indices, id: \.self) { index in
                    let hz = ParametricEQImport.supportedFrequenciesHz[index]
                    let gain = imported.gains[index]
                    let active = imported.specifiedBands[index] && abs(gain) >= 0.05
                    let freqText = hz >= 1000 ? "\(hz / 1000) kHz" : "\(hz) Hz"
                    let valueText = ParametricEQImport.formatGainDB(gain)
                    let tint: Color = active ? (gain > 0 ? StudioTheme.accent : StudioTheme.sky) : StudioTheme.muted

                    metricRow(label: freqText, value: valueText, tint: tint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(StudioTheme.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            if !player.topBandAvailable && abs(imported.gains[9]) >= 0.05 {
                Text("当前音频采样率较低，试听时将自动停用 16 kHz。")
                    .font(.caption2)
                    .foregroundStyle(StudioTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .studioGlassCard()
    }

    private func metricRow(label: String, value: String, tint: Color) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                Text(label).font(.caption).foregroundStyle(.primary).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                Text(value).font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(tint).fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(.primary)
                Text(value).font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(tint)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func handleConfirmTap() {
        notice = nil
        guard !isLocked else {
            notice = "测量或盲听进行中，暂不可载入。"
            return
        }
        let previousID = capturedOutputID
        player.refreshOutput()
        guard let currentOutput = player.output else {
            capturedOutputID = nil
            notice = "未检测到音频输出，当前设置已保留。"
            return
        }
        if let previousID, previousID != currentOutput.id {
            capturedOutputID = currentOutput.id
            notice = "输出已变更为「\(currentOutput.name)」，未载入参数。请核对后再次确认。"
            return
        }
        capturedOutputID = currentOutput.id
        if hasExistingMeasurement {
            pendingExpectedOutputID = currentOutput.id
            confirmClearMeasurement = true
        } else {
            performLoad(expectedOutputID: currentOutput.id)
        }
    }

    private func performLoad(expectedOutputID: String) {
        pendingExpectedOutputID = nil
        guard !isLocked else {
            notice = "测量或盲听进行中，未载入参数。"
            return
        }
        if player.loadPreset(imported.makeTemporaryPreset(), expectedOutputID: expectedOutputID) {
            dismiss()
            onLoaded()
        } else {
            capturedOutputID = player.output?.id
            notice = player.message
        }
    }
}
