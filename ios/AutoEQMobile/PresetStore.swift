import Foundation
import Combine
import CryptoKit

/// An explicit same-phone transfer. The salted route check prevents accidental cross-device use.
/// This is a user-reviewed clipboard payload, not proof of who created it.
struct BluetoothTransfer: Codable, Equatable, Sendable {
    static let lifetime: TimeInterval = 300
    private static let prefix = "AutoEQ.Bluetooth.1 "
    private let started: TimeInterval
    private let nonce: UUID
    private let route: Data
    let gains: [Float]

    enum Issue: LocalizedError {
        case invalid, expired, bluetooth, mismatch, noCorrection

        var errorDescription: String? {
            switch self {
            case .invalid: return "只支持普通版「复制到 AutoEQ 接收端」生成的方案。"
            case .expired: return "这份方案已过期，请返回普通版重新复制。"
            case .bluetooth: return "请先选择已调音的蓝牙音箱作为唯一的立体声输出。"
            case .mismatch: return "无法确认是同一台蓝牙音箱。请核对输出后重新复制，或在接收端直接调音。"
            case .noCorrection: return "请先完成调音，确认十段增益有效。"
            }
        }
    }

    private static func fingerprint(_ outputID: String, nonce: UUID) -> Data {
        Data(SHA256.hash(data: Data("AutoEQ/1/\(nonce.uuidString)/\(outputID)".utf8)))
    }

    private static func requireBluetooth(_ id: String?, _ bluetooth: Bool) throws -> String {
        guard bluetooth, let id, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Issue.bluetooth
        }
        return id
    }

    static func copyText(gains: [Float], outputID: String?, bluetooth: Bool, now: Date = Date()) throws -> String {
        let id = try requireBluetooth(outputID, bluetooth)
        let nonce = UUID()
        let plan = Self(started: now.timeIntervalSince1970, nonce: nonce,
                        route: fingerprint(id, nonce: nonce), gains: gains)
        try plan.validate(outputID: outputID, bluetooth: bluetooth, now: now)
        return prefix + String(decoding: try JSONEncoder().encode(plan), as: UTF8.self)
    }

    static func preview(_ text: String, outputID: String?, bluetooth: Bool, now: Date = Date()) throws -> Self {
        guard text.utf8.count <= 2048, text.hasPrefix(prefix),
              let plan = try? JSONDecoder().decode(Self.self, from: Data(text.dropFirst(prefix.count).utf8))
        else { throw Issue.invalid }
        try plan.validate(outputID: outputID, bluetooth: bluetooth, now: now)
        return plan
    }

    func validate(outputID: String?, bluetooth: Bool, now: Date = Date()) throws {
        let id = try Self.requireBluetooth(outputID, bluetooth)
        let age = now.timeIntervalSince1970 - started
        guard age.isFinite, age >= 0, age < Self.lifetime else { throw Issue.expired }
        guard route == Self.fingerprint(id, nonce: nonce) else { throw Issue.mismatch }
        guard gains.count == EQPlan.centers.count,
              gains.allSatisfy({ $0.isFinite && (-6...6).contains($0) }),
              gains.contains(where: { abs($0) >= 0.05 }) else { throw Issue.noCorrection }
    }
}

