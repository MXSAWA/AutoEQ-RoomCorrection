import XCTest
@testable import AutoEQMobile

final class PresetTests: XCTestCase {
    private var folder: URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    @MainActor
    func testSaveAndDeleteAcrossLaunches() async throws {
        let url = folder
        defer { try? FileManager.default.removeItem(at: url) }
        let store = PresetStore(directory: url)
        let gains: [Float] = [0, 1.5, -3, 1, 2, -4, 0, 0, 4.5, 6]
        XCTAssertTrue(store.save(name: "  书房  ", gains: gains))
        let second = PresetStore(directory: url)
        let preset = try XCTUnwrap(second.presets.first)
        XCTAssertEqual(preset.name, "书房")
        XCTAssertEqual(preset.gains, gains)
        XCTAssertTrue(second.delete(id: preset.id))
        XCTAssertTrue(PresetStore(directory: url).presets.isEmpty)
    }

    @MainActor
    func testInvalidPresetCannotReplaceGoodOne() async {
        let url = folder
        defer { try? FileManager.default.removeItem(at: url) }
        let store = PresetStore(directory: url)
        let valid = [Float](repeating: 0, count: 10)
        XCTAssertTrue(store.save(name: "Desk", gains: valid))
        for name in [" desk ", " ", "x\ny", String(repeating: "A", count: 33)] {
            XCTAssertFalse(store.save(name: name, gains: valid))
        }
        XCTAssertFalse(store.save(name: "Empty", gains: []))
        for value: Float in [.infinity, -.infinity, .nan, 7, -7] {
            XCTAssertFalse(store.save(name: "Test", gains: Array(repeating: value, count: 10)))
        }
        XCTAssertEqual(PresetStore(directory: url).presets.map(\.name), ["Desk"])
    }

    @MainActor
    func testCorruptPresetDataIsPreserved() async throws {
        let url = folder
        defer { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let file = url.appendingPathComponent("SpeakerPresets.json")
        let original = Data("invalid".utf8)
        try original.write(to: file)
        let store = PresetStore(directory: url)
        XCTAssertNotNil(store.errorMessage)
        XCTAssertFalse(store.save(name: "Desk", gains: .init(repeating: 0, count: 10)))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testVerificationUsesOnlySharedBandsAndSameLevel() throws {
        func take(_ values: [Double], volume: Float = 0.2, rate: Int = 48_000, skip: Int) -> SpeakerTake {
            let report = SpeakerProbe.Report(relativeDB: values, targetDB: Array(repeating: 0, count: 10),
                                             trusted: (0..<10).map { $0 != skip },
                                             gains: Array(repeating: 0, count: 10))
            return SpeakerTake(report: report, systemVolume: volume, rate: rate)
        }
        let values: [Double] = [-90, -2, 2, 2, 2, 2, 2, 2, 2, 40]
        let first = take(values, skip: 0)
        let next = take(values.map { $0 / 2 }, skip: 9)
        let result = try XCTUnwrap(Verification(reference: first, measured: next))
        XCTAssertEqual(result.included, Array(1...8))
        XCTAssertEqual(result.beforeDB, 2)
        XCTAssertEqual(result.afterDB, 1)
        XCTAssertNil(Verification(reference: first, measured: take(values, volume: 0.28, skip: 0)))
        XCTAssertNil(Verification(reference: first, measured: take(values, rate: 44_100, skip: 0)))
    }
}
