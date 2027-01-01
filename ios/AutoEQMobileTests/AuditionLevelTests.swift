import AVFoundation
import XCTest
@testable import AutoEQMobile

final class AuditionLevelTests: XCTestCase {

    // MARK: - BS.1770 K-Weighting Numeric Verification

    @MainActor
    func testPlayerPreparesFromAnchorWithoutStartingOutputAndPreservesPlan() async throws {
        let output = LocalPlayer.Output(id: "one", name: "Test", isBluetooth: true)
        var captured: AuditionLevel.Request?
        let player = LocalPlayer(levelMatcher: { request in
            captured = request
            return .combine(originalLKFS: -20, correctedLKFS: -23,
                            compareMode: request.compareMode, analyzedSeconds: 4)
        }, outputProvider: { output })
        player.setBand(0, 4)
        player.setAuditionMode(.original)
        player.selectBuiltIn(.chords)
        player.seek(to: 1)
        let initial = player.preampDB
        let original = player.gains
        let task = try XCTUnwrap(player.startBlindTest(compareMode: .bassOnly))
        XCTAssertEqual(player.blindTest?.isPreparing, true)
        player.auditionBlindSlot(.first)
        player.voteBlind(choiceSlot: .first)
        XCTAssertNil(player.blindTest?.activeSlot)
        XCTAssertFalse(player.isPlaying)
        player.setLoop(false)
        player.setBand(0, -2)
        await task.value
        XCTAssertEqual(captured, .init(source: .builtin(.chords), startTime: 1, gains: original,
                                       compareMode: .bassOnly, loop: true))
        XCTAssertEqual(player.blindTest?.canAudition, true)
        XCTAssertEqual(player.blindTest?.extraGainDB(for: .original), -3)
        XCTAssertEqual(player.blindTest?.extraGainDB(for: .bassOnly), 0)
        XCTAssertNil(player.blindTest?.resultLevelSummary)
        XCTAssertFalse(player.isPlaying)
        player.cancelBlindTest()
        XCTAssertEqual(player.auditionMode, .original)
        XCTAssertEqual(player.preampDB, initial)
        XCTAssertEqual(player.gains, original)
        XCTAssertNil(player.blindTest)
    }

    @MainActor
    func testLateLevelResultAfterCancelCannotReplaceNewSession() async throws {
        let (stream, start) = AsyncStream<Void>.makeStream()
        var waiting: CheckedContinuation<AuditionLevel, Never>?
        var calls = 0
        let player = LocalPlayer(levelMatcher: { request in
            calls += 1
            if calls == 1 {
                return await withCheckedContinuation { continuation in
                    waiting = continuation
                    start.yield(())
                }
            }
            return .unavailable(.silentOrBelowGate, compareMode: request.compareMode)
        }, outputProvider: { nil })
        let old = try XCTUnwrap(player.startBlindTest(compareMode: .full))
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        start.finish()
        player.cancelBlindTest()
        let new = try XCTUnwrap(player.startBlindTest(compareMode: .bassOnly))
        waiting?.resume(returning: .combine(originalLKFS: -17, correctedLKFS: -14,
                                            compareMode: .full, analyzedSeconds: 1))
        await old.value
        await new.value
        XCTAssertEqual(player.blindTest?.compareMode, .bassOnly)
        XCTAssertEqual(player.blindTest?.canAudition, false)
        XCTAssertEqual(player.blindTest?.isUnavailablePendingChoice, true)
        player.continueBlindWithoutMatching()
        XCTAssertEqual(player.blindTest?.canAudition, true)
        XCTAssertEqual(player.blindTest?.extraGainDB(for: .bassOnly), 0)
        XCTAssertNil(player.blindTest?.matchedLevel)
        XCTAssertFalse(player.isPlaying)
        player.close()
        XCTAssertFalse(player.isBlindSessionActive)
    }

    @MainActor
    func testRouteOrSourceChangeDuringAnalysisInvalidatesBlindTest() async throws {
        var route: LocalPlayer.Output? = .init(id: "a", name: "Same", isBluetooth: true)
        let player = LocalPlayer(levelMatcher: { request in
            .combine(originalLKFS: -20, correctedLKFS: -19, compareMode: request.compareMode, analyzedSeconds: 3)
        }, outputProvider: { route })
        let switched = try XCTUnwrap(player.startBlindTest())
        route = .init(id: "b", name: "Same", isBluetooth: true)
        await switched.value
        XCTAssertNil(player.blindTest)
        let switchedTransport = try XCTUnwrap(player.startBlindTest())
        route = .init(id: "b", name: "Same", isBluetooth: false)
        player.refreshOutput()
        await switchedTransport.value
        XCTAssertNil(player.blindTest)
        let changed = try XCTUnwrap(player.startBlindTest())
        player.selectBuiltIn(.chords)
        await changed.value
        XCTAssertNil(player.blindTest)
        XCTAssertFalse(player.isPlaying)
    }