/// AutoEQ 纯英文 ParametricEQ.txt 严格子集解码与预览模型（可独立测试）。
struct ParametricEQImport: Equatable, Sendable {
    static let maxBytes = 64 * 1024
    static let maxQRBytes = 2048
    static let supportedFrequenciesHz: [Int] = [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

    private static let preampRange: ClosedRange<Double> = -60.0...0.0
    private static let gainRange: ClosedRange<Double> = -6.0...6.0
    private static let frequencyIndexByToken: [String: Int] = Dictionary(
        uniqueKeysWithValues: supportedFrequenciesHz.enumerated().map { (String($0.element), $0.offset) }
    )

    enum ImportError: LocalizedError, Equatable, Sendable {
        case unreadableFile
        case fileTooLarge
        case invalidEncoding
        case unsupportedFormat
        case emptyFile
        case invalidPreamp
        case missingFilters
        case invalidFilterNumber
        case unsupportedFilterType
        case unsupportedFrequency
        case duplicateFrequency
        case invalidGain
        case invalidQ
        case noNonZeroGains
        case qrPayloadTooLarge
        case pairingOrLinkQR
        case missingPreampQR

        var errorDescription: String? {
            switch self {
            case .unreadableFile: return "无法读取所选文件，请确认文件可用。"
            case .fileTooLarge: return "文件超过 64 KiB 上限，无法导入。"
            case .invalidEncoding: return "文件不是有效的 UTF-8 文本，无法解析。"
            case .unsupportedFormat: return "仅支持 AutoEQ 导出的纯英文 ParametricEQ.txt，不支持其他内容。"
            case .emptyFile: return "文件内容为空，未找到有效参数。"
            case .invalidPreamp: return "首行前级格式有误或超限（需为 Preamp: -60 到 0 dB）。"
            case .missingFilters: return "缺少滤波器行，至少需要 1 段非零参数。"
            case .invalidFilterNumber: return "滤波器编号须从 1 连续递增，且不超过 10 段。"
            case .unsupportedFilterType: return "仅支持 ON PK 类型的滤波器。"
            case .unsupportedFrequency: return "包含不支持的频率，仅支持 31–16000 Hz 标准十段。"
            case .duplicateFrequency: return "存在重复频段，每个标准频率最多设置一次。"
            case .invalidGain: return "增益须为 -6.0 到 +6.0 dB 内、最多一位小数的有效数值。"
            case .invalidQ: return "滤波器 Q 值必须为 1.41。"
            case .noNonZeroGains: return "文件中没有有效的非零增益，无法导入。"
            case .qrPayloadTooLarge:
                return "二维码内容超过 2048 字节上限，无法导入。请核对是否为 AutoEQ 十段参数码，或改用文件导入。"
            case .pairingOrLinkQR:
                return "这是网页链接或电脑联测配对码，不能在此导入十段 EQ。电脑联测请用主页右上角扫码入口；导入参数请扫描 Windows「AutoEQ」十段参数码，或改用文件导入。"
            case .missingPreampQR:
                return "该二维码缺少首行 Preamp（疑似外部接收器专用码）。请在 Windows 上改用「AutoEQ」码后重扫，或改用文件导入。"
            }
        }
    }

    let sourceFileName: String?
    let sourcePreampDB: Float
    let gains: [Float]
    let specifiedBands: [Bool]
    let specifiedBandCount: Int
    let activeBandCount: Int

    var displayName: String {
        guard let sourceFileName else { return "导入参数" }
        let stem = sourceFileName.lowercased().hasSuffix(".txt")
            ? String(sourceFileName.dropLast(4))
            : sourceFileName
        let cleaned = String.UnicodeScalarView(stem.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        let trimmed = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "导入参数" }
        return trimmed.count > 32 ? String(trimmed.prefix(32)) : trimmed
    }

    func localPreampDB(sampleRate: Double) -> Float {
        let value = EQPlan(gains: gains, sampleRate: sampleRate).preampDB
        return value == 0 ? 0 : value
    }

    func makeTemporaryPreset(saved: Date = Date()) -> PresetStore.Preset {
        PresetStore.Preset(id: UUID(), name: displayName, gains: gains, saved: saved, speakerName: nil)
    }

    static func formatPreampDB(_ value: Float) -> String {
        let safe: Float = value.isFinite ? min(0, value) : 0
        let normalized: Float = abs(safe) < 0.05 ? 0 : safe
        return String(format: "%.1f dB", locale: Locale(identifier: "en_US_POSIX"), normalized)
    }

    static func formatGainDB(_ value: Float) -> String {
        let safe: Float = value.isFinite ? value : 0
        let normalized: Float = abs(safe) < 0.05 ? 0 : safe
        return normalized == 0
            ? "0.0 dB"
            : String(format: "%+.1f dB", locale: Locale(identifier: "en_US_POSIX"), normalized)
    }

    /// 离开主线程执行有界读取与严格解码，避免 iCloud 文件阻塞 UI。
    static func loadAsync(from url: URL) async throws -> ParametricEQImport {
        try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try load(from: url)
        }.value
    }

