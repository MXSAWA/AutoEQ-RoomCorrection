import XCTest
@testable import AutoEQMobile

final class PresetTests: XCTestCase {
    func testBluetoothTransferIsShortLivedAndBoundToPhysicalRoute() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let gains: [Float] = [-6, 4, 1, -1, 0, -2, 1, 3, 2, 6]
        let id = "test-output-private-id"
        let text = try BluetoothTransfer.copyText(gains: gains, outputID: id, bluetooth: true, now: now)
        XCTAssertFalse(text.contains(id))
        XCTAssertNotEqual(text, try BluetoothTransfer.copyText(gains: gains, outputID: id, bluetooth: true, now: now))
        let preview = try BluetoothTransfer.preview(text, outputID: id, bluetooth: true, now: now.addingTimeInterval(299))
        XCTAssertEqual(preview.gains, gains)
        XCTAssertThrowsError(try preview.validate(outputID: id, bluetooth: false, now: now))
        XCTAssertThrowsError(try preview.validate(outputID: "other", bluetooth: true, now: now))
        XCTAssertThrowsError(try preview.validate(outputID: id, bluetooth: true, now: now.addingTimeInterval(300)))
        XCTAssertThrowsError(try BluetoothTransfer.preview(text, outputID: id, bluetooth: true, now: now.addingTimeInterval(-1)))
        XCTAssertThrowsError(try BluetoothTransfer.preview(text, outputID: nil, bluetooth: true, now: now))
    }

    func testBluetoothTransferFailsClosedOnInvalidOrEmptyPlans() throws {
        for values: [Float] in [[1], Array(repeating: 0, count: 10), Array(repeating: 6.1, count: 10),
                               Array(repeating: Float.nan, count: 10)] {
            XCTAssertThrowsError(try BluetoothTransfer.copyText(gains: values, outputID: "a", bluetooth: true))
        }
        let gains: [Float] = Array(repeating: -1, count: 10)
        XCTAssertThrowsError(try BluetoothTransfer.copyText(gains: gains, outputID: "a", bluetooth: false))
        XCTAssertThrowsError(try BluetoothTransfer.copyText(gains: gains, outputID: " ", bluetooth: true))
        let text = try BluetoothTransfer.copyText(gains: gains, outputID: "a", bluetooth: true)
        for invalid in ["", "AutoEQ.Bluetooth.1 {}", text + String(repeating: " ", count: 2049),
                        text.replacingOccurrences(of: "Bluetooth.1", with: "Bluetooth.2")] {
            XCTAssertThrowsError(try BluetoothTransfer.preview(invalid, outputID: "a", bluetooth: true))
        }
    }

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

    func testCrossPlatformParametricEQSampleAndLocalPreampRecomputation() throws {
        let sample = """
        Preamp: -3.8 dB
        Filter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41
        Filter 2: ON PK Fc 125 Hz Gain -3.4 dB Q 1.41
        """
        let imported = try ParametricEQImport.parse(text: sample, fileName: "ParametricEQ.txt")
        XCTAssertEqual(imported.sourceFileName, "ParametricEQ.txt")
        XCTAssertEqual(imported.displayName, "ParametricEQ")
        XCTAssertEqual(imported.sourcePreampDB, -3.8, accuracy: 0.001)
        XCTAssertEqual(imported.gains, [0, 2.2, -3.4, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(imported.specifiedBands, [false, true, true, false, false, false, false, false, false, false])
        XCTAssertEqual(imported.specifiedBandCount, 2)
        XCTAssertEqual(imported.activeBandCount, 2)

        let expectedLocal = EQPlan(gains: imported.gains, sampleRate: 48_000).preampDB
        XCTAssertEqual(imported.localPreampDB(sampleRate: 48_000), expectedLocal, accuracy: 0.001)

        // 文件中的 Preamp 变化不会叠加到本机重算前级上
        let deepPreamp = """
        Preamp: -24.5 dB
        Filter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41
        Filter 2: ON PK Fc 125 Hz Gain -3.4 dB Q 1.41
        """
        let importedDeep = try ParametricEQImport.parse(text: deepPreamp)
        XCTAssertEqual(importedDeep.sourcePreampDB, -24.5, accuracy: 0.001)
        XCTAssertEqual(importedDeep.localPreampDB(sampleRate: 48_000), expectedLocal, accuracy: 0.001)

        XCTAssertEqual(ParametricEQImport.formatPreampDB(-0.02), "0.0 dB")
        XCTAssertEqual(ParametricEQImport.formatPreampDB(-3.8), "-3.8 dB")
        XCTAssertEqual(ParametricEQImport.formatGainDB(2.2), "+2.2 dB")
        XCTAssertEqual(ParametricEQImport.formatGainDB(-3.4), "-3.4 dB")
        XCTAssertEqual(ParametricEQImport.formatGainDB(-0.0), "0.0 dB")
    }

    func testParametricEQAllowsBOMCRLFWhitespaceOptionalPlusAndBoundaries() throws {
        let text = "\u{FEFF}  \r\n" +
            "  Preamp:\t-60.0   dB  \r\n" +
            "\r\n" +
            "Filter 1: ON PK Fc 16000 Hz Gain -6 dB Q 1.41\r\n" +
            "  Filter 2:  ON  PK  Fc  63  Hz  Gain  +6.0  dB  Q  1.41 \t\r\n" +
            "Filter 3: ON PK Fc 31 Hz Gain 0.0 dB Q 1.41\r\n" +
            "Filter 4: ON PK Fc 125 Hz Gain +2.5 dB Q 1.41\r\n" +
            "Filter 5: ON PK Fc 250 Hz Gain -1.0 dB Q 1.41\r\n" +
            "Filter 6: ON PK Fc 500 Hz Gain 0 dB Q 1.41\r\n" +
            "Filter 7: ON PK Fc 1000 Hz Gain +0.5 dB Q 1.41\r\n" +
            "Filter 8: ON PK Fc 2000 Hz Gain -0.5 dB Q 1.41\r\n" +
            "Filter 9: ON PK Fc 4000 Hz Gain 1.5 dB Q 1.41\r\n" +
            "Filter 10: ON PK Fc 8000 Hz Gain -2.0 dB Q 1.41\r\n\r\n"

        let parsed = try ParametricEQImport.parse(text: text)
        XCTAssertEqual(parsed.sourcePreampDB, -60.0, accuracy: 0.001)
        XCTAssertEqual(parsed.gains, [0, 6.0, 2.5, -1.0, 0, 0.5, -0.5, 1.5, -2.0, -6.0])
        XCTAssertEqual(parsed.specifiedBandCount, 10)
        XCTAssertEqual(parsed.activeBandCount, 8)
        XCTAssertTrue(parsed.specifiedBands.allSatisfy { $0 })

        let zeroPreamp = try ParametricEQImport.parse(text: "Preamp: -0.0 dB\nFilter 1: ON PK Fc 125 Hz Gain -2 dB Q 1.41")
        XCTAssertEqual(zeroPreamp.sourcePreampDB, 0.0)
        XCTAssertEqual(zeroPreamp.gains[2], -2.0)
    }

    func testAcousticSummaryParametricEQPayloadRoundTrip() throws {
        let cases: [([Float], Double)] = [
            ([0, 2.2, -3.4, 0, 0, 0, 0, 0, 0, 0], 48_000),
            ([-2.5, 0, -3.5, 0, 0, 2.0, 0, 0, -1.5, 0], 48_000),
            ([-1.5, -3.0, -2.5, 0.5, 1.0, -0.5, 1.5, -1.0, 2.0, -2.0], 44_100),
            ([-3.2, 0, -4.5, 0, -1.8, 0, 0, 0, 0, 0], 48_000),
            ([0, 1.5, -2.0, 0, 0, 0, 0, 0, 0, 2.5], 32_000)
        ]
        for (gains, rate) in cases {
            let exported = try XCTUnwrap(AcousticSummary.parametricEQPayload(gains: gains, referenceSampleRate: rate))
            let decoded = try ParametricEQImport.parse(text: exported.text, fileName: "ParametricEQ.txt")
            XCTAssertEqual(decoded.sourcePreampDB, exported.preampDB, accuracy: 0.05)
            XCTAssertEqual(decoded.specifiedBandCount, exported.filterCount)
            XCTAssertEqual(decoded.activeBandCount, exported.filterCount)

            let reexported = try XCTUnwrap(AcousticSummary.parametricEQPayload(gains: decoded.gains, referenceSampleRate: rate))
            XCTAssertEqual(reexported.text, exported.text)
            XCTAssertEqual(reexported.preampDB, exported.preampDB, accuracy: 0.001)
            XCTAssertEqual(reexported.filterCount, exported.filterCount)
        }
    }

    func testParametricEQFileLoadEnforces64KiBLimitAndUTF8() async throws {
        let dir = folder
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let base = "Preamp: -3.8 dB\nFilter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41\nFilter 2: ON PK Fc 125 Hz Gain -3.4 dB Q 1.41\n"
        let exactLimitURL = dir.appendingPathComponent("exact.txt")
        let exactPadding = String(repeating: " ", count: ParametricEQImport.maxBytes - base.utf8.count)
        try Data((base + exactPadding).utf8).write(to: exactLimitURL)
        let exactParsed = try await ParametricEQImport.loadAsync(from: exactLimitURL)
        XCTAssertEqual(exactParsed.gains, [0, 2.2, -3.4, 0, 0, 0, 0, 0, 0, 0])

        let tooLargeURL = dir.appendingPathComponent("oversize.txt")
        let overPadding = String(repeating: " ", count: ParametricEQImport.maxBytes + 1 - base.utf8.count)
        try Data((base + overPadding).utf8).write(to: tooLargeURL)
        do {
            _ = try await ParametricEQImport.loadAsync(from: tooLargeURL)
            XCTFail("超过 64 KiB 应拒绝导入")
        } catch let error as ParametricEQImport.ImportError {
            XCTAssertEqual(error, .fileTooLarge)
            XCTAssertTrue(error.localizedDescription.contains("64 KiB"))
        }

        let badUTF8URL = dir.appendingPathComponent("bad_utf8.txt")
        try Data([0xFF, 0xFE, 0x41, 0x42]).write(to: badUTF8URL)
        XCTAssertThrowsError(try ParametricEQImport.load(from: badUTF8URL)) { error in
            XCTAssertEqual(error as? ParametricEQImport.ImportError, .invalidEncoding)
            XCTAssertTrue(error.localizedDescription.contains("UTF-8"))
        }

        let missingURL = dir.appendingPathComponent("does_not_exist.txt")
        XCTAssertThrowsError(try ParametricEQImport.load(from: missingURL)) { error in
            XCTAssertEqual(error as? ParametricEQImport.ImportError, .unreadableFile)
        }
    }

    func testParametricEQRejectsInvalidStatementsLimitsAndNeverEchoesRawInput() {
        func assertRejected(_ text: String,
                            expected: ParametricEQImport.ImportError,
                            forbiddenRawToken: String? = nil,
                            file: StaticString = #filePath,
                            line: UInt = #line) {
            XCTAssertThrowsError(try ParametricEQImport.parse(text: text), file: file, line: line) { error in
                XCTAssertEqual(error as? ParametricEQImport.ImportError, expected, file: file, line: line)
                let description = error.localizedDescription
                XCTAssertFalse(description.isEmpty, file: file, line: line)
                if let forbiddenRawToken {
                    XCTAssertFalse(description.contains(forbiddenRawToken),
                                   "错误提示不得回显原始文件内容: \(forbiddenRawToken)", file: file, line: line)
                }
            }
        }

        assertRejected("   \n\t\r\n ", expected: .emptyFile)
        assertRejected(AcousticSummary.exportText(gains: [0, 2.0, -3.0, 0, 0, 0, 0, 0, 0, 0], preampDB: -3.5),
                       expected: .unsupportedFormat)
        assertRejected("Preamp: -1.0 dB\rFilter 1: ON PK Fc 63 Hz Gain 1.0 dB Q 1.41", expected: .unsupportedFormat)
        assertRejected("Preamp: -1.0 dB\0\nFilter 1: ON PK Fc 63 Hz Gain 1.0 dB Q 1.41", expected: .unsupportedFormat)

        for badPreamp in ["Include: secret.txt", "Preamp: +0.0 dB", "Preamp: NaN dB", "Preamp: -inf dB",
                          "Preamp: -3,8 dB", "Preamp: -1e1 dB", "Preamp: 0.1 dB", "Preamp: -60.1 dB",
                          "Preamp: -3.8 dB # note"] {
            assertRejected("\(badPreamp)\nFilter 1: ON PK Fc 63 Hz Gain 1.0 dB Q 1.41",
                           expected: .invalidPreamp, forbiddenRawToken: "secret.txt")
        }
        assertRejected("Preamp: -3.8 dB", expected: .missingFilters)

        assertRejected("Preamp: -3.8 dB\nFilter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41\nInclude: /private/secret.txt",
                       expected: .unsupportedFormat, forbiddenRawToken: "/private/secret.txt")
        assertRejected("Preamp: -3.8 dB\nFilter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41\nPreamp: -1.0 dB",
                       expected: .unsupportedFormat)
        assertRejected("Preamp: -3.8 dB\nFilter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41 ; trailing",
                       expected: .unsupportedFormat, forbiddenRawToken: "trailing")

        for badNum in ["Filter 0: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41",
                       "Filter 2: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41",
                       "Filter 01: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41",
                       "Filter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41\nFilter 3: ON PK Fc 125 Hz Gain -3.4 dB Q 1.41"] {
            assertRejected("Preamp: -3.8 dB\n\(badNum)", expected: .invalidFilterNumber)
        }
        let elevenFilters = (["Preamp: -3.8 dB"] + ParametricEQImport.supportedFrequenciesHz.enumerated().map { idx, hz in
            "Filter \(idx + 1): ON PK Fc \(hz) Hz Gain -1.0 dB Q 1.41"
        } + ["Filter 11: ON PK Fc 100 Hz Gain -1.0 dB Q 1.41"]).joined(separator: "\n")
        assertRejected(elevenFilters, expected: .invalidFilterNumber)

        assertRejected("Preamp: -3.8 dB\nFilter 1: OFF PK Fc 63 Hz Gain 2.2 dB Q 1.41", expected: .unsupportedFilterType)
        assertRejected("Preamp: -3.8 dB\nFilter 1: ON LSC Fc 63 Hz Gain 2.2 dB Q 1.41", expected: .unsupportedFilterType)

        assertRejected("Preamp: -3.8 dB\nFilter 1: ON PK Fc SECRET_HZ Hz Gain 2.2 dB Q 1.41",
                       expected: .unsupportedFrequency, forbiddenRawToken: "SECRET_HZ")
        assertRejected("Preamp: -3.8 dB\nFilter 1: ON PK Fc 063 Hz Gain 2.2 dB Q 1.41", expected: .unsupportedFrequency)
        assertRejected("Preamp: -3.8 dB\nFilter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41\nFilter 2: ON PK Fc 63 Hz Gain -1.0 dB Q 1.41",
                       expected: .duplicateFrequency)

        for badGain in ["NaN", "inf", "-inf", "2,2", "2.", ".5", "1e0", "2.25", "6.1", "-6.1"] {
            assertRejected("Preamp: -3.8 dB\nFilter 1: ON PK Fc 63 Hz Gain \(badGain) dB Q 1.41", expected: .invalidGain)
        }
        assertRejected("Preamp: -3.8 dB\nFilter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 2.0", expected: .invalidQ)
        assertRejected("Preamp: -3.8 dB\nFilter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.414", expected: .invalidQ)
        assertRejected("Preamp: 0.0 dB\nFilter 1: ON PK Fc 63 Hz Gain 0.0 dB Q 1.41\nFilter 2: ON PK Fc 125 Hz Gain -0.0 dB Q 1.41",
                       expected: .noNonZeroGains)
    }

    @MainActor
    func testLegacyPresetDecodingSpeakerNamePersistenceAndOutputMismatch() async throws {
        let dir = folder
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("SpeakerPresets.json")

        // 旧版无 speakerName 字段的 JSON 必须可正常解码
        let legacyID = UUID()
        let legacyJSON = """
        {"version":1,"presets":[{"id":"\(legacyID.uuidString)","name":"旧客厅","gains":[0,1.5,-2,0,0,0,0,0,0,0],"saved":"2026-01-10T08:00:00Z"}]}
        """
        try Data(legacyJSON.utf8).write(to: file)

        let store = PresetStore(directory: dir)
        XCTAssertNil(store.errorMessage)
        let legacy = try XCTUnwrap(store.presets.first)
        XCTAssertEqual(legacy.id, legacyID)
        XCTAssertEqual(legacy.name, "旧客厅")
        XCTAssertNil(legacy.speakerName)
        XCTAssertEqual(legacy.outputMatch(currentOutputName: "Bose SoundLink"), .unrecordedPreset)
        XCTAssertEqual(legacy.outputMatch(currentOutputName: nil), .noCurrentOutput)

        // 既有初始化签名保持兼容
        let compatPreset = PresetStore.Preset(id: UUID(), name: "兼容签名", gains: [Float](repeating: 0, count: 10), saved: Date())
        XCTAssertNil(compatPreset.speakerName)

        // 新预设仅保存清洗后的设备显示名（不保存设备 ID），并可跨重启还原
        let gains: [Float] = [0, 2.2, -3.4, 0, 0, 0, 0, 0, 0, 0]
        XCTAssertTrue(store.save(name: "书房近场", gains: gains, speakerName: "  Bose SoundLink\n "))
        XCTAssertTrue(store.save(name: "无设备名", gains: gains, speakerName: "   "))

        let reloaded = PresetStore(directory: dir)
        let study = try XCTUnwrap(reloaded.presets.first { $0.name == "书房近场" })
        let unnamed = try XCTUnwrap(reloaded.presets.first { $0.name == "无设备名" })
        XCTAssertEqual(study.speakerName, "Bose SoundLink")
        XCTAssertNil(unnamed.speakerName)

        XCTAssertEqual(study.outputMatch(currentOutputName: "Bose SoundLink"), .matched)
        XCTAssertEqual(study.outputMatch(currentOutputName: " bose soundlink "), .matched)
        XCTAssertEqual(study.outputMatch(currentOutputName: "JBL Charge 5"),
                       .mismatched(presetSpeaker: "Bose SoundLink", currentOutput: "JBL Charge 5"))
        XCTAssertEqual(study.outputMatch(currentOutputName: "   "), .noCurrentOutput)

        // 损坏的 speakerName（含控制字符）不得覆盖原文件
        let corruptDir = folder
        defer { try? FileManager.default.removeItem(at: corruptDir) }
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        let corruptFile = corruptDir.appendingPathComponent("SpeakerPresets.json")
        let corruptData = Data("""
        {"version":1,"presets":[{"id":"\(UUID().uuidString)","name":"坏记录","gains":[0,0,0,0,0,0,0,0,0,0],"saved":"2026-01-10T08:00:00Z","speakerName":"Bad\\nSpeaker"}]}
        """.utf8)
        try corruptData.write(to: corruptFile)
        let corruptStore = PresetStore(directory: corruptDir)
        XCTAssertNotNil(corruptStore.errorMessage)
        XCTAssertFalse(corruptStore.save(name: "New", gains: gains, speakerName: "OK"))
        XCTAssertEqual(try Data(contentsOf: corruptFile), corruptData)
    }

    @MainActor
    func testLocalPlayerLoadPresetProtectsMeasurementBlindTestAndRouteChanges() async throws {
        let dir = folder
        defer { try? FileManager.default.removeItem(at: dir) }

        let btA = LocalPlayer.Output(id: "bt-a", name: "Desk BT", isBluetooth: true)
        let btB = LocalPlayer.Output(id: "bt-b", name: "Living BT", isBluetooth: true)
        var currentOutput: LocalPlayer.Output? = btA
        let player = LocalPlayer(outputProvider: { currentOutput })

        let base = TargetProfile.default.targetDB(for: SpeakerProbe.bands).map { $0 - 30.0 }
        let poor = [Bool](repeating: false, count: 10)
        var boosted = base
        boosted[2] += 5.0
        let mainTake = SpeakerTake(report: SpeakerProbe.makeReport(measured: boosted, poor: poor), systemVolume: 0.3, rate: 48_000)
        let verifyTake = SpeakerTake(report: SpeakerProbe.makeReport(measured: base, poor: poor), systemVolume: 0.3, rate: 48_000)
        player.apply(mainTake, outputID: btA.id, role: .main)
        player.apply(verifyTake, outputID: btA.id, role: .verify)
        let measuredGains = player.gains
        XCTAssertNotNil(player.measurement)
        XCTAssertNotNil(player.verification)

        let imported = try ParametricEQImport.parse(text: """
        Preamp: -20.0 dB
        Filter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41
        Filter 2: ON PK Fc 125 Hz Gain -3.4 dB Q 1.41
        """, fileName: "ParametricEQ.txt")
        let tempPreset = imported.makeTemporaryPreset()

        // 1. 盲听进行中禁止载入且不打断盲听、不丢失测量
        player.startBlindTest(compareMode: .full, roundOrders: [true, false, true])
        XCTAssertFalse(player.loadPreset(tempPreset, expectedOutputID: btA.id))
        XCTAssertNotNil(player.blindTest)
        XCTAssertEqual(player.gains, measuredGains)
        XCTAssertNotNil(player.measurement)
        XCTAssertNotNil(player.verification)
        player.cancelBlindTest(silent: true)

        // 2. 六轮音色偏好测试进行中同样禁止载入
        player.startTonePreferenceTest(firstIsBoostOrders: [true, false, true, false, true, false])
        XCTAssertFalse(player.loadPreset(tempPreset, expectedOutputID: btA.id))
        XCTAssertNotNil(player.toneTest)
        XCTAssertEqual(player.gains, measuredGains)
        player.cancelTonePreferenceTest(silent: true)

        // 3. 无效预设不得覆盖已有测量与增益
        let badPreset = PresetStore.Preset(id: UUID(), name: "Bad", gains: [Float](repeating: 9.0, count: 10), saved: Date())
        XCTAssertFalse(player.loadPreset(badPreset, expectedOutputID: btA.id))
        XCTAssertEqual(player.gains, measuredGains)
        XCTAssertNotNil(player.measurement)
        XCTAssertNotNil(player.verification)

        // 4. 预期输出与当前输出不符时禁止载入，已有测量与设置无损保留
        XCTAssertFalse(player.loadPreset(tempPreset, expectedOutputID: btB.id))
        XCTAssertEqual(player.gains, measuredGains)
        XCTAssertNotNil(player.measurement)
        XCTAssertNotNil(player.verification)

        // 5. 合法确认载入：替换十段增益、清除旧测量/复测、按本机 EQPlan 重算前级（不叠加文件前级）、不自动播放
        XCTAssertTrue(player.loadPreset(tempPreset, expectedOutputID: btA.id))
        XCTAssertEqual(player.gains, imported.gains)
        XCTAssertNil(player.measurement)
        XCTAssertNil(player.verification)
        XCTAssertEqual(player.auditionMode, .full)
        XCTAssertEqual(player.preampDB, imported.localPreampDB(sampleRate: player.activeSampleRate), accuracy: 0.001)
        XCTAssertFalse(player.isPlaying)

        // 6. 载入后仍可保存到本机预设库并记录当前设备显示名
        let store = PresetStore(directory: dir)
        XCTAssertTrue(store.save(name: "跨端导入方案", gains: player.gains, speakerName: player.output?.name))
        let saved = try XCTUnwrap(PresetStore(directory: dir).presets.first)
        XCTAssertEqual(saved.gains, imported.gains)
        XCTAssertEqual(saved.speakerName, btA.name)

        // 7. 未连接输出或路由变化（手动参数场景）拒绝载入且不覆盖手动设置
        let manualPlayer = LocalPlayer(outputProvider: { currentOutput })
        manualPlayer.setBand(4, -2.5)
        currentOutput = nil
        XCTAssertFalse(manualPlayer.loadPreset(tempPreset))
        XCTAssertEqual(manualPlayer.gains[4], -2.5, accuracy: 0.001)

        currentOutput = btB
        XCTAssertFalse(manualPlayer.loadPreset(tempPreset, expectedOutputID: btA.id))
        XCTAssertEqual(manualPlayer.gains[4], -2.5, accuracy: 0.001)
    }

    func testQRImportMatchesFileImportForCrossPlatformSampleTenBandAndCRLF() throws {
        let sample = """
        Preamp: -3.8 dB
        Filter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41
        Filter 2: ON PK Fc 125 Hz Gain -3.4 dB Q 1.41
        """
        let fromQR = try ParametricEQImport.parseQRCode(sample)
        let fromText = try ParametricEQImport.parse(text: sample)
        let fromFile = try ParametricEQImport.parse(text: sample, fileName: "ParametricEQ.txt")
        XCTAssertEqual(fromQR, fromText)
        XCTAssertEqual(fromQR.sourcePreampDB, fromFile.sourcePreampDB, accuracy: 0.001)
        XCTAssertEqual(fromQR.gains, [0, 2.2, -3.4, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(fromQR.gains, fromFile.gains)
        XCTAssertEqual(fromQR.specifiedBands, fromFile.specifiedBands)
        XCTAssertEqual(fromQR.specifiedBandCount, fromFile.specifiedBandCount)
        XCTAssertEqual(fromQR.activeBandCount, fromFile.activeBandCount)
        XCTAssertEqual(fromQR.localPreampDB(sampleRate: 48_000), fromFile.localPreampDB(sampleRate: 48_000), accuracy: 0.001)

        // 十段满载 + CRLF 与文件解析结果完全一致
        let fullGains: [Float] = [-1.5, 2.2, -3.4, 1.0, -0.5, 1.8, -2.0, 0.5, -1.2, 2.5]
        let crlfLines = ["Preamp: -4.2 dB"] + ParametricEQImport.supportedFrequenciesHz.enumerated().map { idx, hz in
            let gainText = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), fullGains[idx])
            return "Filter \(idx + 1): ON PK Fc \(hz) Hz Gain \(gainText) dB Q 1.41"
        }
        let crlfPayload = crlfLines.joined(separator: "\r\n") + "\r\n"
        XCTAssertLessThanOrEqual(crlfPayload.utf8.count, ParametricEQImport.maxQRBytes)
        let qrFull = try ParametricEQImport.parseQRCode(crlfPayload)
        let fileFull = try ParametricEQImport.parse(text: crlfPayload, fileName: "ParametricEQ.txt")
        XCTAssertEqual(qrFull.gains, fullGains)
        XCTAssertEqual(qrFull.gains, fileFull.gains)
        XCTAssertEqual(qrFull.specifiedBandCount, 10)
        XCTAssertEqual(qrFull.activeBandCount, 10)
        XCTAssertEqual(qrFull.localPreampDB(sampleRate: 48_000), fileFull.localPreampDB(sampleRate: 48_000), accuracy: 0.001)

        // 导出的 ParametricEQ 文本经扫码解码与文件解码一致
        let exported = try XCTUnwrap(AcousticSummary.parametricEQPayload(gains: fullGains, referenceSampleRate: 48_000))
        XCTAssertEqual(try ParametricEQImport.parseQRCode(exported.text), try ParametricEQImport.parse(text: exported.text))
    }

    func testQRImportRejectsPairingLinksMissingPreampGarbledAndOversizeWithoutEchoingRawText() throws {
        func assertQRRejected(_ raw: String,
                              expected: ParametricEQImport.ImportError,
                              requiredHint: String? = nil,
                              forbiddenRawToken: String? = nil,
                              file: StaticString = #filePath,
                              line: UInt = #line) {
            XCTAssertThrowsError(try ParametricEQImport.parseQRCode(raw), file: file, line: line) { error in
                XCTAssertEqual(error as? ParametricEQImport.ImportError, expected, file: file, line: line)
                let description = error.localizedDescription
                XCTAssertFalse(description.isEmpty, file: file, line: line)
                if let requiredHint {
                    XCTAssertTrue(description.contains(requiredHint),
                                  "提示应包含引导关键词「\(requiredHint)」: \(description)", file: file, line: line)
                }
                if let forbiddenRawToken {
                    XCTAssertFalse(description.contains(forbiddenRawToken),
                                   "错误提示不得回显二维码原文: \(forbiddenRawToken)", file: file, line: line)
                }
            }
        }

        // 错误配对码与链接：拒绝并引导使用右上角联测
        let pairingCode = "https://192.168.1.20:54321/#" + String(repeating: "A", count: 43) + "." + String(repeating: "a", count: 64)
        assertQRRejected(pairingCode, expected: .pairingOrLinkQR, requiredHint: "右上角", forbiddenRawToken: "192.168.1.20")
        assertQRRejected("https://example.com/secret_path", expected: .pairingOrLinkQR, requiredHint: "右上角", forbiddenRawToken: "secret_path")
        assertQRRejected("http://192.168.1.1/eq", expected: .pairingOrLinkQR, requiredHint: "右上角", forbiddenRawToken: "192.168.1.1")
        assertQRRejected("autoeq://pair/secret_token", expected: .pairingOrLinkQR, requiredHint: "右上角", forbiddenRawToken: "secret_token")
        assertQRRejected("WIFI:T:WPA;S:StudioNet;P:SuperSecret;;", expected: .pairingOrLinkQR, requiredHint: "右上角", forbiddenRawToken: "SuperSecret")

        // 缺前级的外部接收器专用码：拒绝并提示改用「AutoEQ」码
        assertQRRejected(
            "Filter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41\nFilter 2: ON PK Fc 125 Hz Gain -3.4 dB Q 1.41",
            expected: .missingPreampQR,
            requiredHint: "AutoEQ",
            forbiddenRawToken: "Filter 1"
        )
        assertQRRejected(
            "Filter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41\r\nFilter 2: ON PK Fc 125 Hz Gain -3.4 dB Q 1.41\r\n",
            expected: .missingPreampQR,
            requiredHint: "AutoEQ"
        )
        assertQRRejected(
            "Filter: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41",
            expected: .missingPreampQR,
            requiredHint: "AutoEQ"
        )

        // 乱码、控制字符、空白与任意文本
        assertQRRejected("乱码内容_SECRET_999 🎵", expected: .unsupportedFormat, forbiddenRawToken: "SECRET_999")
        assertQRRejected("NOT_EQ_SECRET_TOKEN", expected: .unsupportedFormat, forbiddenRawToken: "SECRET_TOKEN")
        assertQRRejected("Preamp: -3.8 dB\0\nFilter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41", expected: .unsupportedFormat)
        assertQRRejected("Preamp: -3.8 dB\rFilter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41", expected: .unsupportedFormat)
        assertQRRejected("   \r\n\t ", expected: .emptyFile)

        // 长度边界：恰好 2048 字节允许，2049 字节拒绝
        let base = "Preamp: -3.8 dB\nFilter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41\nFilter 2: ON PK Fc 125 Hz Gain -3.4 dB Q 1.41\n"
        let exact2048 = base + String(repeating: " ", count: ParametricEQImport.maxQRBytes - base.utf8.count)
        XCTAssertEqual(exact2048.utf8.count, ParametricEQImport.maxQRBytes)
        let parsedExact = try ParametricEQImport.parseQRCode(exact2048)
        XCTAssertEqual(parsedExact.gains, [0, 2.2, -3.4, 0, 0, 0, 0, 0, 0, 0])

        let over2049 = exact2048 + " "
        XCTAssertEqual(over2049.utf8.count, ParametricEQImport.maxQRBytes + 1)
        assertQRRejected(over2049, expected: .qrPayloadTooLarge, forbiddenRawToken: "Filter 1")
        assertQRRejected("https://example.com/" + String(repeating: "x", count: ParametricEQImport.maxQRBytes),
                         expected: .qrPayloadTooLarge, forbiddenRawToken: "example.com")
    }

    @MainActor
    func testQRImportSessionStateHandlesCancelDuplicateCallbacksLockAndPlayerSafety() async throws {
        let btA = LocalPlayer.Output(id: "bt-a", name: "Desk BT", isBluetooth: true)
        let btB = LocalPlayer.Output(id: "bt-b", name: "Living BT", isBluetooth: true)
        var currentOutput: LocalPlayer.Output? = btA
        let player = LocalPlayer(outputProvider: { currentOutput })

        let base = TargetProfile.default.targetDB(for: SpeakerProbe.bands).map { $0 - 30.0 }
        let poor = [Bool](repeating: false, count: 10)
        var boosted = base
        boosted[2] += 5.0
        let mainTake = SpeakerTake(report: SpeakerProbe.makeReport(measured: boosted, poor: poor), systemVolume: 0.3, rate: 48_000)
        let verifyTake = SpeakerTake(report: SpeakerProbe.makeReport(measured: base, poor: poor), systemVolume: 0.3, rate: 48_000)
        player.apply(mainTake, outputID: btA.id, role: .main)
        player.apply(verifyTake, outputID: btA.id, role: .verify)
        let initialGains = player.gains
        let initialPreampDB = player.preampDB
        let zeroGains = [Float](repeating: 0, count: 10)
        XCTAssertNotEqual(initialGains, zeroGains)
        XCTAssertNotNil(player.measurement)
        XCTAssertNotNil(player.verification)

        let sampleA = """
        Preamp: -3.8 dB
        Filter 1: ON PK Fc 63 Hz Gain 2.2 dB Q 1.41
        Filter 2: ON PK Fc 125 Hz Gain -3.4 dB Q 1.41
        """
        let sampleB = """
        Preamp: -2.0 dB
        Filter 1: ON PK Fc 250 Hz Gain -2.0 dB Q 1.41
        """

        // 1. 取消扫码后，迟到的有效回调不会误导入或打开预览
        var state = QRImportSessionState()
        let cancelledID = try XCTUnwrap(state.beginScan(isLocked: false))
        XCTAssertTrue(state.isScanning)
        state.cancel()
        XCTAssertEqual(state.step, .idle)
        XCTAssertFalse(state.handleScannedCode(sampleA, sessionID: cancelledID, isLocked: false))
        XCTAssertNil(state.handleSheetDismissed(isLocked: false))
        XCTAssertEqual(state.step, .idle)
        XCTAssertEqual(player.gains, initialGains)
        XCTAssertNotNil(player.measurement)

        // 2. 连续重复回调仅受理首次，先结束扫码，待 scanner dismiss 后再进入预览
        let scanID = try XCTUnwrap(state.beginScan(isLocked: false))
        XCTAssertTrue(state.handleScannedCode(sampleA, sessionID: scanID, isLocked: false))
        XCTAssertEqual(state.step, .idle)
        XCTAssertNotNil(state.pendingPreviewAfterDismiss)
        // 重复回调与后续错误回调均被忽略，不覆盖首个结果
        XCTAssertFalse(state.handleScannedCode(sampleB, sessionID: scanID, isLocked: false))
        XCTAssertFalse(state.handleScannerError("相机异常", sessionID: scanID))
        XCTAssertNil(state.notice)

        let previewed = try XCTUnwrap(state.handleSheetDismissed(isLocked: false))
        XCTAssertEqual(previewed.gains, [0, 2.2, -3.4, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(state.previewImport, previewed)
        // 仅打开预览时不得提前改写播放器测量或增益
        XCTAssertEqual(player.gains, initialGains)
        XCTAssertNotNil(player.measurement)

        // 预览关闭回到空闲，旧回调仍被忽略
        XCTAssertNil(state.handleSheetDismissed(isLocked: false))
        XCTAssertEqual(state.step, .idle)
        XCTAssertFalse(state.handleScannedCode(sampleB, sessionID: scanID, isLocked: false))

        // 3. 首次扫描无效码后紧跟合法回调不会误入预览，也不影响已有测量
        let invalidScanID = try XCTUnwrap(state.beginScan(isLocked: false))
        XCTAssertTrue(state.handleScannedCode("https://192.168.1.9:5000/#invalid", sessionID: invalidScanID, isLocked: false))
        XCTAssertNil(state.pendingPreviewAfterDismiss)
        XCTAssertTrue(state.notice?.contains("右上角") == true)
        XCTAssertFalse(state.handleScannedCode(sampleA, sessionID: invalidScanID, isLocked: false))
        XCTAssertNil(state.handleSheetDismissed(isLocked: false))
        XCTAssertEqual(player.gains, initialGains)
        XCTAssertNotNil(player.measurement)

        // 4. 相机权限拒绝提示直接改用文件导入
        let deniedID = try XCTUnwrap(state.beginScan(isLocked: false))
        XCTAssertTrue(state.handleScannerError("未获得相机权限，请在设置中开启", sessionID: deniedID))
        XCTAssertEqual(state.step, .idle)
        XCTAssertTrue(state.notice?.contains("从文件导入") == true)

        // 5. 测量忙态/盲听锁定阻止启动扫码，且在 dismiss 过渡前锁定时丢弃待预览项
        XCTAssertNil(state.beginScan(isLocked: true))
        XCTAssertEqual(state.step, .idle)
        let lockRaceID = try XCTUnwrap(state.beginScan(isLocked: false))
        XCTAssertTrue(state.handleScannedCode(sampleA, sessionID: lockRaceID, isLocked: false))
        XCTAssertNil(state.handleSheetDismissed(isLocked: true))
        XCTAssertEqual(state.step, .idle)
        XCTAssertNil(state.pendingPreviewAfterDismiss)

        // 6a. 真实输出仍为 A、仅传入过期输出 ID（btB）：拒绝载入，原 A 校正与测量/复测记录不变
        XCTAssertFalse(player.loadPreset(previewed.makeTemporaryPreset(), expectedOutputID: btB.id))
        XCTAssertEqual(player.output, btA)
        XCTAssertEqual(player.gains, initialGains)
        XCTAssertEqual(player.preampDB, initialPreampDB, accuracy: 0.001)
        XCTAssertNotNil(player.measurement)
        XCTAssertNotNil(player.verification)
        XCTAssertFalse(player.isPlaying)

        // 6b. 真实输出切换为 B 后，用记录 A 的过期预览确认载入：拒绝套用预览，且 refreshOutput() 先清零保护 B，不沿用 A 方案
        currentOutput = btB
        XCTAssertFalse(player.loadPreset(previewed.makeTemporaryPreset(), expectedOutputID: btA.id))
        XCTAssertEqual(player.output, btB)
        XCTAssertNotEqual(player.gains, previewed.gains)
        XCTAssertNotEqual(player.gains, initialGains)
        XCTAssertEqual(player.gains, zeroGains)
        XCTAssertEqual(player.preampDB, 0, accuracy: 0.001)
        XCTAssertNil(player.measurement)
        XCTAssertNil(player.verification)
        XCTAssertFalse(player.isPlaying)

        // 6c. 切回 A 后仅刷新不得自动恢复旧方案；用户在 A 重新扫码、打开新预览并单独确认后再验证与文件导入一致
        currentOutput = btA
        player.refreshOutput()
        XCTAssertEqual(player.output, btA)
        XCTAssertEqual(player.gains, zeroGains)
        XCTAssertEqual(player.preampDB, 0, accuracy: 0.001)
        XCTAssertNil(player.measurement)
        XCTAssertNil(player.verification)
        XCTAssertFalse(player.isPlaying)

        let rescanID = try XCTUnwrap(state.beginScan(isLocked: false))
        XCTAssertTrue(state.handleScannedCode(sampleA, sessionID: rescanID, isLocked: false))
        let freshPreview = try XCTUnwrap(state.handleSheetDismissed(isLocked: false))
        XCTAssertEqual(state.previewImport, freshPreview)
        XCTAssertEqual(player.gains, zeroGains)
        XCTAssertEqual(player.preampDB, 0, accuracy: 0.001)

        let fileImported = try ParametricEQImport.parse(text: sampleA, fileName: "ParametricEQ.txt")
        XCTAssertTrue(player.loadPreset(freshPreview.makeTemporaryPreset(), expectedOutputID: btA.id))
        XCTAssertEqual(player.output, btA)
        XCTAssertEqual(player.gains, fileImported.gains)
        XCTAssertEqual(player.preampDB, fileImported.localPreampDB(sampleRate: player.activeSampleRate), accuracy: 0.001)
        XCTAssertNil(player.measurement)
        XCTAssertNil(player.verification)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(state.handleSheetDismissed(isLocked: false))
        XCTAssertEqual(state.step, .idle)
    }
}