    func testPreparationRealProgressAndThreeRoundSummary() {
        var test = BlindTest(compareMode: .full, roundOrders: [true, false, true], levelState: .preparing)
        XCTAssertFalse(test.canAudition)
        test.markHeard(.first)
        XCTAssertTrue(test.heardSlots.isEmpty)
        test.applyLevelResult(.combine(originalLKFS: -21, correctedLKFS: -18, compareMode: .full, analyzedSeconds: 6))
        XCTAssertEqual(test.extraGainDB(for: .full), -3)
        XCTAssertEqual(test.extraGainDB(for: .original), 0)
        XCTAssertEqual(test.extraGainDB(for: .bassOnly), 0)
        for _ in 0..<3 {
            XCTAssertNil(test.resultLevelSummary)
            XCTAssertFalse(test.canVote)
            _ = test.select(.first)
            for elapsed in [Double.nan, .infinity, -1, 0.599] {
                test.recordListenProgress(for: .first, elapsedSeconds: elapsed)
            }
            test.recordListenProgress(for: .second, elapsedSeconds: 1)
            XCTAssertTrue(test.heardSlots.isEmpty)
            test.recordListenProgress(for: .first, elapsedSeconds: 0.6)
            _ = test.select(.second)
            XCTAssertFalse(test.canVote)
            test.recordListenProgress(for: .second, elapsedSeconds: 0.61)
            XCTAssertTrue(test.submit(choiceSlot: .first))
        }
        XCTAssertEqual(test.correctedVotes, 2)
        XCTAssertTrue(test.isFinished)
        XCTAssertNotNil(test.resultLevelSummary)
        XCTAssertFalse(test.canAudition)
    }

    func testBS1770LoudnessAt48kHzMatchesDesktopReference() throws {
        let rate = 48_000.0
        let cases: [(hz: Double, expectedLKFS: Double)] = [
            (63.0, -26.36767),
            (997.0, -23.01025),
            (6000.0, -19.67178),
        ]
        for item in cases {
            let signal = makeSine(hz: item.hz, amplitude: 0.1, duration: 2.0, sampleRate: rate)
            let lkfs = try XCTUnwrap(AuditionLevel.loudnessLKFS(channels: [signal], sampleRate: rate))
            XCTAssertEqual(lkfs, item.expectedLKFS, accuracy: 0.04, "48 kHz \(item.hz) Hz LKFS 偏差超限")
        }
    }

    func testBS1770LoudnessAt44_1kHzMatchesDesktopReference() throws {
        let rate = 44_100.0
        let cases: [(hz: Double, expectedLKFS: Double)] = [
            (63.0, -26.36765),
            (997.0, -23.00503),
            (6000.0, -19.66078),
        ]
        for item in cases {
            let signal = makeSine(hz: item.hz, amplitude: 0.1, duration: 2.0, sampleRate: rate)
            let lkfs = try XCTUnwrap(AuditionLevel.loudnessLKFS(channels: [signal], sampleRate: rate))
            XCTAssertEqual(lkfs, item.expectedLKFS, accuracy: 0.12, "44.1 kHz \(item.hz) Hz LKFS 偏差超限")
        }
    }

    func testStereoSummingAndHalfAmplitudeScaling() throws {
        for rate in [48_000.0, 44_100.0] {
            let mono = makeSine(hz: 997.0, amplitude: 0.1, duration: 2.0, sampleRate: rate)
            let half = makeSine(hz: 997.0, amplitude: 0.05, duration: 2.0, sampleRate: rate)

            let monoLKFS = try XCTUnwrap(AuditionLevel.loudnessLKFS(channels: [mono], sampleRate: rate))
            let stereoLKFS = try XCTUnwrap(AuditionLevel.loudnessLKFS(channels: [mono, mono], sampleRate: rate))
            let halfLKFS = try XCTUnwrap(AuditionLevel.loudnessLKFS(channels: [half], sampleRate: rate))

            XCTAssertEqual(stereoLKFS - monoLKFS, 3.0103, accuracy: 0.01, "双声道相同信号应增加 +3.0103 dB")
            XCTAssertEqual(halfLKFS - monoLKFS, -6.0206, accuracy: 0.01, "幅值减半应降低 -6.0206 dB")
        }
    }

    func testNaturalVolumeVariationAndSilenceGates() throws {
        let rate = 48_000.0
        let loud = makeSine(hz: 997.0, amplitude: 0.2, duration: 1.0, sampleRate: rate)
        // 振幅 0.005（约 -49 LKFS）：高于 -70 LKFS 绝对门，但低于强段逾 10 LU，应被相对门剔除。
        let quiet = makeSine(hz: 997.0, amplitude: 0.005, duration: 1.0, sampleRate: rate)
        let silence = [Float](repeating: 0, count: Int(rate))

        let loudOnlyLKFS = try XCTUnwrap(AuditionLevel.loudnessLKFS(channels: [loud], sampleRate: rate))
        let dynamicLKFS = try XCTUnwrap(AuditionLevel.loudnessLKFS(channels: [loud + quiet + silence], sampleRate: rate))
        let withSilenceLKFS = try XCTUnwrap(AuditionLevel.loudnessLKFS(channels: [loud + silence + silence], sampleRate: rate))

        // 若无相对/绝对门限，3 秒中仅 1 秒有效会使电平下降约 4.77 dB；门限启用后应紧密贴近强段。
        XCTAssertEqual(dynamicLKFS, loudOnlyLKFS, accuracy: 1.0, "相对与绝对静音门应排除弱段和静音段")
        XCTAssertGreaterThan(dynamicLKFS, loudOnlyLKFS - 1.2)
        XCTAssertEqual(withSilenceLKFS, loudOnlyLKFS, accuracy: 1.0)
    }