    static func load(from url: URL) throws -> ParametricEQImport {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        } catch {
            throw ImportError.unreadableFile
        }
        return try parse(data: data, fileName: url.lastPathComponent)
    }

    static func parse(data: Data, fileName: String? = nil) throws -> ParametricEQImport {
        guard data.count <= maxBytes else { throw ImportError.fileTooLarge }
        guard let text = String(data: data, encoding: .utf8) else { throw ImportError.invalidEncoding }
        return try parse(text: text, fileName: fileName)
    }

    /// 解码 Windows 离线十段 EQ 二维码文本：限定 2048 UTF-8 字节，拒绝链接/联测码与缺前级外部接收器码，并复用 ParametricEQImport.parse。
    static func parseQRCode(_ text: String) throws -> ParametricEQImport {
        guard text.utf8.count <= maxQRBytes else { throw ImportError.qrPayloadTooLarge }
        if looksLikeURLOrPairingCode(text) { throw ImportError.pairingOrLinkQR }
        guard let lines = splitNonEmptyLines(text) else { throw ImportError.unsupportedFormat }
        guard let firstLine = lines.first else { throw ImportError.emptyFile }
        if looksLikeMissingPreampExternalReceiver(lines) { throw ImportError.missingPreampQR }
        guard splitTokens(firstLine).first == "Preamp:" else { throw ImportError.unsupportedFormat }
        return try parse(text: text, fileName: nil)
    }

    static func parse(text: String, fileName: String? = nil) throws -> ParametricEQImport {
        guard text.utf8.count <= maxBytes else { throw ImportError.fileTooLarge }
        guard let lines = splitNonEmptyLines(text) else { throw ImportError.unsupportedFormat }
        guard let firstLine = lines.first else { throw ImportError.emptyFile }

        let preampTokens = splitTokens(firstLine)
        guard preampTokens.count == 3, preampTokens[0] == "Preamp:", preampTokens[2] == "dB",
              let preampValue = parseDecimal(preampTokens[1], allowPlus: false, maxFractionDigits: nil),
              preampRange.contains(preampValue) else {
            throw ImportError.invalidPreamp
        }

        let filterLines = lines.dropFirst()
        guard !filterLines.isEmpty else { throw ImportError.missingFilters }

        var gains = [Float](repeating: 0, count: supportedFrequenciesHz.count)
        var specifiedBands = [Bool](repeating: false, count: supportedFrequenciesHz.count)
        var seenIndices = Set<Int>()

        for (offset, rawLine) in filterLines.enumerated() {
            let expected = offset + 1
            let tokens = splitTokens(rawLine)
            guard tokens.first == "Filter" else { throw ImportError.unsupportedFormat }
            guard expected <= supportedFrequenciesHz.count else { throw ImportError.invalidFilterNumber }
            guard tokens.count == 12 else { throw ImportError.unsupportedFormat }
            guard tokens[1] == "\(expected):" else { throw ImportError.invalidFilterNumber }
            guard tokens[2] == "ON", tokens[3] == "PK" else { throw ImportError.unsupportedFilterType }
            guard tokens[4] == "Fc", tokens[6] == "Hz", tokens[7] == "Gain", tokens[9] == "dB" else {
                throw ImportError.unsupportedFormat
            }
            guard let bandIndex = frequencyIndexByToken[tokens[5]] else { throw ImportError.unsupportedFrequency }
            guard seenIndices.insert(bandIndex).inserted else { throw ImportError.duplicateFrequency }
            guard let gainValue = parseDecimal(tokens[8], allowPlus: true, maxFractionDigits: 1),
                  gainRange.contains(gainValue) else {
                throw ImportError.invalidGain
            }
            guard tokens[10] == "Q", tokens[11] == "1.41" else { throw ImportError.invalidQ }

            let rounded = Float((gainValue * 10).rounded() / 10)
            gains[bandIndex] = rounded == 0 ? 0 : rounded
            specifiedBands[bandIndex] = true
        }

        let activeCount = gains.filter { abs($0) >= 0.05 }.count
        guard activeCount > 0 else { throw ImportError.noNonZeroGains }

        return ParametricEQImport(
            sourceFileName: fileName,
            sourcePreampDB: Float(preampValue == 0 ? 0 : preampValue),
            gains: gains,
            specifiedBands: specifiedBands,
            specifiedBandCount: filterLines.count,
            activeBandCount: activeCount
        )
    }

    private static func splitTokens(_ line: String) -> [String] {
        line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    }

    private static func looksLikeURLOrPairingCode(_ raw: String) -> Bool {
        let withoutBOM = raw.hasPrefix("\u{FEFF}") ? String(raw.dropFirst()) : raw
        let trimmed = withoutBOM.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let firstLineSlice = trimmed.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).first else {
            return false
        }
        let lower = firstLineSlice.trimmingCharacters(in: .whitespaces).lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www.")
            || lower.hasPrefix("autoeq:") || lower.hasPrefix("wifi:")
            || lower.hasPrefix("mailto:") || lower.hasPrefix("tel:")
            || lower.hasPrefix("sms:") || lower.hasPrefix("ftp://") || lower.hasPrefix("file://") {
            return true
        }
        if let schemeRange = lower.range(of: "://") {
            let scalars = Array(lower[..<schemeRange.lowerBound].unicodeScalars)
            if let first = scalars.first,
               (97...122).contains(first.value),
               scalars.allSatisfy({
                   (97...122).contains($0.value) || (48...57).contains($0.value)
                       || $0 == "+" || $0 == "-" || $0 == "."
               }) {
                return true
            }
        }
        return false
    }

    private static func isFilterLineHead(_ line: String) -> Bool {
        guard let head = splitTokens(line).first?.lowercased() else { return false }
        return head == "filter" || head == "filter:"
    }

    private static func looksLikeMissingPreampExternalReceiver(_ lines: [String]) -> Bool {
        guard let firstLine = lines.first else { return false }
        if isFilterLineHead(firstLine) { return true }
        if firstLine.hasPrefix("#") {
            return lines.dropFirst().contains { line in
                guard isFilterLineHead(line) else { return false }
                let tokens = splitTokens(line)
                return tokens.contains("Fc") && tokens.contains("Gain")
            }
        }
        return false
    }

    private static func splitNonEmptyLines(_ raw: String) -> [String]? {
        let scalars = Array(raw.unicodeScalars)
        var lines: [String] = []
        var current: [Unicode.Scalar] = []
        var i = scalars.first == "\u{FEFF}" ? 1 : 0
        while i < scalars.count {
            let s = scalars[i]
            if s == "\r" {
                guard i + 1 < scalars.count, scalars[i + 1] == "\n" else { return nil }
                if let trimmed = trimASCIISpaces(current) { lines.append(trimmed) }
                current.removeAll(keepingCapacity: true)
                i += 2
                continue
            }
            if s == "\n" {
                if let trimmed = trimASCIISpaces(current) { lines.append(trimmed) }
                current.removeAll(keepingCapacity: true)
                i += 1
                continue
            }
            guard s == "\t" || (s.value >= 0x20 && s.value <= 0x7E) else { return nil }
            current.append(s)
            i += 1
        }
        if let trimmed = trimASCIISpaces(current) { lines.append(trimmed) }
        return lines
    }

    private static func trimASCIISpaces(_ scalars: [Unicode.Scalar]) -> String? {
        var start = 0
        var end = scalars.count
        while start < end, scalars[start] == " " || scalars[start] == "\t" { start += 1 }
        while end > start, scalars[end - 1] == " " || scalars[end - 1] == "\t" { end -= 1 }
        guard start < end else { return nil }
        var view = String.UnicodeScalarView()
        view.reserveCapacity(end - start)
        view.append(contentsOf: scalars[start..<end])
        return String(view)
    }

    private static func parseDecimal(_ token: String, allowPlus: Bool, maxFractionDigits: Int?) -> Double? {
        let scalars = Array(token.unicodeScalars)
        guard !scalars.isEmpty else { return nil }
        var i = 0
        if scalars[0] == "-" {
            i = 1
        } else if scalars[0] == "+" {
            guard allowPlus else { return nil }
            i = 1
        }
        var intDigits = 0
        while i < scalars.count, scalars[i].value >= 48 && scalars[i].value <= 57 {
            intDigits += 1
            i += 1
        }
        guard intDigits > 0 else { return nil }
        if i < scalars.count {
            guard scalars[i] == "." else { return nil }
            i += 1
            var fracDigits = 0
            while i < scalars.count, scalars[i].value >= 48 && scalars[i].value <= 57 {
                fracDigits += 1
                i += 1
            }
            guard fracDigits > 0, i == scalars.count else { return nil }
            if let maxFractionDigits, fracDigits > maxFractionDigits { return nil }
        }
        guard let value = Double(token), value.isFinite else { return nil }
        return value == 0 ? 0 : value
    }
}

