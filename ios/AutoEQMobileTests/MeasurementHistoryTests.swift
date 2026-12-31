import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#endif
@testable import AutoEQMobile

final class MeasurementHistoryTests: XCTestCase {
    private let allTrustedPoor = [Bool](repeating: false, count: 10)

    private func makeTempDirectory() throws -> URL {
        let token = UUID().uuidString
        let base = FileManager.default.temporaryDirectory.standardizedFileURL
        let dir = base.appendingPathComponent("AutoEQHistoryTests-\(token)", isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func cleanupTempDirectory(_ dir: URL) {
        let base = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let target = dir.standardizedFileURL.path
        guard target.hasPrefix(base + "/AutoEQHistoryTests-"), target != base else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeTake(
        offsets: [Double],
        poor: [Bool]? = nil,
        profile: TargetProfile = .default,
        volume: Float = 0.35,
        rate: Int = 48_000
    ) -> SpeakerTake {
        let target = profile.targetDB(for: SpeakerProbe.bands)
        let measured = SpeakerProbe.bands.indices.map { target[$0] + offsets[$0] - 30.0 }
        let report = SpeakerProbe.makeReport(
            measured: measured,
            poor: poor ?? allTrustedPoor,
            profile: profile,
            sampleRate: Double(rate)
        )
        return SpeakerTake(report: report, systemVolume: volume, rate: rate)
    }

    private func parseJSONObject(
        _ text: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> [String: Any] {
        let data = try XCTUnwrap(text.data(using: .utf8), file: file, line: line)
        let obj = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(obj as? [String: Any], file: file, line: line)
    }

    @MainActor
    func testCaptureSinglePointFullPlanIndependentOfBypassAndPlaybackRate() throws {
        let bt = LocalPlayer.Output(id: "bt-uid-441", name: "Studio Monitor BT", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })

        let poorMain = [true, false, false, false, false, false, false, false, false, false]
        let main = makeTake(
            offsets: [0, -1.5, 5.2, -2.0, 0, 0, 0, 2.5, -1.8, -3.5],
            poor: poorMain,
            volume: 0.35,
            rate: 44_100
        )
        player.apply(main, outputID: bt.id, role: .main)
        player.setBand(3, 2.4)
        player.setAuditionMode(.original)

        let savedAt = Date(timeIntervalSince1970: 1_760_000_123)
        let beforeGains = player.gains
        let beforeMode = player.auditionMode
        let beforeTakes = player.takes

        // 空白名称保留为 nil，并以日期作为可读展示名
        let record = try MeasurementRecord.capture(player: player, name: "   ", savedAt: savedAt)

        // capture 不得修改 player 状态
        XCTAssertEqual(player.gains, beforeGains)
        XCTAssertEqual(player.auditionMode, beforeMode)
        XCTAssertEqual(player.takes, beforeTakes)

        XCTAssertNil(record.name)
        XCTAssertEqual(record.displayName, MeasurementRecord.defaultDisplayName(for: savedAt))
        XCTAssertFalse(record.displayName.isEmpty)
        XCTAssertEqual(record.sampleRate, 44_100)
        XCTAssertEqual(record.systemVolume, 0.35, accuracy: 1e-6)
        XCTAssertEqual(record.pointCount, 1)
        XCTAssertEqual(record.points.map(\.position), [.main])
        XCTAssertEqual(record.points[0].trusted, main.report.trusted)
        XCTAssertEqual(record.gains, beforeGains)
        XCTAssertNil(record.verification)

        // 必须按实际测量采样率 44.1 kHz 与 full 模式重算前级和预测，不受当前 original 旁路或 48 kHz 试听率影响
        let expectedPlan = EQPlan(gains: beforeGains, sampleRate: 44_100)
        let expectedPreamp: Float = expectedPlan.preampDB == 0 ? 0 : expectedPlan.preampDB
        let expectedPredicted = expectedPlan.predictedRelativeDB(from: record.report, mode: .full)
        XCTAssertEqual(record.preampDB, expectedPreamp, accuracy: 1e-6)
        XCTAssertEqual(record.predictedRelativeDB, expectedPredicted)
        let bypassPredicted = try XCTUnwrap(player.predictedRelativeDB)
        XCTAssertEqual(bypassPredicted, record.report.relativeDB)
        XCTAssertNotEqual(record.predictedRelativeDB, bypassPredicted)
    }

    @MainActor
    func testCaptureMultiPointTargetProfileMasksAndVerificationImmutableAfterMutations() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }

        let bt = LocalPlayer.Output(id: "bt-mp-uid", name: "Living Room BT", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })

        let poorMain = [true, false, false, false, false, false, false, false, false, false]
        let main = makeTake(offsets: [0, -1.0, 6.0, -7.2, 0, 0, 0, 3.0, -2.0, -4.0], poor: poorMain, volume: 0.4, rate: 48_000)
        let left = makeTake(offsets: [-1.0, -1.0, 5.4, -0.5, 0, 0, 0, 1.5, -1.5, -2.5], poor: allTrustedPoor, volume: 0.404, rate: 48_000)
        let right = makeTake(offsets: [-0.8, -0.9, 5.8, 0.2, 0, 0, 0, 1.8, -1.2, -2.0], poor: allTrustedPoor, volume: 0.396, rate: 48_000)

        player.apply(main, outputID: bt.id, role: .main)
        player.apply(left, outputID: bt.id, role: .extraPoint)
        player.apply(right, outputID: bt.id, role: .extraPoint)

        let warm = TargetProfile(slope: .warm, bassShelf: .full, strength: .firm)
        player.updateTargetProfile(warm)

        let poorVerify = [false, false, false, false, false, false, false, false, true, true]
        let verified = makeTake(offsets: [0, -0.4, 1.2, -1.8, 0, 0, 0, 0.6, -1.5, -3.2], poor: poorVerify, volume: 0.402, rate: 48_000)
        player.apply(verified, outputID: bt.id, role: .verify)

        let originalVer = try XCTUnwrap(player.verification)
        let originalSpatial = try XCTUnwrap(player.spatial)
        let record = try MeasurementRecord.capture(
            player: player,
            name: "  客厅三点复测  ",
            savedAt: Date(timeIntervalSince1970: 1_760_100_000)
        )

        XCTAssertEqual(record.name, "客厅三点复测")
        XCTAssertEqual(record.displayName, "客厅三点复测")
        XCTAssertEqual(record.targetProfile, warm)
        XCTAssertEqual(record.pointCount, 3)
        XCTAssertEqual(record.points.map(\.position), [.main, .left, .right])
        XCTAssertEqual(record.report, originalSpatial.report)
        XCTAssertEqual(record.spatialReport, originalSpatial)
        XCTAssertTrue(record.spatialReport.nullProtected[3])

        let snapVer = try XCTUnwrap(record.verification)
        XCTAssertEqual(snapVer.included, [1, 2, 3, 4, 5, 6, 7])
        XCTAssertEqual(snapVer.beforeDB, originalVer.beforeDB, accuracy: 1e-9)
        XCTAssertEqual(snapVer.afterDB, originalVer.afterDB, accuracy: 1e-9)
        XCTAssertEqual(snapVer.beforeRMS, originalVer.beforeRMS, accuracy: 1e-9)
        XCTAssertEqual(snapVer.afterRMS, originalVer.afterRMS, accuracy: 1e-9)
        XCTAssertEqual(snapVer.targetDB, originalSpatial.report.targetDB)
        XCTAssertNotNil(record.acousticSummary.verificationGuidance)

        let store = MeasurementHistoryStore(directory: dir)
        XCTAssertTrue(store.add(record))

        // 改动当前播放器参数、目标与重置，历史快照与复测结果不得受任何影响
        player.setBand(2, 5.5)
        player.updateTargetProfile(.default)
        player.reset()
        XCTAssertNil(player.report)
        XCTAssertNil(player.verification)

        let reloaded = MeasurementHistoryStore(directory: dir)
        let restored = try XCTUnwrap(reloaded.records.first)
        XCTAssertEqual(restored, record)
        let restoredVer = try XCTUnwrap(restored.verification)
        XCTAssertEqual(restoredVer.included, originalVer.included)
        XCTAssertEqual(restoredVer.beforeDB, originalVer.beforeDB, accuracy: 1e-9)
        XCTAssertEqual(restoredVer.afterDB, originalVer.afterDB, accuracy: 1e-9)
        XCTAssertEqual(restoredVer.beforeRMS, originalVer.beforeRMS, accuracy: 1e-9)
        XCTAssertEqual(restoredVer.afterRMS, originalVer.afterRMS, accuracy: 1e-9)
    }