    func testShortBelowGateZeroNaNExtremeAndUnsupportedFormatReturnNil() {
        // 短音频 (< 0.4s)
        XCTAssertNil(AuditionLevel.loudnessLKFS(channels: [makeSine(hz: 997, amplitude: 0.1, duration: 0.39, sampleRate: 48_000)], sampleRate: 48_000))
        XCTAssertNil(AuditionLevel.loudnessLKFS(channels: [makeSine(hz: 997, amplitude: 0.1, duration: 0.39, sampleRate: 44_100)], sampleRate: 44_100))

        // 低于 -70 LKFS 绝对底限（amp 1e-4 约 -83 LKFS）
        XCTAssertNil(AuditionLevel.loudnessLKFS(channels: [makeSine(hz: 997, amplitude: 1e-4, duration: 2.0, sampleRate: 48_000)], sampleRate: 48_000))

        // 全零静音
        XCTAssertNil(AuditionLevel.loudnessLKFS(channels: [[Float](repeating: 0, count: 96_000)], sampleRate: 48_000))

        // NaN / Inf / 极端幅值
        var withNaN = makeSine(hz: 997, amplitude: 0.1, duration: 1.0, sampleRate: 48_000)
        withNaN[10_000] = .nan
        XCTAssertNil(AuditionLevel.loudnessLKFS(channels: [withNaN], sampleRate: 48_000))

        var withInf = makeSine(hz: 997, amplitude: 0.1, duration: 1.0, sampleRate: 48_000)
        withInf[5_000] = .infinity
        XCTAssertNil(AuditionLevel.loudnessLKFS(channels: [withInf], sampleRate: 48_000))

        var withExtreme = makeSine(hz: 997, amplitude: 0.1, duration: 1.0, sampleRate: 48_000)
        withExtreme[1_000] = Float.greatestFiniteMagnitude
        XCTAssertNil(AuditionLevel.loudnessLKFS(channels: [withExtreme], sampleRate: 48_000))

        // 不支持的声道数、采样率与通道长度不匹配
        let valid = makeSine(hz: 997, amplitude: 0.1, duration: 1.0, sampleRate: 48_000)
        XCTAssertNil(AuditionLevel.loudnessLKFS(channels: [], sampleRate: 48_000))
        XCTAssertNil(AuditionLevel.loudnessLKFS(channels: [valid, valid, valid], sampleRate: 48_000))
        XCTAssertNil(AuditionLevel.loudnessLKFS(channels: [valid, Array(valid.dropLast())], sampleRate: 48_000))
        XCTAssertNil(AuditionLevel.loudnessLKFS(channels: [valid], sampleRate: 16_000))
        XCTAssertNil(AuditionLevel.loudnessLKFS(channels: [valid], sampleRate: 384_000))
        XCTAssertNil(AuditionLevel.loudnessLKFS(channels: [valid], sampleRate: .nan))
    }

    // MARK: - Combine & Policy Guards