/// 预设库扫码导入状态机：串行管理扫码页、单次有效回调与关闭后过渡到预览，避免多 sheet 竞争与重复回调误导入。
struct QRImportSessionState: Equatable, Sendable {
    enum Step: Equatable, Sendable {
        case idle
        case scanning(sessionID: UUID)
        case preview(imported: ParametricEQImport)
    }

    private(set) var step: Step = .idle
    private(set) var pendingPreviewAfterDismiss: ParametricEQImport?
    private(set) var notice: String?

    var isScanning: Bool {
        if case .scanning = step { return true }
        return false
    }

    var activeSessionID: UUID? {
        if case .scanning(let id) = step { return id }
        return nil
    }

    var previewImport: ParametricEQImport? {
        if case .preview(let imported) = step { return imported }
        return nil
    }

    mutating func clearNotice() {
        notice = nil
    }

    /// 仅在空闲且未锁定时启动新一次扫码会话。
    @discardableResult
    mutating func beginScan(isLocked: Bool, sessionID: UUID = UUID()) -> UUID? {
        guard !isLocked else {
            cancel(clearNotice: false)
            notice = "测量或盲听进行中，暂不可扫码导入。"
            return nil
        }
        guard step == .idle, pendingPreviewAfterDismiss == nil else { return nil }
        notice = nil
        step = .scanning(sessionID: sessionID)
        return sessionID
    }

