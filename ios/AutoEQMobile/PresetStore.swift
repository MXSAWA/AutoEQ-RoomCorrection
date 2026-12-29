import Foundation
import Combine

@MainActor
final class PresetStore: ObservableObject {
    struct Preset: Codable, Identifiable, Equatable {
        let id: UUID
        let name: String
        let gains: [Float]
        let saved: Date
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
    func save(name: String, gains: [Float]) -> Bool {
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
        let entry = Preset(id: UUID(), name: trimmed, gains: gains, saved: Date())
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
            let fm = FileManager.default
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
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
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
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
        }
        return true
    }
}