    func testCombineEnforcesNonPositiveTrimsAndRejectsExcessiveDelta() {
        let boosted = AuditionLevel.combine(originalLKFS: -24.0, correctedLKFS: -19.8, compareMode: .full, analyzedSeconds: 4.0)
        assertMatchedNonPositive(boosted)
        XCTAssertEqual(boosted.originalExtraGainDB, 0, accuracy: 1e-6)
        XCTAssertEqual(boosted.correctedExtraGainDB, -4.2, accuracy: 1e-4)
        XCTAssertEqual(boosted.extraGainDB(for: .original), 0, accuracy: 1e-6)
        XCTAssertEqual(boosted.extraGainDB(for: .full), -4.2, accuracy: 1e-4)
        XCTAssertEqual(boosted.extraGainDB(for: .bassOnly), 0, accuracy: 1e-6, "未匹配的模式不得误用衰减")

        let cut = AuditionLevel.combine(originalLKFS: -20.0, correctedLKFS: -23.7, compareMode: .bassOnly, analyzedSeconds: 4.0)
        assertMatchedNonPositive(cut)
        XCTAssertEqual(cut.originalExtraGainDB, -3.7, accuracy: 1e-4)
        XCTAssertEqual(cut.correctedExtraGainDB, 0, accuracy: 1e-6)
        XCTAssertEqual(cut.extraGainDB(for: .original), -3.7, accuracy: 1e-4)
        XCTAssertEqual(cut.extraGainDB(for: .bassOnly), 0, accuracy: 1e-6)

        let equal = AuditionLevel.combine(originalLKFS: -22.0, correctedLKFS: -22.0, compareMode: .full, analyzedSeconds: 4.0)
        assertMatchedNonPositive(equal)
        XCTAssertEqual(equal.originalExtraGainDB, 0)
        XCTAssertEqual(equal.correctedExtraGainDB, 0)
        XCTAssertEqual(equal.originalExtraGainDB.sign, .plus)
        XCTAssertEqual(equal.correctedExtraGainDB.sign, .plus)

        // 超出合理增益差：必须明确返回不可用，严禁强行截断宣称成功
        let tooLargePos = AuditionLevel.combine(originalLKFS: -30.0, correctedLKFS: -17.5, compareMode: .full, analyzedSeconds: 4.0)
        assertUnavailable(tooLargePos, expected: .excessiveDelta)

        let tooLargeNeg = AuditionLevel.combine(originalLKFS: -15.0, correctedLKFS: -30.0, compareMode: .full, analyzedSeconds: 4.0)
        assertUnavailable(tooLargeNeg, expected: .excessiveDelta)

        assertUnavailable(AuditionLevel.combine(originalLKFS: -20, correctedLKFS: -20, compareMode: .original, analyzedSeconds: 4.0),
                          expected: .unsupportedMode)
        assertUnavailable(AuditionLevel.combine(originalLKFS: -20, correctedLKFS: -20, compareMode: .full, analyzedSeconds: 0.3),
                          expected: .tooShort)
        assertUnavailable(AuditionLevel.combine(originalLKFS: nil, correctedLKFS: -20, compareMode: .full, analyzedSeconds: 4.0),
                          expected: .silentOrBelowGate)
        assertUnavailable(AuditionLevel.combine(originalLKFS: .nan, correctedLKFS: -20, compareMode: .full, analyzedSeconds: 4.0),
                          expected: .nonFiniteSignal)
    }

    // MARK: - Offline AVAudioEngine Render & Post-Match Error

    func testOfflineRenderFlat1kBoost1kCutAndPostMatchError() async throws {
        let sine48 = makeSine(hz: 1000.0, amplitude: 0.1, duration: 2.0, sampleRate: 48_000)
        let url48 = try writeTempWAV(channels: [sine48, sine48], sampleRate: 48_000)
        defer { try? FileManager.default.removeItem(at: url48) }

        let sine441 = makeSine(hz: 1000.0, amplitude: 0.1, duration: 2.0, sampleRate: 44_100)
        let url441 = try writeTempWAV(channels: [sine441], sampleRate: 44_100)
        defer { try? FileManager.default.removeItem(at: url441) }

        let buf48 = try makePCMBuffer(channels: [sine48, sine48], sampleRate: 48_000)
        let buf441 = try makePCMBuffer(channels: [sine441], sampleRate: 44_100)

        // 1) 平直 EQ：双侧额外衰减接近 0 且非正
        let flatGains = [Float](repeating: 0, count: 10)
        let flatLevel = await AuditionLevel.match(.init(source: .file(url48), gains: flatGains, compareMode: .full, loop: false))
        assertMatchedNonPositive(flatLevel)
        XCTAssertEqual(flatLevel.analyzedSeconds, 2.0, accuracy: 0.01)
        XCTAssertEqual(flatLevel.originalExtraGainDB, 0, accuracy: 0.05)
        XCTAssertEqual(flatLevel.correctedExtraGainDB, 0, accuracy: 0.05)

        // 2) 1 kHz +5 dB 提升（48 kHz 立体声）：校正更响，仅对校正侧施加负衰减，匹配后误差极小
        let boostGains: [Float] = [0, 0, 0, 0, 0, 5.0, 0, 0, 0, 0]
        let boostLevel = await AuditionLevel.match(.init(source: .file(url48), gains: boostGains, compareMode: .full, loop: false))
        assertMatchedNonPositive(boostLevel)
        XCTAssertEqual(boostLevel.originalExtraGainDB, 0, accuracy: 1e-6)
        XCTAssertEqual(boostLevel.correctedExtraGainDB, -5.0, accuracy: 0.7)
        let boostResidual = try postMatchErrorDB(buffer: buf48, gains: boostGains, level: boostLevel)
        XCTAssertLessThan(boostResidual, 0.15, "1 kHz 提升匹配后残余响度差应小于 0.15 dB")

        // 3) 1 kHz +5 dB 提升（44.1 kHz 单声道）
        let boost441 = await AuditionLevel.match(.init(source: .file(url441), gains: boostGains, compareMode: .full, loop: false))
        assertMatchedNonPositive(boost441)
        XCTAssertEqual(boost441.originalExtraGainDB, 0, accuracy: 1e-6)
        XCTAssertEqual(boost441.correctedExtraGainDB, -5.0, accuracy: 0.7)
        let boost441Residual = try postMatchErrorDB(buffer: buf441, gains: boostGains, level: boost441)
        XCTAssertLessThan(boost441Residual, 0.15, "44.1 kHz 单声道匹配后残余响度差应小于 0.15 dB")

        // 4) 1 kHz -5 dB 衰减：原声更响，仅对原声侧施加负衰减，匹配后误差极小
        let cutGains: [Float] = [0, 0, 0, 0, 0, -5.0, 0, 0, 0, 0]
        let cutLevel = await AuditionLevel.match(.init(source: .file(url48), gains: cutGains, compareMode: .full, loop: false))
        assertMatchedNonPositive(cutLevel)
        XCTAssertEqual(cutLevel.correctedExtraGainDB, 0, accuracy: 1e-6)
        XCTAssertEqual(cutLevel.originalExtraGainDB, -5.0, accuracy: 0.7)
        let cutResidual = try postMatchErrorDB(buffer: buf48, gains: cutGains, level: cutLevel)
        XCTAssertLessThan(cutResidual, 0.15, "1 kHz 衰减匹配后残余响度差应小于 0.15 dB")
    }