    /// 处理相机单次回调：同一会话仅接受首个有效回调，立即结束扫码并暂存合法结果等待 sheet 关闭后再打开预览。
    @discardableResult
    mutating func handleScannedCode(_ rawText: String, sessionID: UUID, isLocked: Bool) -> Bool {
        guard case .scanning(let activeID) = step, activeID == sessionID else { return false }
        step = .idle
        pendingPreviewAfterDismiss = nil
        guard !isLocked else {
            notice = "测量或盲听进行中，已取消扫码导入。"
            return true
        }
        do {
            pendingPreviewAfterDismiss = try ParametricEQImport.parseQRCode(rawText)
            notice = nil
        } catch let error as ParametricEQImport.ImportError {
            notice = error.localizedDescription
        } catch {
            notice = "无法解析二维码内容，请核对后重试或改用文件导入。"
        }
        return true
    }

    /// 处理相机授权拒绝或硬件错误：同一会话仅处理一次，清理扫码状态并提示改用文件导入。
    @discardableResult
    mutating func handleScannerError(_ message: String, sessionID: UUID) -> Bool {
        guard case .scanning(let activeID) = step, activeID == sessionID else { return false }
        step = .idle
        pendingPreviewAfterDismiss = nil
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            notice = "无法访问相机，可直接改用「从文件导入 ParametricEQ.txt」。"
        } else if trimmed.hasSuffix("。") {
            notice = "\(trimmed)可直接改用「从文件导入 ParametricEQ.txt」。"
        } else {
            notice = "\(trimmed)。可直接改用「从文件导入 ParametricEQ.txt」。"
        }
        return true
    }

    /// 在当前 sheet 完全关闭后调用：若存在待展示的合法扫码结果且未锁定，则稳定过渡到预览态。
    @discardableResult
    mutating func handleSheetDismissed(isLocked: Bool) -> ParametricEQImport? {
        if let pending = pendingPreviewAfterDismiss {
            pendingPreviewAfterDismiss = nil
            guard !isLocked else {
                step = .idle
                notice = "测量或盲听进行中，已取消扫码导入。"
                return nil
            }
            step = .preview(imported: pending)
            return pending
        }
        step = .idle
        return nil
    }

    /// 主动取消、切后台、页面消失或锁定态清理：丢弃当前扫码与待过渡预览，不误导入。
    mutating func cancel(clearNotice: Bool = false) {
        step = .idle
        pendingPreviewAfterDismiss = nil
        if clearNotice { notice = nil }
    }

    mutating func clearPendingTransition() {
        pendingPreviewAfterDismiss = nil
    }
}

@MainActor
final class PresetStore: ObservableObject {
    struct Preset: Codable, Identifiable, Equatable, Sendable {
        enum OutputMatch: Equatable, Sendable {
            case matched
            case mismatched(presetSpeaker: String, currentOutput: String)
            case unrecordedPreset
            case noCurrentOutput
        }

        static let maxSpeakerNameLength = 64

        let id: UUID
        let name: String
        let gains: [Float]
        let saved: Date
        let speakerName: String?

        init(id: UUID, name: String, gains: [Float], saved: Date, speakerName: String? = nil) {
            self.id = id
            self.name = name
            self.gains = gains
            self.saved = saved
            self.speakerName = speakerName
        }

        func outputMatch(currentOutputName: String?) -> OutputMatch {
            guard let current = PresetStore.normalizedSpeakerDisplayName(currentOutputName) else {
                return .noCurrentOutput
            }
            guard let recorded = PresetStore.normalizedSpeakerDisplayName(speakerName) else {
                return .unrecordedPreset
            }
            return recorded.caseInsensitiveCompare(current) == .orderedSame
                ? .matched
                : .mismatched(presetSpeaker: recorded, currentOutput: current)
        }
    }

    private struct Envelope: Codable {
        var version: Int
        var presets: [Preset]
    }