    @MainActor
    func testStoreSaveOrderDeleteAndPresetStoreIsolation() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }

        let bt = LocalPlayer.Output(id: "bt-store", name: "Desk BT", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })
        let take = makeTake(offsets: [0, 0, 4.0, 0, 0, 0, 0, -2.0, 0, 0])
        player.apply(take, outputID: bt.id, role: .main)

        let r1 = try MeasurementRecord.capture(player: player, name: "早", savedAt: Date(timeIntervalSince1970: 1_760_000_100))
        let r2 = try MeasurementRecord.capture(player: player, name: "晚", savedAt: Date(timeIntervalSince1970: 1_760_000_300))
        let r3 = try MeasurementRecord.capture(player: player, name: "中", savedAt: Date(timeIntervalSince1970: 1_760_000_200))

        let store = MeasurementHistoryStore(directory: dir)
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertNil(store.errorMessage)

        XCTAssertTrue(store.add(r1))
        XCTAssertTrue(store.add(r2))
        XCTAssertTrue(store.add(r3))
        XCTAssertEqual(store.records.map(\.id), [r2.id, r3.id, r1.id])

        // 重复 ID 拒绝
        XCTAssertFalse(store.add(r2))
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(store.records.count, 3)

        // 删除不存在的 ID 拒绝
        XCTAssertFalse(store.delete(id: UUID()))
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(store.records.count, 3)

        // PresetStore 独立文件互不干扰
        let presetStore = PresetStore(directory: dir)
        XCTAssertTrue(presetStore.save(name: "独立预设", gains: [Float](repeating: 0, count: 10)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("SpeakerPresets.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(MeasurementHistoryStore.fileName).path))

        // 明确删除指定记录并跨实例验证
        XCTAssertTrue(store.delete(id: r3.id))
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.records.map(\.id), [r2.id, r1.id])

        let reloaded = MeasurementHistoryStore(directory: dir)
        XCTAssertNil(reloaded.errorMessage)
        XCTAssertEqual(reloaded.records, [r2, r1])
        XCTAssertEqual(PresetStore(directory: dir).presets.map(\.name), ["独立预设"])
    }

    @MainActor
    func testRejectsNoMeasurementAndBlindSessionsWithoutMutatingPlayer() throws {
        let bt = LocalPlayer.Output(id: "bt-blind", name: "Blind Test BT", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })

        // 无测量数据（即使有手动 EQ 调整）也拒绝捕获
        player.setBand(2, -3.0)
        XCTAssertThrowsError(try MeasurementRecord.capture(player: player, name: "无测量")) { error in
            XCTAssertEqual(error as? MeasurementHistoryError, .noMeasurement)
        }
        XCTAssertEqual(player.gains[2], -3.0, accuracy: 1e-5)

        // 注入有效测量后，三轮盲听中拒绝捕获且不打断盲听
        let take = makeTake(offsets: [0, 0, 4.5, -1.5, 0, 0, 0, -2.0, 0, 0])
        player.apply(take, outputID: bt.id, role: .main)
        let gainsAfterMeasure = player.gains

        player.startBlindTest(compareMode: .full, roundOrders: [true, false, true])
        XCTAssertThrowsError(try MeasurementRecord.capture(player: player, name: "盲听中")) { error in
            XCTAssertEqual(error as? MeasurementHistoryError, .blindSessionActive)
        }
        XCTAssertNotNil(player.blindTest)
        XCTAssertEqual(player.gains, gainsAfterMeasure)
        player.cancelBlindTest(silent: true)

        // 六轮音色偏好测试中同样拒绝捕获且不打断会话
        player.startTonePreferenceTest(firstIsBoostOrders: [true, false, true, false, true, false])
        XCTAssertThrowsError(try MeasurementRecord.capture(player: player, name: "音色测试中")) { error in
            XCTAssertEqual(error as? MeasurementHistoryError, .blindSessionActive)
        }
        XCTAssertNotNil(player.toneTest)
        XCTAssertEqual(player.gains, gainsAfterMeasure)
        player.cancelTonePreferenceTest(silent: true)

        // 退出盲听后可正常捕获
        let captured = try MeasurementRecord.capture(player: player, name: "正常保存")
        XCTAssertEqual(captured.name, "正常保存")
    }

    @MainActor
    func testAnonymousExportOmitsIdentityMetadataAndDistinguishesMultiPointAndMainVerification() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }

        let bt = LocalPlayer.Output(id: "bt-private-uid-7788", name: "Alice Private Speaker", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })

        let poorMain = [true, false, false, false, false, false, false, false, false, false]
        let main = makeTake(offsets: [0, -1.0, 6.0, -5.0, 0, 0, 0, 3.0, -2.0, -4.0], poor: poorMain)
        let left = makeTake(offsets: [-1.0, -1.0, 2.0, 1.5, 0, 0, 0, -1.0, -1.0, -2.0], poor: allTrustedPoor)
        let right = makeTake(offsets: [-1.2, -1.0, 2.5, 2.0, 0, 0, 0, -0.5, -1.0, -2.0], poor: allTrustedPoor)
        player.apply(main, outputID: bt.id, role: .main)
        player.apply(left, outputID: bt.id, role: .extraPoint)
        player.apply(right, outputID: bt.id, role: .extraPoint)

        let poorVerify = [false, false, false, false, false, false, false, false, true, true]
        let verified = makeTake(offsets: [0, -0.5, 1.5, -2.0, 0, 0, 0, 0.8, -1.5, -3.5], poor: poorVerify)
        player.apply(verified, outputID: bt.id, role: .verify)

        let fixedID = UUID()
        let fixedDate = Date(timeIntervalSince1970: 1_760_000_000)
        let record = try MeasurementRecord.capture(
            player: player,
            name: "Alice 书房隐私测试",
            savedAt: fixedDate,
            id: fixedID
        )

        // 本机持久化文件本身不存设备 UID、设备名或文件路径
        let store = MeasurementHistoryStore(directory: dir)
        XCTAssertTrue(store.add(record))
        let persistedText = try String(contentsOf: dir.appendingPathComponent(MeasurementHistoryStore.fileName), encoding: .utf8)
        for forbiddenDiskToken in [bt.id, bt.name, dir.path, "file://", "privateKey"] {
            XCTAssertFalse(persistedText.contains(forbiddenDiskToken), "持久化文件不得包含: \(forbiddenDiskToken)")
        }

        // 匿名导出复用 AutoEQ.mobile.snapshot.1，不含名称、日期、UUID、设备信息
        let exported = try XCTUnwrap(record.makeSnapshotExport())
        XCTAssertTrue(exported.includesVerification)
        let json = try XCTUnwrap(record.exportSnapshotJSON())
        XCTAssertEqual(exported.jsonText, json)

        let forbiddenExportTokens = [
            fixedID.uuidString,
            fixedID.uuidString.lowercased(),
            "Alice",
            "书房隐私测试",
            "2025",
            "savedAt",
            "name",
            bt.id,
            bt.name,
            "speakerName",
            "deviceID",
            "uuid",
        ]
        for token in forbiddenExportTokens {
            XCTAssertFalse(json.contains(token), "匿名导出不得包含敏感或身份字段: \(token)")
        }

        let dict = try parseJSONObject(json)
        XCTAssertEqual(dict["format"] as? String, "AutoEQ.mobile.snapshot.1")
        XCTAssertEqual(dict["pointCount"] as? Int, 3)
        let areaDB = try XCTUnwrap(dict["relativeDB"] as? [Double])
        let mainDB = try XCTUnwrap(dict["mainDB"] as? [Double])
        let verifiedDB = try XCTUnwrap(dict["verifiedDB"] as? [Double])
        XCTAssertEqual(areaDB.count, 10)
        XCTAssertEqual(mainDB.count, 10)
        XCTAssertEqual(verifiedDB.count, 10)
        XCTAssertNotEqual(areaDB, mainDB)
        XCTAssertNotEqual(mainDB, verifiedDB)
        XCTAssertNotEqual(areaDB, verifiedDB)
        XCTAssertEqual(dict["trusted"] as? [Bool], record.trusted)
        XCTAssertEqual(dict["mainTrusted"] as? [Bool], main.report.trusted)
        XCTAssertEqual(dict["verifiedTrusted"] as? [Bool], verified.report.trusted)

        // 单点无复测匿名导出应省略 mainDB/verifiedDB
        let singlePlayer = LocalPlayer(outputProvider: { bt })
        singlePlayer.apply(main, outputID: bt.id, role: .main)
        let singleRecord = try MeasurementRecord.capture(player: singlePlayer, name: "单点")
        let singleExport = try XCTUnwrap(singleRecord.makeSnapshotExport())
        XCTAssertFalse(singleExport.includesVerification)
        let singleDict = try parseJSONObject(singleExport.jsonText)
        XCTAssertNil(singleDict["mainDB"])
        XCTAssertNil(singleDict["verifiedDB"])
        XCTAssertFalse(singleExport.jsonText.contains("单点"))
    }

    func testInvalidAndShortArraysNeverCrashAndInconsistentSnapshotsAreRejected() throws {
        let validMain = makeTake(offsets: [0, 0, 4.0, -1.5, 0, 0, 0, -2.0, 0, 0], volume: 0.35, rate: 48_000)
        let validLeft = makeTake(offsets: [0, 0, 3.5, -1.0, 0, 0, 0, -1.5, 0, 0], volume: 0.35, rate: 48_000)
        let validSpatial1 = try XCTUnwrap(SpeakerProbe.combine(takes: [validMain], profile: .default))
        let validSpatial2 = try XCTUnwrap(SpeakerProbe.combine(takes: [validMain, validLeft], profile: .default))

        // 1. 短数组不会进入带下标 API 崩溃
        let shortReport = SpeakerProbe.Report(
            relativeDB: [0, 1, 2],
            targetDB: [0, 0, 0],
            trusted: [true, true],
            gains: [0, 0]
        )
        let shortTake = SpeakerTake(report: shortReport, systemVolume: 0.35, rate: 48_000)
        XCTAssertThrowsError(try MeasurementRecord.make(
            takes: [shortTake],
            spatial: nil,
            report: shortReport,
            targetProfile: .default,
            gains: [0, 0],
            verification: nil
        ))

        // 2. 空数组与超出 3 测点拒绝
        XCTAssertThrowsError(try MeasurementRecord.make(
            takes: [],
            spatial: nil,
            report: nil,
            targetProfile: .default,
            gains: [Float](repeating: 0, count: 10),
            verification: nil
        )) { error in
            XCTAssertEqual(error as? MeasurementHistoryError, .noMeasurement)
        }
        XCTAssertThrowsError(try MeasurementRecord.make(
            takes: [validMain, validLeft, validLeft, validLeft],
            spatial: validSpatial2,
            report: validSpatial2.report,
            targetProfile: .default,
            gains: validSpatial2.report.gains,
            verification: nil
        ))

        // 3. 非有限值与越界增益/频响/采样率/音量拒绝
        let nanReport = SpeakerProbe.Report(
            relativeDB: [Double.nan] + Array(repeating: 0, count: 9),
            targetDB: TargetProfile.default.targetDB(for: SpeakerProbe.bands),
            trusted: Array(repeating: true, count: 10),
            gains: Array(repeating: 0, count: 10)
        )
        let nanTake = SpeakerTake(report: nanReport, systemVolume: 0.35, rate: 48_000)
        XCTAssertThrowsError(try MeasurementRecord.make(
            takes: [nanTake],
            spatial: nil,
            report: nanReport,
            targetProfile: .default,
            gains: Array(repeating: 0, count: 10),
            verification: nil
        ))

        for badGain: Float in [.nan, .infinity, -.infinity, 6.1, -6.1] {
            XCTAssertThrowsError(try MeasurementRecord.make(
                takes: [validMain],
                spatial: validSpatial1,
                report: validSpatial1.report,
                targetProfile: .default,
                gains: Array(repeating: badGain, count: 10),
                verification: nil
            ))
        }

        for badRate in [32_000, 96_000, 0] {
            let badRateTake = SpeakerTake(report: validMain.report, systemVolume: 0.35, rate: badRate)
            XCTAssertThrowsError(try MeasurementRecord.make(
                takes: [badRateTake],
                spatial: nil,
                report: badRateTake.report,
                targetProfile: .default,
                gains: badRateTake.report.gains,
                verification: nil
            ))
        }

        for badVol: Float in [-0.01, 1.01, .nan, .infinity] {
            let badVolTake = SpeakerTake(report: validMain.report, systemVolume: badVol, rate: 48_000)
            XCTAssertThrowsError(try MeasurementRecord.make(
                takes: [badVolTake],
                spatial: nil,
                report: badVolTake.report,
                targetProfile: .default,
                gains: badVolTake.report.gains,
                verification: nil
            ))
        }

        // 4. 多点采样率不一致、音量差 >= 0.01、缺失空间报告（部分快照）拒绝
        let diffRateLeft = makeTake(offsets: [0, 0, 3.0, 0, 0, 0, 0, 0, 0, 0], volume: 0.35, rate: 44_100)
        let diffVolLeft = makeTake(offsets: [0, 0, 3.0, 0, 0, 0, 0, 0, 0, 0], volume: 0.365, rate: 48_000)
        XCTAssertThrowsError(try MeasurementRecord.make(
            takes: [validMain, diffRateLeft],
            spatial: validSpatial2,
            report: validSpatial2.report,
            targetProfile: .default,
            gains: validSpatial2.report.gains,
            verification: nil
        ))
        XCTAssertThrowsError(try MeasurementRecord.make(
            takes: [validMain, diffVolLeft],
            spatial: validSpatial2,
            report: validSpatial2.report,
            targetProfile: .default,
            gains: validSpatial2.report.gains,
            verification: nil
        ))
        XCTAssertThrowsError(try MeasurementRecord.make(
            takes: [validMain, validLeft],
            spatial: nil,
            report: validMain.report,
            targetProfile: .default,
            gains: validMain.report.gains,
            verification: nil
        ))

        // 5. 复测基准不是主听位、或复测目标曲线不一致均拒绝
        let otherMain = makeTake(offsets: [0, 0, 1.0, 0, 0, 0, 0, 0, 0, 0], volume: 0.35, rate: 48_000)
        let verifyTake = makeTake(offsets: [0, 0, 0.5, 0, 0, 0, 0, 0, 0, 0], volume: 0.35, rate: 48_000)
        let mismatchedRefVer = try XCTUnwrap(Verification(
            reference: otherMain,
            measured: verifyTake,
            targetDB: validSpatial1.report.targetDB
        ))
        XCTAssertThrowsError(try MeasurementRecord.make(
            takes: [validMain],
            spatial: validSpatial1,
            report: validSpatial1.report,
            targetProfile: .default,
            gains: validSpatial1.report.gains,
            verification: mismatchedRefVer
        ))

        let warmTarget = TargetProfile(slope: .warm, bassShelf: .full, strength: .firm).targetDB(for: SpeakerProbe.bands)
        let mismatchedTargetVer = try XCTUnwrap(Verification(
            reference: validMain,
            measured: verifyTake,
            targetDB: warmTarget
        ))
        XCTAssertThrowsError(try MeasurementRecord.make(
            takes: [validMain],
            spatial: validSpatial1,
            report: validSpatial1.report,
            targetProfile: .default,
            gains: validSpatial1.report.gains,
            verification: mismatchedTargetVer
        ))

        // 6. 名称边界：40 字符允许，41 字符与控制字符/换行拒绝
        let ok40 = String(repeating: "测", count: 40)
        let validNamed = try MeasurementRecord.make(
            takes: [validMain],
            spatial: validSpatial1,
            report: validSpatial1.report,
            targetProfile: .default,
            gains: validSpatial1.report.gains,
            verification: nil,
            name: "  \(ok40)  "
        )
        XCTAssertEqual(validNamed.name, ok40)

        for badName in [String(repeating: "测", count: 41), "a\nb", "a\rb", "a\tb", "\n", "a\u{0000}b", "a\u{0007}b"] {
            XCTAssertThrowsError(try MeasurementRecord.make(
                takes: [validMain],
                spatial: validSpatial1,
                report: validSpatial1.report,
                targetProfile: .default,
                gains: validSpatial1.report.gains,
                verification: nil,
                name: badName
            )) { error in
                XCTAssertEqual(error as? MeasurementHistoryError, .invalidName)
            }
        }
    }

    @MainActor
    func testCorruptUnknownVersionOversizeAndUnreadableFilesAreNeverOverwritten() throws {
        let bt = LocalPlayer.Output(id: "bt-corrupt", name: "Test BT", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })
        player.apply(makeTake(offsets: [0, 0, 3.5, 0, 0, 0, 0, 0, 0, 0]), outputID: bt.id, role: .main)
        let sample = try MeasurementRecord.capture(player: player, name: "样本")

        func assertProtected(fileData: Data, expectedMessageFragment: String? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
            let dir = try makeTempDirectory()
            defer { cleanupTempDirectory(dir) }
            let fileURL = dir.appendingPathComponent(MeasurementHistoryStore.fileName)
            try fileData.write(to: fileURL)

            let store = MeasurementHistoryStore(directory: dir)
            XCTAssertTrue(store.records.isEmpty, file: file, line: line)
            let err = try XCTUnwrap(store.errorMessage, file: file, line: line)
            if let expectedMessageFragment {
                XCTAssertTrue(err.contains(expectedMessageFragment), "提示缺少关键词 \(expectedMessageFragment): \(err)", file: file, line: line)
            }
            XCTAssertFalse(store.add(sample), file: file, line: line)
            XCTAssertFalse(store.delete(id: sample.id), file: file, line: line)
            XCTAssertEqual(try Data(contentsOf: fileURL), fileData, "损坏或受限文件绝不可被覆盖", file: file, line: line)
        }

        // 1. 损坏 JSON
        try assertProtected(fileData: Data("{corrupt json".utf8), expectedMessageFragment: "已保留原文件")

        // 2. 未知版本 envelope
        try assertProtected(fileData: Data("{\"version\":99,\"records\":[]}".utf8), expectedMessageFragment: "99")

        // 3. 超过 512 KiB 上限
        let oversize = Data(repeating: UInt8(ascii: " "), count: MeasurementHistoryStore.maxBytes + 16)
        try assertProtected(fileData: oversize, expectedMessageFragment: "512 KiB")

        // 4. 结构合法 JSON 但内部含短数组（篡改文件）
        let tamperedDir = try makeTempDirectory()
        defer { cleanupTempDirectory(tamperedDir) }
        let seedStore = MeasurementHistoryStore(directory: tamperedDir)
        XCTAssertTrue(seedStore.add(sample))
        let seedURL = tamperedDir.appendingPathComponent(MeasurementHistoryStore.fileName)
        var rawObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: seedURL)) as? [String: Any])
        var recs = try XCTUnwrap(rawObj["records"] as? [[String: Any]])
        recs[0]["gains"] = [0.0, 1.0, 2.0]
        rawObj["records"] = recs
        let tamperedData = try JSONSerialization.data(withJSONObject: rawObj)
        try assertProtected(fileData: tamperedData, expectedMessageFragment: "已保留原文件")

        // 5. 文件保护/权限不可读时不得覆盖，恢复可读后调用 load() 可恢复
        #if canImport(Darwin)
        if geteuid() != 0 {
            let permDir = try makeTempDirectory()
            defer { cleanupTempDirectory(permDir) }
            let permURL = permDir.appendingPathComponent(MeasurementHistoryStore.fileName)
            let writer = MeasurementHistoryStore(directory: permDir)
            XCTAssertTrue(writer.add(sample))
            let originalBytes = try Data(contentsOf: permURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: permURL.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: permURL.path)
            }

            let lockedStore = MeasurementHistoryStore(directory: permDir)
            XCTAssertTrue(lockedStore.records.isEmpty)
            XCTAssertNotNil(lockedStore.errorMessage)
            XCTAssertFalse(lockedStore.add(sample))

            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: permURL.path)
            XCTAssertEqual(try Data(contentsOf: permURL), originalBytes)
            XCTAssertTrue(lockedStore.load())
            XCTAssertNil(lockedStore.errorMessage)
            XCTAssertEqual(lockedStore.records, [sample])
        }
        #endif
    }

    @MainActor
    func testCapacityLimitRefuses25thWithoutSilentEviction() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }

        let bt = LocalPlayer.Output(id: "bt-cap", name: "Cap BT", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })
        player.apply(makeTake(offsets: [0, 0, 3.0, 0, 0, 0, 0, -1.5, 0, 0]), outputID: bt.id, role: .main)

        let store = MeasurementHistoryStore(directory: dir)
        var created: [MeasurementRecord] = []
        for i in 1...MeasurementHistoryStore.maxCount {
            let rec = try MeasurementRecord.capture(
                player: player,
                name: "记录 \(i)",
                savedAt: Date(timeIntervalSince1970: 1_760_000_000 + Double(i * 60))
            )
            XCTAssertTrue(store.add(rec), "第 \(i) 条应成功保存")
            created.append(rec)
        }
        XCTAssertEqual(store.records.count, 24)
        XCTAssertEqual(store.records.first?.id, created.last?.id)
        XCTAssertEqual(store.records.last?.id, created.first?.id)

        // 满额时拒绝第 25 条，不得暗删最旧记录
        let extra = try MeasurementRecord.capture(
            player: player,
            name: "记录 25",
            savedAt: Date(timeIntervalSince1970: 1_760_000_000 + Double(25 * 60))
        )
        XCTAssertFalse(store.add(extra))
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(store.records.count, 24)
        XCTAssertTrue(store.records.contains(where: { $0.id == created[0].id }))
        XCTAssertFalse(store.records.contains(where: { $0.id == extra.id }))
        XCTAssertEqual(MeasurementHistoryStore(directory: dir).records.count, 24)

        // 手动删除一条旧记录后，第 25 条方可保存
        XCTAssertTrue(store.delete(id: created[0].id))
        XCTAssertTrue(store.add(extra))
        XCTAssertEqual(store.records.count, 24)
        XCTAssertEqual(store.records.first?.id, extra.id)
    }

    @MainActor
    func testWriteFailurePreservesInMemoryRecordsWithoutDrift() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }

        let bt = LocalPlayer.Output(id: "bt-fail", name: "Fail BT", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })
        player.apply(makeTake(offsets: [0, 0, 3.0, 0, 0, 0, 0, 0, 0, 0]), outputID: bt.id, role: .main)

        let rec1 = try MeasurementRecord.capture(player: player, name: "第一条", savedAt: Date(timeIntervalSince1970: 1_760_001_000))
        let rec2 = try MeasurementRecord.capture(player: player, name: "第二条", savedAt: Date(timeIntervalSince1970: 1_760_002_000))

        // 1. 首次写入失败（目标目录路径被普通文件占用）时内存仍为空
        let blockerFile = dir.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: blockerFile)
        let blockedStore = MeasurementHistoryStore(directory: blockerFile)
        XCTAssertTrue(blockedStore.records.isEmpty)
        XCTAssertFalse(blockedStore.add(rec1))
        XCTAssertTrue(blockedStore.records.isEmpty)
        XCTAssertNotNil(blockedStore.errorMessage)

        // 2. 已有记录后写入/删除失败时，内存不得漂移
        let activeDir = dir.appendingPathComponent("active", isDirectory: true)
        let store = MeasurementHistoryStore(directory: activeDir)
        XCTAssertTrue(store.add(rec1))
        XCTAssertEqual(store.records, [rec1])

        let fileURL = activeDir.appendingPathComponent(MeasurementHistoryStore.fileName)
        try FileManager.default.removeItem(at: fileURL)
        try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: true)

        XCTAssertFalse(store.add(rec2))
        XCTAssertEqual(store.records, [rec1])
        XCTAssertNotNil(store.errorMessage)

        XCTAssertFalse(store.delete(id: rec1.id))
        XCTAssertEqual(store.records, [rec1])
        XCTAssertNotNil(store.errorMessage)
    }

    @MainActor
    func testHistoryLoadPreviewAndCancelNeverMutatePlayer() throws {
        let btA = LocalPlayer.Output(id: "bt-preview-a", name: "Studio BT A", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { btA })

        let liveMain = makeTake(offsets: [0, -1.0, 4.8, -1.5, 0, 0, 0, 2.0, -1.0, 0], volume: 0.4, rate: 48_000)
        let liveVerify = makeTake(offsets: [0, -0.3, 1.0, -0.4, 0, 0, 0, 0.5, -0.3, 0], volume: 0.4, rate: 48_000)
        player.apply(liveMain, outputID: btA.id, role: .main)
        player.apply(liveVerify, outputID: btA.id, role: .verify)

        let warm = TargetProfile(slope: .warm, bassShelf: .full, strength: .firm)
        let archMain = makeTake(offsets: [0, 2.0, -4.5, 1.5, 0, 0, 0, -2.5, 1.0, 0], profile: warm, volume: 0.5, rate: 48_000)
        let archLeft = makeTake(offsets: [0, 1.8, -4.0, 1.2, 0, 0, 0, -2.0, 0.8, 0], profile: warm, volume: 0.5, rate: 48_000)
        let archRight = makeTake(offsets: [0, 2.2, -4.2, 1.0, 0, 0, 0, -2.2, 1.2, 0], profile: warm, volume: 0.5, rate: 48_000)
        let archSpatial = try XCTUnwrap(SpeakerProbe.combine(takes: [archMain, archLeft, archRight], profile: warm))
        let archVerTake = makeTake(offsets: [0, 0.4, -0.8, 0.3, 0, 0, 0, -0.5, 0.2, 0], profile: warm, volume: 0.5, rate: 48_000)
        let archVer = try XCTUnwrap(Verification(reference: archMain, measured: archVerTake, targetDB: archSpatial.report.targetDB))
        let archivedGains: [Float] = [0, 2.4, -3.6, 1.2, 0, -0.5, 0.8, 1.5, -1.2, 0]
        let archived = try MeasurementRecord.make(
            takes: [archMain, archLeft, archRight],
            spatial: archSpatial,
            report: archSpatial.report,
            targetProfile: warm,
            gains: archivedGains,
            verification: archVer,
            name: "书房三点旧档",
            savedAt: Date(timeIntervalSince1970: 1_760_200_000)
        )

        let beforeGains = player.gains
        let beforePreamp = player.preampDB
        let beforeMode = player.auditionMode
        let beforeTakes = player.takes
        let beforeSpatial = player.spatial
        let beforeVer = player.verification
        let beforeProfile = player.targetProfile
        XCTAssertNotEqual(beforeGains, archivedGains)

        var session = MeasurementHistoryLoadSession()
        let pending = try XCTUnwrap(session.prepareLoad(record: archived, player: player, isMeasurementBusy: false))
        XCTAssertEqual(pending.recordID, archived.id)
        XCTAssertEqual(pending.expectedOutputID, btA.id)
        XCTAssertEqual(pending.expectedOutputName, btA.name)
        XCTAssertTrue(pending.hasExistingMeasurement)
        XCTAssertEqual(pending.gains, archivedGains)
        let expectedLocalPreamp = EQPlan(gains: archivedGains, sampleRate: player.activeSampleRate).preampDB
        XCTAssertEqual(pending.localPreampDB, expectedLocalPreamp, accuracy: 1e-5)

        let alertText = MeasurementHistoryLoadSession.alertMessage(for: pending)
        XCTAssertTrue(alertText.contains(btA.name))
        XCTAssertTrue(alertText.contains("清空"))
        XCTAssertTrue(alertText.contains("重新测量"))

        // 预览与打开确认前不得修改播放器任何状态
        XCTAssertEqual(player.gains, beforeGains)
        XCTAssertEqual(player.preampDB, beforePreamp, accuracy: 1e-6)
        XCTAssertEqual(player.auditionMode, beforeMode)
        XCTAssertEqual(player.takes, beforeTakes)
        XCTAssertEqual(player.spatial, beforeSpatial)
        XCTAssertEqual(player.verification, beforeVer)
        XCTAssertEqual(player.targetProfile, beforeProfile)
        XCTAssertFalse(player.isPlaying)

        // 取消后依然不改动播放器
        session.cancel()
        XCTAssertNil(session.pending)
        XCTAssertEqual(player.gains, beforeGains)
        XCTAssertEqual(player.takes, beforeTakes)
        XCTAssertEqual(player.verification, beforeVer)
        XCTAssertFalse(player.isPlaying)
    }

    @MainActor
    func testHistoryLoadRejectsLockedNoOutputAndStaleOutput() throws {
        let btA = LocalPlayer.Output(id: "bt-guard-a", name: "Desk BT A", isBluetooth: true)
        let btB = LocalPlayer.Output(id: "bt-guard-b", name: "Living BT B", isBluetooth: true)
        var currentOutput: LocalPlayer.Output? = btA
        let player = LocalPlayer(outputProvider: { currentOutput })

        let mainTake = makeTake(offsets: [0, 0, 5.0, -2.0, 0, 0, 0, 2.0, 0, 0], volume: 0.35, rate: 48_000)
        let verifyTake = makeTake(offsets: [0, 0, 1.0, -0.4, 0, 0, 0, 0.5, 0, 0], volume: 0.35, rate: 48_000)
        player.apply(mainTake, outputID: btA.id, role: .main)
        player.apply(verifyTake, outputID: btA.id, role: .verify)
        let initialGains = player.gains
        let initialVer = try XCTUnwrap(player.verification)

        let archivedGains: [Float] = [0, 1.8, -2.6, 0.9, -0.5, 0, 0.7, 1.4, -1.1, 0]
        let archSpatial = try XCTUnwrap(SpeakerProbe.combine(takes: [mainTake], profile: .default))
        let archived = try MeasurementRecord.make(
            takes: [mainTake],
            spatial: archSpatial,
            report: archSpatial.report,
            targetProfile: .default,
            gains: archivedGains,
            verification: nil,
            name: "保护测试档案"
        )
        XCTAssertNotEqual(initialGains, archivedGains)

        var session = MeasurementHistoryLoadSession()

        // 1. 正在测量中：拒绝准备与确认，且不改动 player
        XCTAssertNil(session.prepareLoad(record: archived, player: player, isMeasurementBusy: true))
        XCTAssertNotNil(session.notice)
        XCTAssertEqual(player.gains, initialGains)
        XCTAssertEqual(player.verification, initialVer)

        XCTAssertNotNil(session.prepareLoad(record: archived, player: player, isMeasurementBusy: false))
        XCTAssertFalse(session.confirmLoad(player: player, isMeasurementBusy: true))
        XCTAssertNil(session.pending)
        XCTAssertNotNil(session.notice)
        XCTAssertEqual(player.gains, initialGains)
        XCTAssertEqual(player.verification, initialVer)

        XCTAssertNotNil(session.prepareLoad(record: archived, player: player, isMeasurementBusy: false))
        session.invalidateIfLocked(true)
        XCTAssertNil(session.pending)
        XCTAssertNotNil(session.notice)

        // 2. 三轮盲听与六轮音色偏好测试中均禁止载入，且不打断会话
        player.startBlindTest(compareMode: .full, roundOrders: [true, false, true])
        XCTAssertNil(session.prepareLoad(record: archived, player: player, isMeasurementBusy: false))
        XCTAssertNotNil(player.blindTest)
        XCTAssertEqual(player.gains, initialGains)
        player.cancelBlindTest(silent: true)

        XCTAssertNotNil(session.prepareLoad(record: archived, player: player, isMeasurementBusy: false))
        player.startBlindTest(compareMode: .full, roundOrders: [true, false, true])
        XCTAssertFalse(session.confirmLoad(player: player, isMeasurementBusy: false))
        XCTAssertNotNil(player.blindTest)
        XCTAssertEqual(player.gains, initialGains)
        XCTAssertEqual(player.verification, initialVer)
        player.cancelBlindTest(silent: true)

        player.startTonePreferenceTest(firstIsBoostOrders: [true, false, true, false, true, false])
        XCTAssertNil(session.prepareLoad(record: archived, player: player, isMeasurementBusy: false))
        XCTAssertNotNil(player.toneTest)
        XCTAssertEqual(player.gains, initialGains)
        player.cancelTonePreferenceTest(silent: true)

        // 3. 预览期间输出切换：UI 失效机制清空旧确认；即使直接确认也会因 expectedOutputID 不符被拒绝
        XCTAssertNotNil(session.prepareLoad(record: archived, player: player, isMeasurementBusy: false))
        session.invalidateIfOutputChanged(currentOutputID: btB.id, currentOutputName: btB.name)
        XCTAssertNil(session.pending)
        XCTAssertTrue(session.notice?.contains(btB.name) == true)

        var manualOutput: LocalPlayer.Output? = btA
        let manualPlayer = LocalPlayer(outputProvider: { manualOutput })
        manualPlayer.setBand(3, -2.5)
        XCTAssertNotNil(session.prepareLoad(record: archived, player: manualPlayer, isMeasurementBusy: false))
        manualOutput = btB
        XCTAssertFalse(session.confirmLoad(player: manualPlayer, isMeasurementBusy: false))
        XCTAssertEqual(manualPlayer.gains[3], -2.5, accuracy: 1e-5)
        XCTAssertNotEqual(manualPlayer.gains, archivedGains)
        XCTAssertFalse(manualPlayer.isPlaying)

        // 4. 无输出或断开输出：禁止准备与确认，保留原手动参数
        manualOutput = nil
        manualPlayer.refreshOutput()
        XCTAssertNil(session.prepareLoad(record: archived, player: manualPlayer, isMeasurementBusy: false))
        XCTAssertNotNil(session.notice)
        XCTAssertEqual(manualPlayer.gains[3], -2.5, accuracy: 1e-5)

        manualOutput = btA
        XCTAssertNotNil(session.prepareLoad(record: archived, player: manualPlayer, isMeasurementBusy: false))
        manualOutput = nil
        XCTAssertFalse(session.confirmLoad(player: manualPlayer, isMeasurementBusy: false))
        XCTAssertEqual(manualPlayer.gains[3], -2.5, accuracy: 1e-5)
        XCTAssertNotEqual(manualPlayer.gains, archivedGains)
        XCTAssertFalse(manualPlayer.isPlaying)
    }

    @MainActor
    func testHistoryLoadConfirmedUpdatesOnlyTenBandsClearsMeasurementAndPreservesPresets() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }

        let presetStore = PresetStore(directory: dir)
        XCTAssertTrue(presetStore.save(name: "原持久预设", gains: [0, 0, -1.0, 0, 0, 0, 0, 0, 0, 0]))

        let btA = LocalPlayer.Output(id: "bt-confirm-a", name: "Reference BT", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { btA })

        // 构造 44.1 kHz、暖色目标、3 点含复测的历史档案并写入 MeasurementHistoryStore
        let warm = TargetProfile(slope: .warm, bassShelf: .full, strength: .firm)
        let archMain = makeTake(offsets: [0, -1.2, 5.4, -2.2, 0, 0, 0, 2.2, -1.4, -3.0], profile: warm, volume: 0.45, rate: 44_100)
        let archLeft = makeTake(offsets: [0, -1.0, 4.8, -1.8, 0, 0, 0, 1.8, -1.2, -2.8], profile: warm, volume: 0.45, rate: 44_100)
        let archRight = makeTake(offsets: [0, -1.4, 5.1, -2.0, 0, 0, 0, 2.0, -1.0, -2.6], profile: warm, volume: 0.45, rate: 44_100)
        let archSpatial = try XCTUnwrap(SpeakerProbe.combine(takes: [archMain, archLeft, archRight], profile: warm))
        let archVerify = makeTake(offsets: [0, -0.3, 1.1, -0.6, 0, 0, 0, 0.4, -0.3, -1.0], profile: warm, volume: 0.45, rate: 44_100)
        let archVerObj = try XCTUnwrap(Verification(reference: archMain, measured: archVerify, targetDB: archSpatial.report.targetDB))
        let archivedGains: [Float] = [0, 2.0, -3.2, 1.4, 0, -0.6, 0.8, 1.6, -1.5, 2.2]
        let archived = try MeasurementRecord.make(
            takes: [archMain, archLeft, archRight],
            spatial: archSpatial,
            report: archSpatial.report,
            targetProfile: warm,
            gains: archivedGains,
            verification: archVerObj,
            name: "客厅三点历史",
            savedAt: Date(timeIntervalSince1970: 1_760_300_000)
        )

        let historyStore = MeasurementHistoryStore(directory: dir)
        XCTAssertTrue(historyStore.add(archived))

        // 当前播放器处于默认目标 + 独立 48 kHz 实测与复测 + 原声旁路状态
        let liveMain = makeTake(offsets: [0, 0, 3.8, 0, 0, 0, 0, -1.8, 0, 0], profile: .default, volume: 0.35, rate: 48_000)
        let liveVerify = makeTake(offsets: [0, 0, 0.8, 0, 0, 0, 0, -0.5, 0, 0], profile: .default, volume: 0.35, rate: 48_000)
        player.apply(liveMain, outputID: btA.id, role: .main)
        player.apply(liveVerify, outputID: btA.id, role: .verify)
        player.setAuditionMode(.original)
        XCTAssertNotNil(player.measurement)
        XCTAssertNotNil(player.verification)

        var session = MeasurementHistoryLoadSession()
        XCTAssertNotNil(session.prepareLoad(record: archived, player: player, isMeasurementBusy: false))
        XCTAssertTrue(session.confirmLoad(player: player, isMeasurementBusy: false))
        XCTAssertNil(session.pending)
        XCTAssertNil(session.notice)

        // 只更新十段参数并按本机采样率重算前级；清空本次测量与复测；不恢复历史测点/复测/目标；不自动播放
        XCTAssertEqual(player.gains, archivedGains)
        let expectedLocalPreamp = EQPlan(gains: archivedGains, sampleRate: player.activeSampleRate).preampDB
        XCTAssertEqual(player.preampDB, expectedLocalPreamp, accuracy: 1e-5)
        XCTAssertEqual(player.auditionMode, .full)
        XCTAssertTrue(player.takes.isEmpty)
        XCTAssertNil(player.measurement)
        XCTAssertNil(player.spatial)
        XCTAssertNil(player.report)
        XCTAssertNil(player.verification)
        XCTAssertEqual(player.targetProfile, .default)
        XCTAssertFalse(player.isPlaying)

        // 不得创建持久预设，且预设库与测量历史独立无相互污染
        XCTAssertEqual(PresetStore(directory: dir).presets.map(\.name), ["原持久预设"])
        XCTAssertEqual(MeasurementHistoryStore(directory: dir).records, [archived])
    }

    @MainActor
    func testSchema1WithoutRepeatPointRemainsReadableAndKeepsLegacyVerification() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }

        let main = makeTake(offsets: [0, -1.0, 5.2, -2.0, 0, 0, 0, 2.5, -1.5, -3.0], volume: 0.4, rate: 48_000)
        let after = makeTake(offsets: [0, -0.3, 1.0, -0.5, 0, 0, 0, 0.5, -0.4, -1.0], volume: 0.4, rate: 48_000)
        let spatial = try XCTUnwrap(SpeakerProbe.combine(takes: [main], profile: .default))
        let ver = try XCTUnwrap(Verification(reference: main, measured: after, targetDB: spatial.report.targetDB))
        let legacyRecord = try MeasurementRecord.make(
            takes: [main],
            spatial: spatial,
            report: spatial.report,
            targetProfile: .default,
            gains: spatial.report.gains,
            verification: ver,
            name: "旧版无重复字段",
            savedAt: Date(timeIntervalSince1970: 1_760_400_000)
        )

        let writer = MeasurementHistoryStore(directory: dir)
        XCTAssertTrue(writer.add(legacyRecord))
        XCTAssertFalse(writer.isReadOnly)

        // 显式构造不含 repeatPoint 字段的 schema 1 磁盘文件
        let fileURL = dir.appendingPathComponent(MeasurementHistoryStore.fileName)
        var rawObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any])
        XCTAssertEqual(rawObj["version"] as? Int, 1)
        var recs = try XCTUnwrap(rawObj["records"] as? [[String: Any]])
        recs[0].removeValue(forKey: "repeatPoint")
        rawObj["records"] = recs
        let legacyData = try JSONSerialization.data(withJSONObject: rawObj)
        XCTAssertFalse(String(decoding: legacyData, as: UTF8.self).contains("repeatPoint"))
        try legacyData.write(to: fileURL)

        let reader = MeasurementHistoryStore(directory: dir)
        XCTAssertFalse(reader.isReadOnly)
        XCTAssertNil(reader.errorMessage)
        let restored = try XCTUnwrap(reader.records.first)
        XCTAssertEqual(restored, legacyRecord)
        XCTAssertNil(restored.repeatPoint)
        XCTAssertNil(restored.repeatability)
        XCTAssertNil(restored.acousticSummary.repeatabilitySummary)

        let restoredVer = try XCTUnwrap(restored.verification)
        XCTAssertNil(restoredVer.repeatability)
        XCTAssertEqual(restoredVer.beforeDB, ver.beforeDB, accuracy: 1e-9)
        XCTAssertEqual(restoredVer.afterDB, ver.afterDB, accuracy: 1e-9)
        XCTAssertEqual(restoredVer.beforeRMS, ver.beforeRMS, accuracy: 1e-9)
        XCTAssertEqual(restoredVer.afterRMS, ver.afterRMS, accuracy: 1e-9)

        let legacyGuidance = AcousticSummary.verificationGuidance(for: ver, pointCount: 1)
        let restoredGuidance = try XCTUnwrap(restored.acousticSummary.verificationGuidance)
        XCTAssertEqual(restoredGuidance, legacyGuidance)
        XCTAssertNil(restoredGuidance.repeatCommonBandCount)
    }

    @MainActor
    func testThreePointWithRepeatAndVerificationReloadsExactMetricsWithoutCountingRepeatAsSpatialPoint() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }

        let bt = LocalPlayer.Output(id: "bt-repeat-3pt", name: "Studio 3PT BT", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })

        let poorMain = [true, false, false, false, false, false, false, false, false, false]
        let poorRepeat = [true, false, false, false, false, false, false, false, false, true]
        let poorVerify = [false, false, false, false, false, false, false, false, true, false]

        let main = makeTake(offsets: [0, -1.2, 6.0, -7.0, 0, 0, 0, 3.0, -2.0, -3.5], poor: poorMain, volume: 0.45, rate: 48_000)
        let repeatTake = makeTake(offsets: [0, -1.0, 6.2, -6.8, 0.1, -0.1, 0.1, 2.8, -2.1, -3.5], poor: poorRepeat, volume: 0.454, rate: 48_000)
        let left = makeTake(offsets: [-0.8, -1.1, 5.4, -0.6, 0, 0, 0, 1.6, -1.5, -2.5], poor: allTrustedPoor, volume: 0.45, rate: 48_000)
        let right = makeTake(offsets: [-0.6, -0.9, 5.8, 0.2, 0, 0, 0, 1.8, -1.2, -2.2], poor: allTrustedPoor, volume: 0.448, rate: 48_000)
        let verified = makeTake(offsets: [0, -0.3, 1.0, -1.5, 0.1, 0, -0.1, 0.5, -1.8, -1.0], poor: poorVerify, volume: 0.452, rate: 48_000)

        player.apply(main, outputID: bt.id, role: .main)
        player.apply(repeatTake, outputID: bt.id, role: .repeatMain)
        player.apply(left, outputID: bt.id, role: .extraPoint)
        player.apply(right, outputID: bt.id, role: .extraPoint)

        let warm = TargetProfile(slope: .warm, bassShelf: .mild, strength: .standard)
        player.updateTargetProfile(warm)

        // 未做带 EQ 复测前保存，仅应重建 SpeakerTake.Repeatability 与 repeatabilitySummary
        let origRepeatability = try XCTUnwrap(player.mainSeatRepeatability)
        let repeatOnly = try MeasurementRecord.capture(
            player: player,
            name: "三点仅原声再测",
            savedAt: Date(timeIntervalSince1970: 1_760_500_000)
        )
        XCTAssertEqual(repeatOnly.pointCount, 3)
        XCTAssertEqual(repeatOnly.points.map(\.position), [.main, .left, .right])
        XCTAssertNil(repeatOnly.verification)
        let repOnlyRebuilt = try XCTUnwrap(repeatOnly.repeatability)
        XCTAssertEqual(repOnlyRebuilt.included, origRepeatability.included)
        XCTAssertEqual(repOnlyRebuilt.rmsDB, origRepeatability.rmsDB, accuracy: 1e-9)
        let repOnlySummary = try XCTUnwrap(repeatOnly.acousticSummary.repeatabilitySummary)
        XCTAssertEqual(repOnlySummary.repeatRMSDB, origRepeatability.rmsDB, accuracy: 1e-9)
        XCTAssertEqual(repOnlySummary.commonBandCount, origRepeatability.included.count)

        // 执行带 EQ 复测后保存，重置播放器后从磁盘重新打开，所有指标必须与原值一致
        player.apply(verified, outputID: bt.id, role: .verify)
        let origVer = try XCTUnwrap(player.verification)
        let origVerRep = try XCTUnwrap(origVer.repeatability)
        XCTAssertTrue(origVerRep.hasSufficientBands)
        let origGuidance = AcousticSummary.verificationGuidance(for: origVer, pointCount: 3)

        let fullRecord = try MeasurementRecord.capture(
            player: player,
            name: "三点对照复测",
            savedAt: Date(timeIntervalSince1970: 1_760_500_120)
        )
        let store = MeasurementHistoryStore(directory: dir)
        XCTAssertTrue(store.add(repeatOnly))
        XCTAssertTrue(store.add(fullRecord))

        // 清空并改动播放器状态，确保历史重建完全不依赖播放器
        player.setBand(2, 5.0)
        player.updateTargetProfile(.default)
        player.reset()
        XCTAssertNil(player.repeatMeasurement)
        XCTAssertNil(player.verification)

        let reopened = MeasurementHistoryStore(directory: dir)
        XCTAssertFalse(reopened.isReadOnly)
        XCTAssertNil(reopened.errorMessage)
        let restored = try XCTUnwrap(reopened.records.first(where: { $0.id == fullRecord.id }))
        XCTAssertEqual(restored, fullRecord)
        XCTAssertEqual(restored.pointCount, 3)
        XCTAssertEqual(restored.points.map(\.position), [.main, .left, .right])

        let restoredRep = try XCTUnwrap(restored.repeatability)
        XCTAssertEqual(restoredRep.included, origRepeatability.included)
        XCTAssertEqual(restoredRep.rmsDB, origRepeatability.rmsDB, accuracy: 1e-9)

        let restoredVer = try XCTUnwrap(restored.verification)
        XCTAssertEqual(restoredVer.included, origVer.included)
        XCTAssertEqual(restoredVer.beforeDB, origVer.beforeDB, accuracy: 1e-9)
        XCTAssertEqual(restoredVer.afterDB, origVer.afterDB, accuracy: 1e-9)
        XCTAssertEqual(restoredVer.beforeRMS, origVer.beforeRMS, accuracy: 1e-9)
        XCTAssertEqual(restoredVer.afterRMS, origVer.afterRMS, accuracy: 1e-9)

        let restoredVerRep = try XCTUnwrap(restoredVer.repeatability)
        XCTAssertEqual(restoredVerRep.included, origVerRep.included)
        XCTAssertEqual(restoredVerRep.hasSufficientBands, origVerRep.hasSufficientBands)
        XCTAssertEqual(restoredVerRep.exceedsRepeatRMS, origVerRep.exceedsRepeatRMS)
        XCTAssertEqual(try XCTUnwrap(restoredVerRep.repeatRMS), try XCTUnwrap(origVerRep.repeatRMS), accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(restoredVerRep.beforeRMS), try XCTUnwrap(origVerRep.beforeRMS), accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(restoredVerRep.afterRMS), try XCTUnwrap(origVerRep.afterRMS), accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(restoredVerRep.improvementRMS), try XCTUnwrap(origVerRep.improvementRMS), accuracy: 1e-9)
        XCTAssertEqual(restored.acousticSummary.verificationGuidance, origGuidance)

        // 匿名快照仍保持 AutoEQ.mobile.snapshot.1，不扩展协议字段
        let snapshotJSON = try XCTUnwrap(restored.exportSnapshotJSON())
        let snapshotDict = try parseJSONObject(snapshotJSON)
        XCTAssertEqual(snapshotDict["format"] as? String, "AutoEQ.mobile.snapshot.1")
        XCTAssertEqual(snapshotDict["pointCount"] as? Int, 3)
        XCTAssertNil(snapshotDict["repeatPoint"])
        XCTAssertNil(snapshotDict["repeatDB"])
    }

    @MainActor
    func testTripleIntersectionUnderSixDoesNotMisjudgeAfterReload() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }

        let bt = LocalPlayer.Output(id: "bt-triple-under6", name: "Triple Guard BT", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })

        // 主位全 10 段可信；原声再测仅 0..5 共 6 段可信；带 EQ 复测仅 4..9 共 6 段可信 -> 三者交集仅 [4, 5]（2 < 6）
        let poorRepeat = [false, false, false, false, false, false, true, true, true, true]
        let poorVerify = [true, true, true, true, false, false, false, false, false, false]

        let main = makeTake(offsets: [0, 3.0, 5.0, -3.0, 2.5, -2.0, 2.0, 4.0, -3.5, 3.0], poor: allTrustedPoor, volume: 0.4, rate: 48_000)
        let repeatTake = makeTake(offsets: [0, 3.1, 4.9, -2.9, 2.6, -2.1, 2.0, 4.0, -3.5, 3.0], poor: poorRepeat, volume: 0.4, rate: 48_000)
        let verifyTake = makeTake(offsets: [0, 0, 0, 0, 0.2, -0.2, 0.1, 0.3, -0.2, 0.2], poor: poorVerify, volume: 0.4, rate: 48_000)

        player.apply(main, outputID: bt.id, role: .main)
        player.apply(repeatTake, outputID: bt.id, role: .repeatMain)
        player.apply(verifyTake, outputID: bt.id, role: .verify)

        let origVer = try XCTUnwrap(player.verification)
        XCTAssertEqual(origVer.included, [4, 5, 6, 7, 8, 9])
        let origTriple = try XCTUnwrap(origVer.repeatability)
        XCTAssertEqual(origTriple.included, [4, 5])
        XCTAssertFalse(origTriple.hasSufficientBands)

        let record = try MeasurementRecord.capture(
            player: player,
            name: "三者不足六段",
            savedAt: Date(timeIntervalSince1970: 1_760_600_000)
        )
        let store = MeasurementHistoryStore(directory: dir)
        XCTAssertTrue(store.add(record))
        player.reset()

        let reopened = MeasurementHistoryStore(directory: dir)
        XCTAssertFalse(reopened.isReadOnly)
        let restored = try XCTUnwrap(reopened.records.first)
        XCTAssertEqual(restored.repeatability?.included, [0, 1, 2, 3, 4, 5])

        let restoredVer = try XCTUnwrap(restored.verification)
        let restoredTriple = try XCTUnwrap(restoredVer.repeatability)
        XCTAssertEqual(restoredTriple.included, [4, 5])
        XCTAssertFalse(restoredTriple.hasSufficientBands)
        XCTAssertNil(restoredTriple.repeatRMS)
        XCTAssertNil(restoredTriple.improvementRMS)
        XCTAssertFalse(restoredTriple.exceedsRepeatRMS)

        let guidance = try XCTUnwrap(restored.acousticSummary.verificationGuidance)
        XCTAssertEqual(guidance.status, .insufficientEvidence)
        XCTAssertEqual(guidance.repeatCommonBandCount, 2)
    }

    @MainActor
    func testCorruptAndInvalidRepeatMeasurementRejectedInMakeAndOnDisk() throws {
        let validMain = makeTake(offsets: [0, -1.0, 4.5, -1.5, 0, 0, 0, 2.0, -1.0, 0], volume: 0.4, rate: 48_000)
        let validRepeat = makeTake(offsets: [0, -0.9, 4.6, -1.4, 0, 0, 0, 1.9, -1.1, 0], volume: 0.405, rate: 48_000)
        let spatial = try XCTUnwrap(SpeakerProbe.combine(takes: [validMain], profile: .default))

        // 1. 采样率不匹配或不支持
        for badRate in [44_100, 96_000, 0] {
            let badRateRep = SpeakerTake(report: validRepeat.report, systemVolume: 0.4, rate: badRate)
            XCTAssertThrowsError(try MeasurementRecord.make(
                takes: [validMain],
                spatial: spatial,
                report: spatial.report,
                targetProfile: .default,
                gains: spatial.report.gains,
                verification: nil,
                repeatMeasurement: badRateRep
            ))
        }

        // 2. 音量差 >= 0.01、越界系统音量、非有限系统音量
        for badVol: Float in [0.411, 0.389, -0.01, 1.01, .nan, .infinity, -.infinity] {
            let badVolRep = SpeakerTake(report: validRepeat.report, systemVolume: badVol, rate: 48_000)
            XCTAssertThrowsError(try MeasurementRecord.make(
                takes: [validMain],
                spatial: spatial,
                report: spatial.report,
                targetProfile: .default,
                gains: spatial.report.gains,
                verification: nil,
                repeatMeasurement: badVolRep
            ))
        }

        // 3. 短数组与非有限频响
        let shortRep = SpeakerTake(
            report: SpeakerProbe.Report(relativeDB: [0, 1, 2], targetDB: [0, 0, 0], trusted: [true, true], gains: [0, 0]),
            systemVolume: 0.4,
            rate: 48_000
        )
        XCTAssertThrowsError(try MeasurementRecord.make(
            takes: [validMain],
            spatial: spatial,
            report: spatial.report,
            targetProfile: .default,
            gains: spatial.report.gains,
            verification: nil,
            repeatMeasurement: shortRep
        ))

        let nanRep = SpeakerTake(
            report: SpeakerProbe.Report(
                relativeDB: [.nan] + Array(repeating: 0, count: 9),
                targetDB: TargetProfile.default.targetDB(for: SpeakerProbe.bands),
                trusted: Array(repeating: true, count: 10),
                gains: Array(repeating: 0, count: 10)
            ),
            systemVolume: 0.4,
            rate: 48_000
        )
        XCTAssertThrowsError(try MeasurementRecord.make(
            takes: [validMain],
            spatial: spatial,
            report: spatial.report,
            targetProfile: .default,
            gains: spatial.report.gains,
            verification: nil,
            repeatMeasurement: nanRep
        ))

        // 4. 与主位共同可信不足 6 段
        let fiveTrustedOnly = [false, false, false, false, false, true, true, true, true, true]
        let under6Rep = makeTake(offsets: [0, 0, 4.5, 0, 0, 0, 0, 0, 0, 0], poor: fiveTrustedOnly, volume: 0.4, rate: 48_000)
        XCTAssertThrowsError(try MeasurementRecord.make(
            takes: [validMain],
            spatial: spatial,
            report: spatial.report,
            targetProfile: .default,
            gains: spatial.report.gains,
            verification: nil,
            repeatMeasurement: under6Rep
        ))

        // 5. verification.repeatability 存在但未提供 repeatMeasurement 或与 repeatMeasurement 不一致
        let verifyTake = makeTake(offsets: [0, -0.2, 0.8, -0.3, 0, 0, 0, 0.4, -0.2, 0], volume: 0.4, rate: 48_000)
        let verWithRep = try XCTUnwrap(Verification(
            reference: validMain,
            measured: verifyTake,
            targetDB: spatial.report.targetDB,
            repeated: validRepeat
        ))
        XCTAssertThrowsError(try MeasurementRecord.make(
            takes: [validMain],
            spatial: spatial,
            report: spatial.report,
            targetProfile: .default,
            gains: spatial.report.gains,
            verification: verWithRep,
            repeatMeasurement: nil
        ))
        let otherRepeat = makeTake(offsets: [0, -0.1, 3.0, -0.5, 0, 0, 0, 1.0, -0.5, 0], volume: 0.4, rate: 48_000)
        XCTAssertThrowsError(try MeasurementRecord.make(
            takes: [validMain],
            spatial: spatial,
            report: spatial.report,
            targetProfile: .default,
            gains: spatial.report.gains,
            verification: verWithRep,
            repeatMeasurement: otherRepeat
        ))

        // 6. 磁盘 JSON 中 repeatPoint 损坏（短数组或共同可信不足 6 段）时进入只读保护且不覆盖原文件
        let validRecord = try MeasurementRecord.make(
            takes: [validMain],
            spatial: spatial,
            report: spatial.report,
            targetProfile: .default,
            gains: spatial.report.gains,
            verification: nil,
            repeatMeasurement: validRepeat,
            name: "合法原声再测"
        )
        let badPayloads: [[String: Any]] = [
            ["relativeDB": [0.0, 1.0], "trusted": Array(repeating: true, count: 10)],
            ["relativeDB": Array(repeating: 0.0, count: 10), "trusted": [true, true, true, true, true, false, false, false, false, false]],
        ]
        for badRepeatJSON in badPayloads {
            let dir = try makeTempDirectory()
            defer { cleanupTempDirectory(dir) }
            let seed = MeasurementHistoryStore(directory: dir)
            XCTAssertTrue(seed.add(validRecord))
            let fileURL = dir.appendingPathComponent(MeasurementHistoryStore.fileName)
            var rawObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any])
            var recs = try XCTUnwrap(rawObj["records"] as? [[String: Any]])
            recs[0]["repeatPoint"] = badRepeatJSON
            rawObj["records"] = recs
            let tampered = try JSONSerialization.data(withJSONObject: rawObj)
            try tampered.write(to: fileURL)

            let guarded = MeasurementHistoryStore(directory: dir)
            XCTAssertTrue(guarded.isReadOnly)
            XCTAssertTrue(guarded.records.isEmpty)
            XCTAssertNotNil(guarded.errorMessage)
            XCTAssertFalse(guarded.add(validRecord))
            XCTAssertEqual(try Data(contentsOf: fileURL), tampered)
        }
    }

    @MainActor
    func testTwoStoresInterleavedWritesExternalCorruptionProtectionAndRecoveryLoad() throws {
        let dir = try makeTempDirectory()
        defer { cleanupTempDirectory(dir) }
        let fileURL = dir.appendingPathComponent(MeasurementHistoryStore.fileName)

        let bt = LocalPlayer.Output(id: "bt-interleave", name: "Sync BT", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })
        player.apply(makeTake(offsets: [0, 0, 3.5, 0, 0, 0, 0, -1.5, 0, 0]), outputID: bt.id, role: .main)

        let r1 = try MeasurementRecord.capture(player: player, name: "记录1", savedAt: Date(timeIntervalSince1970: 1_760_700_100))
        let r2 = try MeasurementRecord.capture(player: player, name: "记录2", savedAt: Date(timeIntervalSince1970: 1_760_700_200))
        let r3 = try MeasurementRecord.capture(player: player, name: "记录3", savedAt: Date(timeIntervalSince1970: 1_760_700_300))
        let r4 = try MeasurementRecord.capture(player: player, name: "记录4", savedAt: Date(timeIntervalSince1970: 1_760_700_400))

        // 1. 两个 Store 同目录同时启动：storeA 先写 r1，旧实例 storeB 写 r2 必须被拒绝且不丢失 r1
        let storeA = MeasurementHistoryStore(directory: dir)
        let storeB = MeasurementHistoryStore(directory: dir)
        XCTAssertFalse(storeA.isReadOnly)
        XCTAssertFalse(storeB.isReadOnly)

        XCTAssertTrue(storeA.add(r1))
        XCTAssertEqual(storeA.records, [r1])

        XCTAssertFalse(storeB.add(r2))
        XCTAssertTrue(storeB.isReadOnly)
        XCTAssertTrue(storeB.records.isEmpty, "拒绝写入时旧实例内存应保持不动")
        XCTAssertNotNil(storeB.errorMessage)
        XCTAssertEqual(MeasurementHistoryStore(directory: dir).records, [r1], "磁盘原记录不得被旧实例覆盖")

        // storeB 重新加载后可写入 r2，保留 r1
        XCTAssertTrue(storeB.load())
        XCTAssertFalse(storeB.isReadOnly)
        XCTAssertNil(storeB.errorMessage)
        XCTAssertEqual(storeB.records, [r1])
        XCTAssertTrue(storeB.add(r2))
        XCTAssertEqual(storeB.records, [r2, r1])

        // 2. storeA 此时已过期：delete(r1) 与 add(r3) 均被拒绝，不改动内存也不覆盖磁盘 [r2, r1]
        XCTAssertFalse(storeA.delete(id: r1.id))
        XCTAssertTrue(storeA.isReadOnly)
        XCTAssertEqual(storeA.records, [r1])
        XCTAssertNotNil(storeA.errorMessage)
        XCTAssertFalse(storeA.add(r3))
        XCTAssertEqual(storeA.records, [r1])
        XCTAssertEqual(MeasurementHistoryStore(directory: dir).records, [r2, r1])

        // storeA 重新加载后可追加 r3
        XCTAssertTrue(storeA.load())
        XCTAssertFalse(storeA.isReadOnly)
        XCTAssertEqual(storeA.records, [r2, r1])
        XCTAssertTrue(storeA.add(r3))
        XCTAssertEqual(storeA.records, [r3, r2, r1])

        // 3. 运行期间磁盘文件在外部被破坏：storeA 拒绝 add/delete，内存和损坏原文件均保持不动
        let validBackup = try Data(contentsOf: fileURL)
        let corruptBytes = Data("{externally corrupted".utf8)
        try corruptBytes.write(to: fileURL)

        XCTAssertFalse(storeA.add(r4))
        XCTAssertTrue(storeA.isReadOnly)
        XCTAssertEqual(storeA.records, [r3, r2, r1])
        XCTAssertNotNil(storeA.errorMessage)
        XCTAssertEqual(try Data(contentsOf: fileURL), corruptBytes)

        XCTAssertFalse(storeA.delete(id: r3.id))
        XCTAssertEqual(storeA.records, [r3, r2, r1])
        XCTAssertEqual(try Data(contentsOf: fileURL), corruptBytes)

        // 损坏状态下重新加载仍保持只读且不覆盖文件
        XCTAssertFalse(storeA.load())
        XCTAssertTrue(storeA.isReadOnly)
        XCTAssertTrue(storeA.records.isEmpty)
        XCTAssertEqual(try Data(contentsOf: fileURL), corruptBytes)

        // 4. 修复原文件后恢复加载并恢复写入能力
        try validBackup.write(to: fileURL)
        XCTAssertTrue(storeA.load())
        XCTAssertFalse(storeA.isReadOnly)
        XCTAssertNil(storeA.errorMessage)
        XCTAssertEqual(storeA.records, [r3, r2, r1])
        XCTAssertTrue(storeA.add(r4))
        XCTAssertEqual(storeA.records, [r4, r3, r2, r1])
    }

    @MainActor
    func testLoadSessionConfirmRequestIDPreventsStaleConfirm() throws {
        let bt = LocalPlayer.Output(id: "bt-req-id", name: "ReqID BT", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })
        let main = makeTake(offsets: [0, 0, 4.0, 0, 0, 0, 0, 0, 0, 0])
        let spatial = try XCTUnwrap(SpeakerProbe.combine(takes: [main], profile: .default))
        let targetGains: [Float] = [0, 1.5, -2.0, 0.5, 0, 0, 0, 1.0, -0.5, 0]
        let record = try MeasurementRecord.make(
            takes: [main],
            spatial: spatial,
            report: spatial.report,
            targetProfile: .default,
            gains: targetGains,
            verification: nil,
            name: "请求 ID 校验"
        )

        var session = MeasurementHistoryLoadSession()
        let firstReq = try XCTUnwrap(session.prepareLoad(record: record, player: player, isMeasurementBusy: false))

        // 错误 requestID 不消耗 pending 也不改动播放器
        XCTAssertFalse(session.confirmLoad(requestID: UUID(), player: player, isMeasurementBusy: false))
        XCTAssertEqual(session.pending, firstReq)
        XCTAssertNotEqual(player.gains, targetGains)

        // 取消后旧 requestID 不可再确认
        session.cancel()
        XCTAssertFalse(session.confirmLoad(requestID: firstReq.id, player: player, isMeasurementBusy: false))
        XCTAssertNotEqual(player.gains, targetGains)

        // 重新准备后使用匹配 requestID 正常载入
        let secondReq = try XCTUnwrap(session.prepareLoad(record: record, player: player, isMeasurementBusy: false))
        XCTAssertTrue(session.confirmLoad(requestID: secondReq.id, player: player, isMeasurementBusy: false))
        XCTAssertNil(session.pending)
        XCTAssertEqual(player.gains, targetGains)
    }
}