    func testOfflineRenderBassOnlyModeAndBuiltInTracks() async throws {
        let gains: [Float] = [0, 0, -5.0, 0, 0, 5.0, 0, 0, 0, 0]

        let sine1k = makeSine(hz: 1000.0, amplitude: 0.1, duration: 2.0, sampleRate: 48_000)
        let url1k = try writeTempWAV(channels: [sine1k, sine1k], sampleRate: 48_000)
        defer { try? FileManager.default.removeItem(at: url1k) }

        let sine125 = makeSine(hz: 125.0, amplitude: 0.1, duration: 2.0, sampleRate: 48_000)
        let url125 = try writeTempWAV(channels: [sine125, sine125], sampleRate: 48_000)
        defer { try? FileManager.default.removeItem(at: url125) }

        // 1 kHz 在 .bassOnly 下旁路，额外衰减应接近 0；在 .full 下则衰减校正侧约 5 dB
        let bassOn1k = await AuditionLevel.match(.init(source: .file(url1k), gains: gains, compareMode: .bassOnly, loop: false))
        assertMatchedNonPositive(bassOn1k)
        XCTAssertEqual(bassOn1k.originalExtraGainDB, 0, accuracy: 0.25)
        XCTAssertEqual(bassOn1k.correctedExtraGainDB, 0, accuracy: 0.25)

        let fullOn1k = await AuditionLevel.match(.init(source: .file(url1k), gains: gains, compareMode: .full, loop: false))
        assertMatchedNonPositive(fullOn1k)
        XCTAssertEqual(fullOn1k.correctedExtraGainDB, -5.0, accuracy: 0.7)

        // 125 Hz 在 .bassOnly 下生效，原声更响，原声侧衰减约 5 dB，且匹配后误差极小
        let bassOn125 = await AuditionLevel.match(.init(source: .file(url125), gains: gains, compareMode: .bassOnly, loop: false))
        assertMatchedNonPositive(bassOn125)
        XCTAssertEqual(bassOn125.correctedExtraGainDB, 0, accuracy: 1e-6)
        XCTAssertEqual(bassOn125.originalExtraGainDB, -5.0, accuracy: 0.7)
        let buf125 = try makePCMBuffer(channels: [sine125, sine125], sampleRate: 48_000)
        let residual125 = try postMatchErrorDB(buffer: buf125, gains: gains, level: bassOn125)
        XCTAssertLessThan(residual125, 0.15)

        // 内置参考信号全路径验证（含起点与循环边界）
        let realisticGains: [Float] = [0, -2.5, -4.5, -1.5, 0, 2.0, 1.5, -1.5, 1.0, 0]
        for track in AuditionTrack.allCases {
            for mode in [EQPlan.AuditionMode.full, .bassOnly] {
                let level = await AuditionLevel.match(.init(source: .builtin(track), startTime: 0.5, gains: realisticGains, compareMode: mode, loop: true))
                assertMatchedNonPositive(level)
                XCTAssertEqual(level.analyzedSeconds, AuditionTrack.durationSeconds, accuracy: 0.01)
            }
        }

        // 内置曲目匹配后残差检验
        let pinkLevel = await AuditionLevel.match(.init(source: .builtin(.pink), startTime: 0, gains: realisticGains, compareMode: .full, loop: false))
        assertMatchedNonPositive(pinkLevel)
        let pinkBuf = try XCTUnwrap(AuditionTrack.pink.makeBuffer(sampleRate: AuditionTrack.sampleRate))
        let pinkResidual = try postMatchErrorDB(buffer: pinkBuf, gains: realisticGains, level: pinkLevel)
        XCTAssertLessThan(pinkResidual, 0.15, "粉红噪声匹配后残余响度差应小于 0.15 dB")

        // 起点接近结尾：非循环过短不可用；循环自动回绕成功
        let shortNonLoop = await AuditionLevel.match(.init(source: .builtin(.bass), startTime: 3.8, gains: realisticGains, compareMode: .full, loop: false))
        assertUnavailable(shortNonLoop, expected: .tooShort)

        let wrappedLoop = await AuditionLevel.match(.init(source: .builtin(.bass), startTime: 3.8, gains: realisticGains, compareMode: .full, loop: true))
        assertMatchedNonPositive(wrappedLoop)
        XCTAssertEqual(wrappedLoop.analyzedSeconds, AuditionTrack.durationSeconds, accuracy: 0.01)
    }