    @Published private(set) var presets: [Preset] = []
    @Published private(set) var errorMessage: String?

    private static let version = 1
    private static let maxCount = 24
    private static let gainCount = 10
    private static let maxBytes = 64 * 1024
    private static let gainRange: ClosedRange<Float> = -6...6

    private let fileURL: URL
    private let directoryURL: URL
    private var loadFailed = false

    nonisolated static func normalizedSpeakerDisplayName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = String.UnicodeScalarView(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        let trimmed = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count > Preset.maxSpeakerNameLength else { return trimmed }
        let truncated = String(trimmed.prefix(Preset.maxSpeakerNameLength)).trimmingCharacters(in: .whitespacesAndNewlines)
        return truncated.isEmpty ? nil : truncated
    }

    init(directory: URL? = nil) {
        let base = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("AutoEQ", isDirectory: true)
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("AutoEQ", isDirectory: true)
        directoryURL = base
        fileURL = base.appendingPathComponent("SpeakerPresets.json")
        load()
    }

    @discardableResult
    func save(name: String, gains: [Float], speakerName: String? = nil) -> Bool {
        guard !loadFailed else {
            errorMessage = "暂时无法读写预设，已保留原文件。"
            return false
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 32 else {
            errorMessage = "预设名称必须为 1 到 32 个字符。"
            return false
        }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            errorMessage = "预设名称不能包含控制字符。"
            return false
        }
        guard gains.count == Self.gainCount,
              gains.allSatisfy({ $0.isFinite && Self.gainRange.contains($0) }) else {
            errorMessage = "增益必须是 10 个位于 −6 到 +6 dB 之间的有效数值。"
            return false
        }
        guard !presets.contains(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            errorMessage = "已存在同名预设（不区分大小写）。"
            return false
        }
        guard presets.count < Self.maxCount else {
            errorMessage = "最多只能保存 24 个预设，请先删除旧预设。"
            return false
        }
        let entry = Preset(id: UUID(), name: trimmed, gains: gains, saved: Date(),
                           speakerName: Self.normalizedSpeakerDisplayName(speakerName))
        return commit([entry] + presets)
    }

    @discardableResult
    func delete(id: UUID) -> Bool {
        guard !loadFailed else {
            errorMessage = "预设文件已损坏或无法读取，为避免数据丢失，已禁止修改。"
            return false
        }
        guard presets.contains(where: { $0.id == id }) else {
            errorMessage = "未找到要删除的预设。"
            return false
        }
        return commit(presets.filter { $0.id != id })
    }

    private func commit(_ list: [Preset]) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(Envelope(version: Self.version, presets: list))
            guard data.count <= Self.maxBytes else {
                errorMessage = "预设数据过大，无法保存。"
                return false
            }
            #if os(iOS)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: fileURL, options: .atomic)
            #endif
            presets = list
            errorMessage = nil
            return true
        } catch {
            errorMessage = "保存预设失败，请检查存储空间后重试。"
            return false
        }
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let file = try FileHandle(forReadingFrom: fileURL)
            defer { try? file.close() }
            let data = try file.read(upToCount: Self.maxBytes + 1) ?? Data()
            guard data.count <= Self.maxBytes else { throw CocoaError(.fileReadTooLarge) }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let env = try decoder.decode(Envelope.self, from: data)
            guard env.version == Self.version, Self.isValid(env.presets) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            presets = env.presets.sorted { $0.saved > $1.saved }
        } catch {
            loadFailed = true
            presets = []
            errorMessage = "预设文件已损坏或无法读取，已保留原文件且暂不允许修改。"
        }
    }

    private static func isValid(_ list: [Preset]) -> Bool {
        guard list.count <= maxCount else { return false }
        var ids = Set<UUID>()
        var names = Set<String>()
        for p in list {
            let n = p.name
            guard n == n.trimmingCharacters(in: .whitespacesAndNewlines),
                  !n.isEmpty, n.count <= 32,
                  !n.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  p.gains.count == gainCount,
                  p.gains.allSatisfy({ $0.isFinite && gainRange.contains($0) }),
                  ids.insert(p.id).inserted,
                  names.insert(n.lowercased()).inserted else { return false }
            if let speaker = p.speakerName {
                guard speaker == speaker.trimmingCharacters(in: .whitespacesAndNewlines),
                      !speaker.isEmpty, speaker.count <= Preset.maxSpeakerNameLength,
                      !speaker.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                    return false
                }
            }
        }
        return true
    }
}