    // MARK: - Local File Bounds, Start Time, Loop & Invalid Inputs

    func testLocalFileExcerptCapStartTimeLoopAndInvalidFiles() async throws {
        let rate = 48_000.0
        // 12 秒合成文件：前 6 秒 125 Hz，后 6 秒 1 kHz，用于验证最大 8 秒上限、起点生效与循环回绕
        let firstHalf = makeSine(hz: 125.0, amplitude: 0.1, duration: 6.0, sampleRate: rate)
        let secondHalf = makeSine(hz: 1000.0, amplitude: 0.1, duration: 6.0, sampleRate: rate)
        let longURL = try writeTempWAV(channels: [firstHalf + secondHalf], sampleRate: rate)
        defer { try? FileManager.default.removeItem(at: longURL) }

        let boost1k: [Float] = [0, 0, 0, 0, 0, 5.0, 0, 0, 0, 0]

        // 从 0 秒读取 12 秒文件：有界片段长度严格限制在 8 秒以内
        let fromStart = await AuditionLevel.match(.init(source: .file(longURL), startTime: 0, gains: boost1k, compareMode: .full, loop: false))
        assertMatchedNonPositive(fromStart)
        XCTAssertEqual(fromStart.analyzedSeconds, AuditionLevel.maximumExcerptSeconds, accuracy: 0.02)

        // 从 6 秒开始读取（纯 1 kHz 区域）：应看到完整 ~5 dB 提升并施加约 -5 dB 衰减
        let fromMid = await AuditionLevel.match(.init(source: .file(longURL), startTime: 6.0, gains: boost1k, compareMode: .full, loop: false))
        assertMatchedNonPositive(fromMid)
        XCTAssertEqual(fromMid.analyzedSeconds, 6.0, accuracy: 0.02)
        XCTAssertEqual(fromMid.correctedExtraGainDB, -5.0, accuracy: 0.7)
        XCTAssertLessThan(fromMid.correctedExtraGainDB, fromStart.correctedExtraGainDB - 1.0,
                          "起点切换至纯 1 kHz 区域后，估计衰减幅度应显著大于前段含 125 Hz 的片段")

        // 接近尾部：非循环不足 0.4s 返回 tooShort；循环回绕返回 8 秒有效片段
        let nearEndNoLoop = await AuditionLevel.match(.init(source: .file(longURL), startTime: 11.8, gains: boost1k, compareMode: .full, loop: false))
        assertUnavailable(nearEndNoLoop, expected: .tooShort)

        let nearEndLoop = await AuditionLevel.match(.init(source: .file(longURL), startTime: 11.8, gains: boost1k, compareMode: .full, loop: true))
        assertMatchedNonPositive(nearEndLoop)
        XCTAssertEqual(nearEndLoop.analyzedSeconds, AuditionLevel.maximumExcerptSeconds, accuracy: 0.02)

        // 全静音文件
        let silentURL = try writeTempWAV(channels: [[Float](repeating: 0, count: Int(rate * 2.0))], sampleRate: rate)
        defer { try? FileManager.default.removeItem(at: silentURL) }
        let silentLevel = await AuditionLevel.match(.init(source: .file(silentURL), gains: boost1k, compareMode: .full, loop: false))
        assertUnavailable(silentLevel, expected: .silentOrBelowGate)

        // 短于 0.4s 的本地文件（即使开启循环也必须返回 tooShort）
        let tinyURL = try writeTempWAV(channels: [makeSine(hz: 1000, amplitude: 0.1, duration: 0.25, sampleRate: rate)], sampleRate: rate)
        defer { try? FileManager.default.removeItem(at: tinyURL) }
        let tinyLevel = await AuditionLevel.match(.init(source: .file(tinyURL), gains: boost1k, compareMode: .full, loop: true))
        assertUnavailable(tinyLevel, expected: .tooShort)

        // 含 NaN 样本的文件
        var nanSamples = makeSine(hz: 1000, amplitude: 0.1, duration: 1.0, sampleRate: rate)
        nanSamples[12_345] = .nan
        let nanURL = try writeTempWAV(channels: [nanSamples], sampleRate: rate)
        defer { try? FileManager.default.removeItem(at: nanURL) }
        let nanLevel = await AuditionLevel.match(.init(source: .file(nanURL), gains: boost1k, compareMode: .full, loop: false))
        assertUnavailable(nanLevel, expected: .nonFiniteSignal)

        // 不支持的采样率（16 kHz）
        let lowRateURL = try writeTempWAV(channels: [makeSine(hz: 1000, amplitude: 0.1, duration: 1.0, sampleRate: 16_000)], sampleRate: 16_000)
        defer { try? FileManager.default.removeItem(at: lowRateURL) }
        let lowRateLevel = await AuditionLevel.match(.init(source: .file(lowRateURL), gains: boost1k, compareMode: .full, loop: false))
        assertUnavailable(lowRateLevel, expected: .unsupportedFormat)

        // 不支持的 3 声道文件
        let threeChURL = try writeTemp3ChannelCAF(frameCount: Int(rate), sampleRate: rate)
        defer { try? FileManager.default.removeItem(at: threeChURL) }
        let threeChLevel = await AuditionLevel.match(.init(source: .file(threeChURL), gains: boost1k, compareMode: .full, loop: false))
        assertUnavailable(threeChLevel, expected: .unsupportedFormat)

        // 非本地文件 URL 与不存在路径
        let remoteURL = try XCTUnwrap(URL(string: "https://example.com/blocked.wav"))
        let remoteLevel = await AuditionLevel.match(.init(source: .file(remoteURL), gains: boost1k, compareMode: .full))
        assertUnavailable(remoteLevel, expected: .invalidSource)

        let missingURL = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).wav")
        let missingLevel = await AuditionLevel.match(.init(source: .file(missingURL), gains: boost1k, compareMode: .full))
        assertUnavailable(missingLevel, expected: .invalidSource)

        // 非法参数：模式、增益个数、NaN 增益、越界增益、非法起点
        assertUnavailable(await AuditionLevel.match(.init(source: .builtin(.bass), gains: boost1k, compareMode: .original)),
                          expected: .unsupportedMode)
        assertUnavailable(await AuditionLevel.match(.init(source: .builtin(.bass), gains: [0, 0, 0], compareMode: .full)),
                          expected: .invalidGains)
        assertUnavailable(await AuditionLevel.match(.init(source: .builtin(.bass), gains: [.nan, 0, 0, 0, 0, 0, 0, 0, 0, 0], compareMode: .full)),
                          expected: .invalidGains)
        assertUnavailable(await AuditionLevel.match(.init(source: .builtin(.bass), gains: [12, 0, 0, 0, 0, 0, 0, 0, 0, 0], compareMode: .full)),
                          expected: .invalidGains)
        assertUnavailable(await AuditionLevel.match(.init(source: .builtin(.bass), startTime: -0.5, gains: boost1k, compareMode: .full)),
                          expected: .invalidSource)
        assertUnavailable(await AuditionLevel.match(.init(source: .builtin(.bass), startTime: .nan, gains: boost1k, compareMode: .full)),
                          expected: .invalidSource)
    }

    // MARK: - Cancellation & Off-Main-Thread Safety

    func testCancellationReturnsCancelledAndMidFlightCancelStopsPromptly() async {
        let gains: [Float] = [0, 0, -3.0, 0, 0, 2.0, 0, 0, 0, 0]
        let request = AuditionLevel.Request(source: .builtin(.pink), startTime: 0, gains: gains, compareMode: .full, loop: true)

        // 预先取消的任务直接返回 .cancelled（先等待取消标志生效，避免调度竞态）
        let preCancelledTask = Task { () -> AuditionLevel in
            while !Task.isCancelled {
                await Task.yield()
            }
            return await AuditionLevel.match(request)
        }
        preCancelledTask.cancel()
        let preResult = await preCancelledTask.value
        assertUnavailable(preResult, expected: .cancelled)

        // 渲染中途取消（通过确定性取消检查在读取/渲染循环中触发）
        var checks = 0
        let midResult = AuditionLevel.evaluate(request) {
            checks += 1
            return checks > 5
        }
        assertUnavailable(midResult, expected: .cancelled)
        XCTAssertGreaterThan(checks, 5)
    }

    @MainActor
    func testMatchCanBeAwaitedFromMainActor() async {
        let gains: [Float] = [0, 0, -3.0, 0, 0, 2.0, 0, 0, 0, 0]
        let level = await AuditionLevel.match(.init(source: .builtin(.chords), gains: gains, compareMode: .full, loop: true))
        assertMatchedNonPositive(level)
    }

    // MARK: - Synthetic Signal & Buffer Helpers

    private func makeSine(hz: Double, amplitude: Double, duration: Double, sampleRate: Double) -> [Float] {
        let count = Int((duration * sampleRate).rounded())
        let step = 2.0 * Double.pi * hz / sampleRate
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            out[i] = Float(amplitude * sin(step * Double(i)))
        }
        return out
    }

    private func makePCMBuffer(channels: [[Float]], sampleRate: Double) throws -> AVAudioPCMBuffer {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels.count),
            interleaved: false
        ) else {
            throw NSError(domain: "AuditionLevelTests", code: 10)
        }
        let frameCount = channels[0].count
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let dst = buffer.floatChannelData else {
            throw NSError(domain: "AuditionLevelTests", code: 11)
        }
        for ch in 0..<channels.count {
            channels[ch].withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                dst[ch].update(from: base, count: frameCount)
            }
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        return buffer
    }

    private func writeTempWAV(channels: [[Float]], sampleRate: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("audition-level-\(UUID().uuidString).wav")
        let buffer = try makePCMBuffer(channels: channels, sampleRate: sampleRate)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels.count,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try file.write(from: buffer)
        return url
    }

    private func writeTemp3ChannelCAF(frameCount: Int, sampleRate: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("audition-level-3ch-\(UUID().uuidString).caf")
        guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_3_0_A) else {
            throw NSError(domain: "AuditionLevelTests", code: 12)
        }
        let bufferFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            interleaved: false,
            channelLayout: layout
        )
        let fileFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            interleaved: true,
            channelLayout: layout
        )
        guard let buffer = AVAudioPCMBuffer(pcmFormat: bufferFormat, frameCapacity: AVAudioFrameCount(frameCount)),
              let dst = buffer.floatChannelData else {
            throw NSError(domain: "AuditionLevelTests", code: 13)
        }
        let step = 2.0 * Double.pi * 1000.0 / sampleRate
        for i in 0..<frameCount {
            let sample = Float(0.1 * sin(step * Double(i)))
            dst[0][i] = sample
            dst[1][i] = sample
            dst[2][i] = sample
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let file = try AVAudioFile(
            forWriting: url,
            settings: fileFormat.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try file.write(from: buffer)
        return url
    }

    private func postMatchErrorDB(buffer: AVAudioPCMBuffer,
                                  gains: [Float],
                                  level: AuditionLevel) throws -> Double {
        let plan = EQPlan(gains: gains, sampleRate: buffer.format.sampleRate)
        let origFloor = plan.preampDB + level.extraGainDB(for: .original)
        let corrFloor = plan.preampDB + level.extraGainDB(for: level.compareMode)
        XCTAssertLessThanOrEqual(origFloor, plan.preampDB + 1e-6)
        XCTAssertLessThanOrEqual(corrFloor, plan.preampDB + 1e-6)

        let origLKFS = try unwrapLKFS(AuditionLevel.renderAndMeasure(
            excerpt: buffer, plan: plan, mode: .original, globalGainFloor: origFloor
        ))
        let corrLKFS = try unwrapLKFS(AuditionLevel.renderAndMeasure(
            excerpt: buffer, plan: plan, mode: level.compareMode, globalGainFloor: corrFloor
        ))
        return abs(corrLKFS - origLKFS)
    }

    private func unwrapLKFS(_ result: Swift.Result<Double, AuditionLevel.Reason>) throws -> Double {
        switch result {
        case .success(let value):
            return value
        case .failure(let reason):
            throw NSError(domain: "AuditionLevelTests", code: 20, userInfo: [
                NSLocalizedDescriptionKey: "离线渲染失败: \(reason)"
            ])
        }
    }

    private func assertMatchedNonPositive(_ level: AuditionLevel,
                                          file: StaticString = #filePath,
                                          line: UInt = #line) {
        XCTAssertEqual(level.status, .matched, file: file, line: line)
        XCTAssertTrue(level.isAvailable, file: file, line: line)
        XCTAssertNil(level.reason, file: file, line: line)
        XCTAssertGreaterThanOrEqual(level.analyzedSeconds, AuditionLevel.minimumExcerptSeconds, file: file, line: line)
        XCTAssertLessThanOrEqual(level.analyzedSeconds, AuditionLevel.maximumExcerptSeconds + 0.01, file: file, line: line)
        XCTAssertLessThanOrEqual(level.originalExtraGainDB, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(level.correctedExtraGainDB, 0, file: file, line: line)
        XCTAssertTrue(level.originalExtraGainDB == 0 || level.correctedExtraGainDB == 0,
                      "原声与校正额外衰减中至少一个必须为 0", file: file, line: line)
        XCTAssertTrue(level.originalExtraGainDB.isFinite && level.correctedExtraGainDB.isFinite,
                      file: file, line: line)
        XCTAssertFalse(level.statusSummary.contains("精确等响"), file: file, line: line)
    }

    private func assertUnavailable(_ level: AuditionLevel,
                                   expected: AuditionLevel.Reason,
                                   file: StaticString = #filePath,
                                   line: UInt = #line) {
        XCTAssertEqual(level.status, .unavailable(expected), file: file, line: line)
        XCTAssertFalse(level.isAvailable, file: file, line: line)
        XCTAssertEqual(level.reason, expected, file: file, line: line)
        XCTAssertEqual(level.originalExtraGainDB, 0, file: file, line: line)
        XCTAssertEqual(level.correctedExtraGainDB, 0, file: file, line: line)
        XCTAssertEqual(level.extraGainDB(for: .original), 0, file: file, line: line)
        XCTAssertEqual(level.extraGainDB(for: .full), 0, file: file, line: line)
        XCTAssertEqual(level.extraGainDB(for: .bassOnly), 0, file: file, line: line)
        XCTAssertNil(level.originalLKFS, file: file, line: line)
        XCTAssertNil(level.correctedLKFS, file: file, line: line)
    }
}
