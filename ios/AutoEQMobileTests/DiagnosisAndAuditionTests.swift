import AVFoundation
import XCTest
@testable import AutoEQMobile

final class DiagnosisAndAuditionTests: XCTestCase {
    private let allTrusted = [Bool](repeating: false, count: 10)

    func testBuiltInAuditionTracksAreSafeFiniteAndDistinct() {
        var rmsByTrack: [AuditionTrack: Double] = [:]
        for track in AuditionTrack.allCases {
            let samples = track.samples(sampleRate: 48_000)
            XCTAssertEqual(samples.count, 48_000 * 4, "\(track.rawValue) 长度应为 4 秒")
            XCTAssertTrue(samples.allSatisfy(\.isFinite), "\(track.rawValue) 样本必须全部有限")
            let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
            XCTAssertGreaterThan(peak, 0.05, "\(track.rawValue) 不能接近静音")
            XCTAssertLessThanOrEqual(peak, AuditionTrack.peakCeiling + 0.001, "\(track.rawValue) 峰值不得超过安全上限")
            XCTAssertLessThan(abs(samples[0]), 0.001)
            XCTAssertLessThan(abs(samples[samples.count - 1]), 0.001)
            let rms = sqrt(samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count))
            rmsByTrack[track] = rms
            XCTAssertNotNil(track.makeBuffer(sampleRate: 48_000))
        }
        XCTAssertEqual(rmsByTrack.count, 3)
        XCTAssertTrue(AuditionTrack.bass.samples(sampleRate: 16_000).isEmpty)
    }

    func testTargetProfileDefaultMatchesLegacySlopeBitForBit() {
        let legacy = SpeakerProbe.bands.map { min(3.0, max(-3.0, -0.8 * log2($0 / 1000.0))) }
        let computed = TargetProfile.default.targetDB(for: SpeakerProbe.bands)
        for i in SpeakerProbe.bands.indices {
            XCTAssertEqual(computed[i], legacy[i], accuracy: 1e-12)
        }
    }

    func testTargetProfileSlopesBassShelfAndStrengthRespectBounds() {
        let flat = TargetProfile(slope: .flat, bassShelf: .none, strength: .standard).targetDB(for: SpeakerProbe.bands)
        let warm = TargetProfile(slope: .warm, bassShelf: .full, strength: .firm).targetDB(for: SpeakerProbe.bands)
        // 1 kHz 锚点始终为 0 dB
        XCTAssertEqual(flat[5], 0.0, accuracy: 1e-9)
        XCTAssertEqual(warm[5], 0.0, accuracy: 1e-9)
        // 柔和下倾 + 低架在 125 Hz 高于平直监听，在 8 kHz 低于平直监听
        XCTAssertGreaterThan(warm[2], flat[2] + 1.5)
        XCTAssertLessThan(warm[8], flat[8] - 1.5)

        // 即使强度 90%，31 Hz 与 16 kHz 也绝不允许正增益，全段增益仍严格约束在 [-5, +3]
        let measured = [-42.0, -35, -20, -30, -30, -30, -30, -36, -34, -44]
        let firm = TargetProfile(slope: .warm, bassShelf: .full, strength: .firm)
        let report = SpeakerProbe.makeReport(measured: measured, poor: allTrusted, profile: firm)
        XCTAssertLessThanOrEqual(report.gains[0], 0.0001)
        XCTAssertLessThanOrEqual(report.gains[9], 0.0001)
        XCTAssertTrue(report.gains.allSatisfy { $0 >= -5.0001 && $0 <= 3.0001 })
    }

    func testMultiPointPowerAveragingAndSpatialNullProtection() throws {
        // 3 个听音位：125 Hz 均存在一致驻波峰（+6 dB）；250 Hz 仅在主听位出现窄谷（跨度 > 5 dB）
        let baseTarget = TargetProfile.default.targetDB(for: SpeakerProbe.bands)
        func makeTake(_ offsets: [Double]) -> SpeakerTake {
            let m = SpeakerProbe.bands.indices.map { baseTarget[$0] + offsets[$0] - 30.0 }
            let report = SpeakerProbe.makeReport(measured: m, poor: allTrusted)
            return SpeakerTake(report: report, systemVolume: 0.3, rate: 48_000)
        }
        let main = makeTake([0, 0, 6.0, -7.5, 0, 0, 0, 0, 0, 0])
        let left = makeTake([0, 0, 5.5, -0.5, 0, 0, 0, 0, 0, 0])
        let right = makeTake([0, 0, 6.2, 0.2, 0, 0, 0, 0, 0, 0])

        let spatial = try XCTUnwrap(SpeakerProbe.combine(takes: [main, left, right], profile: .default))
        XCTAssertEqual(spatial.pointCount, 3)
        // 一致的 125 Hz 驻波峰应被有效衰减
        XCTAssertLessThan(spatial.report.gains[2], -3.0)
        // 250 Hz 空间跨度 > 5 dB，应触发局部抵消保护且禁止正增益
        XCTAssertGreaterThan(spatial.spreadDB[3], 5.0)
        XCTAssertTrue(spatial.nullProtected[3])
        XCTAssertLessThanOrEqual(spatial.report.gains[3], 0.0001)
    }

    func testMultiPointExcludesMismatchedVolumeOrRate() throws {
        let base = TargetProfile.default.targetDB(for: SpeakerProbe.bands).map { $0 - 30.0 }
        let main = SpeakerTake(report: SpeakerProbe.makeReport(measured: base, poor: allTrusted), systemVolume: 0.3, rate: 48_000)
        let wrongVol = SpeakerTake(report: SpeakerProbe.makeReport(measured: base, poor: allTrusted), systemVolume: 0.38, rate: 48_000)
        let wrongRate = SpeakerTake(report: SpeakerProbe.makeReport(measured: base, poor: allTrusted), systemVolume: 0.3, rate: 44_100)
        let spatial = try XCTUnwrap(SpeakerProbe.combine(takes: [main, wrongVol, wrongRate]))
        XCTAssertEqual(spatial.pointCount, 1)
    }

    func testEQPlanBassOnlyModePreservesHeadroomAndPredictedResponseConverges() {
        let gains: [Float] = [0, -2.0, -4.5, -1.5, 0, 3.0, 2.0, -2.0, 1.5, 0]
        let plan = EQPlan(gains: gains, sampleRate: 48_000)
        XCTAssertLessThan(plan.preampDB, 0)
        // bassOnly 仅开启 <= 250 Hz（索引 0..3）
        XCTAssertTrue(plan.bandEnabled(2, mode: .bassOnly))
        XCTAssertTrue(plan.bandEnabled(3, mode: .bassOnly))
        XCTAssertFalse(plan.bandEnabled(4, mode: .bassOnly))
        XCTAssertFalse(plan.bandEnabled(5, mode: .bassOnly))
        XCTAssertEqual(plan.responseDB(at: 1000, mode: .original), 0, accuracy: 1e-9)
        XCTAssertLessThan(plan.responseDB(at: 125, mode: .bassOnly), -4.0)
        XCTAssertEqual(abs(plan.responseDB(at: 4000, mode: .bassOnly)), 0, accuracy: 0.25)

        // 预估校正响应应显著降低对目标的 RMS 偏差
        let target = TargetProfile.default.targetDB(for: SpeakerProbe.bands)
        var measured = target.map { $0 - 30.0 }
        measured[2] += 7.0
        measured[7] -= 5.0
        let report = SpeakerProbe.makeReport(measured: measured, poor: allTrusted)
        let corrPlan = EQPlan(gains: report.gains, sampleRate: 48_000)
        let predicted = corrPlan.predictedRelativeDB(from: report, mode: .full)
        func rms(_ vals: [Double]) -> Double {
            sqrt(vals.indices.reduce(0.0) { $0 + pow(vals[$1] - report.targetDB[$1], 2) } / Double(vals.count))
        }
        XCTAssertLessThan(rms(predicted), rms(report.relativeDB) - 1.0)
    }

    func testEQPlanBassOnlyOfflineRenderModifies125HzAndPreserves1kHz() throws {
        let plan = EQPlan(gains: [0, 0, -5.0, 0, 0, 5.0, 0, 0, 0, 0], sampleRate: 48_000)
        let orig125 = try renderToneRMS(hz: 125, plan: plan, mode: .original)
        let bass125 = try renderToneRMS(hz: 125, plan: plan, mode: .bassOnly)
        let orig1k = try renderToneRMS(hz: 1000, plan: plan, mode: .original)
        let bass1k = try renderToneRMS(hz: 1000, plan: plan, mode: .bassOnly)
        let full1k = try renderToneRMS(hz: 1000, plan: plan, mode: .full)

        let delta125 = 20 * log10(bass125 / max(orig125, 1e-12))
        let delta1kBass = 20 * log10(bass1k / max(orig1k, 1e-12))
        let delta1kFull = 20 * log10(full1k / max(orig1k, 1e-12))
        XCTAssertEqual(delta125, -5.0, accuracy: 0.7, "仅低频模式应衰减 125 Hz 约 5 dB")
        XCTAssertEqual(delta1kBass, 0.0, accuracy: 0.4, "仅低频模式应对 1 kHz 保持直通且共用前级余量")
        XCTAssertEqual(delta1kFull, 5.0, accuracy: 0.7, "完整模式应提升 1 kHz 约 5 dB")
    }

    func testVerificationResidualRefinementIsConservativeAndSafe() throws {
        let target = TargetProfile.default.targetDB(for: SpeakerProbe.bands)
        let beforeVals = SpeakerProbe.bands.indices.map { i -> Double in
            var v = target[i] - 30.0
            if i == 2 { v += 4.0 }
            if i == 7 { v += 3.6 }
            return v
        }
        let afterVals = SpeakerProbe.bands.indices.map { i -> Double in
            var v = target[i] - 30.0
            if i == 2 { v += 2.8 } // 复测后仍有明显正向残差
            if i == 7 { v += 2.6 }
            if i == 0 { v -= 4.0 } // 31 Hz 凹陷绝不应被提升
            return v
        }
        let ref = SpeakerTake(report: SpeakerProbe.makeReport(measured: beforeVals, poor: allTrusted), systemVolume: 0.3, rate: 48_000)
        let after = SpeakerTake(report: SpeakerProbe.makeReport(measured: afterVals, poor: allTrusted), systemVolume: 0.3, rate: 48_000)
        let ver = try XCTUnwrap(Verification(reference: ref, measured: after))
        let proposal = try XCTUnwrap(ver.residualRefinement(currentGains: ref.report.gains, sampleRate: 48_000))
        XCTAssertLessThan(proposal.predictedRMS, proposal.currentRMS - 0.15)
        XCTAssertLessThanOrEqual(proposal.gains[0], 0.0001)
        XCTAssertLessThanOrEqual(proposal.gains[9], 0.0001)
        XCTAssertTrue(proposal.gains.allSatisfy { $0 >= -5.0001 && $0 <= 3.0001 })
        for delta in proposal.changedBands {
            XCTAssertLessThanOrEqual(abs(delta.deltaDB), 1.5001)
        }

        // 已贴合目标时不应提出多余微调
        let onTarget = SpeakerTake(report: SpeakerProbe.makeReport(measured: target.map { $0 - 30.0 }, poor: allTrusted),
                                   systemVolume: 0.3, rate: 48_000)
        let alreadyGood = try XCTUnwrap(Verification(reference: ref, measured: onTarget))
        XCTAssertNil(alreadyGood.residualRefinement(currentGains: ref.report.gains, sampleRate: 48_000))
    }

    func testBlindTestRequiresBothSlotsHeardAndMapsRandomizedVotes() {
        var blind = BlindTest(compareMode: .full, roundOrders: [true, false, true])
        XCTAssertFalse(blind.canVote)
        XCTAssertFalse(blind.submit(choiceSlot: .first))

        // Round 1: first == corrected
        XCTAssertEqual(blind.select(.first), .full)
        blind.markHeard(.first)
        XCTAssertFalse(blind.canVote)
        XCTAssertEqual(blind.select(.second), .original)
        blind.markHeard(.second)
        XCTAssertTrue(blind.canVote)
        XCTAssertTrue(blind.submit(choiceSlot: .first)) // -> corrected

        // Round 2: first == original, second == corrected
        XCTAssertEqual(blind.select(.first), .original)
        blind.markHeard(.first)
        XCTAssertEqual(blind.select(.second), .full)
        blind.markHeard(.second)
        XCTAssertTrue(blind.submit(choiceSlot: .second)) // -> corrected

        // Round 3: tie
        _ = blind.select(.first); blind.markHeard(.first)
        _ = blind.select(.second); blind.markHeard(.second)
        XCTAssertTrue(blind.submit(choiceSlot: nil)) // -> tie

        XCTAssertTrue(blind.isFinished)
        XCTAssertEqual(blind.correctedVotes, 2)
        XCTAssertEqual(blind.originalVotes, 0)
        XCTAssertEqual(blind.tieVotes, 1)
        XCTAssertTrue(blind.conclusion.contains("倾向校正方案"))
    }

    func testAcousticSummaryProfessionalCopyBandRMSAndExport() throws {
        let poor = [true, false, false, false, false, false, false, false, false, false]
        let before = SpeakerTake(
            report: SpeakerProbe.makeReport(measured: [-34, -32, -23, -27, -30, -30, -30, -32, -34, -38], poor: poor),
            systemVolume: 0.3, rate: 48_000
        )
        let after = SpeakerTake(
            report: SpeakerProbe.makeReport(measured: [-34, -31, -27.5, -28.5, -30, -30, -30, -31.5, -33, -38], poor: poor),
            systemVolume: 0.3, rate: 48_000
        )
        let verification = try XCTUnwrap(Verification(reference: before, measured: after))
        let predicted = EQPlan(gains: before.report.gains, sampleRate: 48_000).predictedRelativeDB(from: before.report)
        let summary = AcousticSummary(report: before.report, verification: verification, predictedDB: predicted)

        XCTAssertEqual(summary.ratingLabel, "低频隆起")
        XCTAssertTrue(summary.headline.contains("125 Hz"))
        XCTAssertEqual(summary.bandMetrics.count, 4)
        XCTAssertNotNil(summary.bandMetrics[0].verifiedRMS)
        // 确保不含消费级口语表达
        let fullText = ([summary.ratingLabel, summary.headline] + summary.tips).joined(separator: " ")
        for banned in ["人话", "轰头", "发干", "偏刺", "免版权"] {
            XCTAssertFalse(fullText.contains(banned), "不应包含口语词：\(banned)")
        }

        let exported = AcousticSummary.exportText(gains: before.report.gains,
                                                  preampDB: -1.8,
                                                  speakerName: "桌面参考音箱",
                                                  report: before.report,
                                                  verification: verification,
                                                  predictedDB: predicted)
        XCTAssertTrue(exported.contains("AutoEQ 声学测量摘要与十段 EQ 配置"))
        XCTAssertTrue(exported.contains("桌面参考音箱"))
        XCTAssertTrue(exported.contains("分段 RMS 偏差"))
        XCTAssertTrue(exported.contains("Preamp: -1.8 dB"))
        XCTAssertTrue(exported.contains("31 Hz: +0.0 dB（信号不足，保持 0）"))
        XCTAssertTrue(exported.contains("Filter 3: ON PK Fc 125 Hz Gain"))

        let snapshot = try XCTUnwrap(AcousticSummary.exportSnapshotJSON(
            report: before.report, gains: before.report.gains, preampDB: -1.8,
            predictedDB: predicted, verification: verification
        ))
        XCTAssertTrue(snapshot.contains("AutoEQ.mobile.snapshot.1"))
        XCTAssertFalse(snapshot.contains("桌面参考音箱")) // 匿名快照不包含设备名称
    }

    @MainActor
    func testLocalPlayerAuditionModesTargetSwitchAndBlindLifecycle() {
        let player = LocalPlayer()
        XCTAssertEqual(player.source, .builtin(.bass))
        XCTAssertEqual(player.auditionMode, .full)
        XCTAssertTrue(player.canPlay)
        XCTAssertEqual(player.duration, AuditionTrack.durationSeconds, accuracy: 0.01)

        player.selectBuiltIn(.chords)
        XCTAssertEqual(player.source, .builtin(.chords))
        XCTAssertEqual(player.title, AuditionTrack.chords.title)

        player.setAuditionMode(.bassOnly)
        XCTAssertEqual(player.auditionMode, .bassOnly)
        XCTAssertTrue(player.enabled)
        player.setAuditionMode(.original)
        XCTAssertFalse(player.enabled)

        let warm = TargetProfile(slope: .warm, bassShelf: .mild, strength: .conservative)
        player.updateTargetProfile(warm)
        XCTAssertEqual(player.targetProfile, warm)

        player.seek(to: 1.5)
        XCTAssertEqual(player.currentTime, 1.5, accuracy: 0.01)
        player.seek(to: 99.0)
        XCTAssertLessThan(player.currentTime, player.duration)
        player.setLoop(false)
        XCTAssertFalse(player.loop)

        player.setAuditionMode(.bassOnly)
        player.startBlindTest(compareMode: .bassOnly, roundOrders: [true, false, true])
        XCTAssertNotNil(player.blindTest)
        XCTAssertTrue(player.isBlindSessionActive)
        player.cancelBlindTest()
        XCTAssertNil(player.blindTest)
        XCTAssertFalse(player.isBlindSessionActive)
        XCTAssertEqual(player.auditionMode, .bassOnly)

        player.setBand(2, -3.5)
        XCTAssertEqual(player.gains[2], -3.5, accuracy: 0.01)
        player.resetBand(2)
        XCTAssertEqual(player.gains[2], 0, accuracy: 0.01)

        // 六轮音色偏好学习启动、退出恢复与叠加保护
        player.setBand(2, -2.0)
        player.setAuditionMode(.full)
        player.startTonePreferenceTest(firstIsBoostOrders: [true, false, true, false, true, false])
        XCTAssertNotNil(player.toneTest)
        XCTAssertTrue(player.isBlindSessionActive)
        player.cancelTonePreferenceTest()
        XCTAssertNil(player.toneTest)
        XCTAssertEqual(player.gains[2], -2.0, accuracy: 0.01)

        player.applyTonePreference([2.0, 1.2, 1.2, 0.6, 0, 0, 0, -0.9, -1.2, 2.0])
        XCTAssertEqual(player.gains[0], 0, accuracy: 0.01, "31 Hz 不允许因偏好学习被正向提升")
        XCTAssertEqual(player.gains[9], 0, accuracy: 0.01, "16 kHz 不允许因偏好学习被正向提升")
        XCTAssertEqual(player.gains[2], -0.8, accuracy: 0.05)
        XCTAssertEqual(player.gains[8], -1.2, accuracy: 0.05)
    }

    func testTonePreferenceTestEnforcesBothHeardConsistencyAndExtremesProtection() throws {
        var test = TonePreferenceTest(firstIsBoostOrders: [true, false, true, false, true, false])
        XCTAssertEqual(test.currentRoundNumber, 1)
        XCTAssertEqual(test.currentAxis, .bass)
        XCTAssertFalse(test.canVote)
        XCTAssertFalse(test.submit(choiceSlot: .first))

        // 低频全部偏向增强（R1: first=+1, R3: first=+1, R5: first=+1 -> net +3 >= 2）
        // 高频全部偏向柔和减弱（R2: first=-1, R4: first=-1, R6: first=-1 -> net -3 <= -2）
        let base = [Float](repeating: 0, count: 10)
        for r in 0..<TonePreferenceTest.totalRounds {
            let g1 = test.temporaryGains(from: base, slot: .first)
            let g2 = test.temporaryGains(from: base, slot: .second)
            XCTAssertEqual(g1[0], 0, accuracy: 1e-4)
            XCTAssertEqual(g1[9], 0, accuracy: 1e-4)
            XCTAssertNotEqual(g1, g2)
            test.select(.first); test.markHeard(.first)
            XCTAssertFalse(test.canVote)
            test.select(.second); test.markHeard(.second)
            XCTAssertTrue(test.canVote)
            XCTAssertTrue(test.submit(choiceSlot: .first), "第 \(r + 1) 轮提交失败")
        }

        XCTAssertTrue(test.isFinished)
        let result = try XCTUnwrap(test.result)
        XCTAssertEqual(result.bassDeltaDB, TonePreferenceTest.learnedStepDB, accuracy: 1e-4)
        XCTAssertEqual(result.trebleDeltaDB, -TonePreferenceTest.learnedStepDB, accuracy: 1e-4)
        XCTAssertEqual(result.bandDeltas[0], 0, accuracy: 1e-4)
        XCTAssertEqual(result.bandDeltas[9], 0, accuracy: 1e-4)
        XCTAssertGreaterThan(result.bandDeltas[2], 1.0)
        XCTAssertLessThan(result.bandDeltas[8], -1.0)

        // 混合不一致投票（net = +1 / -1）不应输出任意偏移
        var mixed = TonePreferenceTest(firstIsBoostOrders: [true, true, true, true, true, true])
        let picks: [BlindTest.Slot?] = [.first, .first, .second, .second, .first, nil]
        for pick in picks {
            mixed.select(.first); mixed.markHeard(.first)
            mixed.select(.second); mixed.markHeard(.second)
            XCTAssertTrue(mixed.submit(choiceSlot: pick))
        }
        let mixedResult = try XCTUnwrap(mixed.result)
        XCTAssertEqual(mixedResult.bassDeltaDB, 0, accuracy: 1e-4)
        XCTAssertEqual(mixedResult.trebleDeltaDB, 0, accuracy: 1e-4)
        XCTAssertTrue(mixedResult.bandDeltas.allSatisfy { abs($0) < 1e-5 })
    }

    func testSpeakerProbeSucceedsUnderRoomLowFrequencyRumbleAndCompactSpeakerRolloff() async throws {
        // 模拟真实房间：强低频空调/风扇底噪（50/82 Hz 达 -30 dBFS，高于测试信号总宽带电平）
        // 且小型蓝牙音箱在 31 Hz、63 Hz 与 16 kHz 完全滚降，125 Hz 存在 +5 dB 驻波峰。
        let rate = 48_000
        let fs = Double(rate)
        let lead = Int(1.2 * fs), n = Int(SpeakerProbe.toneDuration * fs), tail = Int(1.0 * fs)
        let total = lead + n + tail
        var samples = [Float](repeating: 0, count: total)
        var seed: UInt64 = 0x1234_5678_9ABC_DEF0
        for k in 0..<total {
            let t = Double(k) / fs
            let rumble = 0.03 * sin(2 * .pi * 50.0 * t) + 0.02 * sin(2 * .pi * 82.0 * t)
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let white = (Double(seed >> 11) / 9007199254740992.0 * 2.0 - 1.0) * 0.0006
            samples[k] = Float(rumble + white)
        }
        let target = TargetProfile.default.targetDB(for: SpeakerProbe.bands)
        let f0 = SpeakerProbe.sweepF0, f1 = SpeakerProbe.sweepF1
        let dur = SpeakerProbe.toneDuration
        let ln = log(f1 / f0)
        let coeff = 2.0 * .pi * f0 * dur / ln
        let r = Int((SpeakerProbe.ramp * fs).rounded())
        for k in 0..<n {
            let t = Double(k) / fs
            let ratio = exp(t * ln / dur)
            let instHz = f0 * ratio
            let phase = coeff * (ratio - 1.0)
            let edge = min(k, n - 1 - k)
            let rampEnv = edge < r ? 0.5 - 0.5 * cos(.pi * Double(edge) / Double(r)) : 1.0
            let tilt = min(3.0, max(-3.0, -0.8 * log2(instHz / 1000.0)))
            let bump125 = 5.0 * exp(-0.5 * pow(log2(instHz / 125.0) / 0.30, 2))
            let rolloff: Double = (instHz < 85.0 || instHz > 11_500.0) ? 0.002 : 1.0
            let amp = 0.015 * rolloff * pow(10.0, (tilt + bump125) / 20.0)
            samples[lead + k] += Float(sin(phase) * rampEnv * amp)
        }
        let report = try await Task.detached { try SpeakerProbe.report(samples, rate: rate) }.value
        XCTAssertTrue(report.trusted[2])
        XCTAssertTrue(report.trusted[5])
        XCTAssertFalse(report.trusted[0])
        XCTAssertFalse(report.trusted[1])
        XCTAssertFalse(report.trusted[9])
        XCTAssertEqual(report.relativeDB[2], target[2] + 5.0, accuracy: 1.0)
        XCTAssertLessThan(report.gains[2], -2.5)
    }

    private func renderToneRMS(hz: Double, plan: EQPlan, mode: EQPlan.AuditionMode) throws -> Double {
        let sampleRate = plan.sampleRate
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false) else {
            throw NSError(domain: "DiagnosisAndAuditionTests", code: 1)
        }
        let totalFrames = AVAudioFrameCount(sampleRate * 0.35)
        let measureStart = totalFrames - AVAudioFrameCount(sampleRate * 0.12)
        let maxFrames: AVAudioFrameCount = 1024
        guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames),
              let inData = input.floatChannelData else {
            throw NSError(domain: "DiagnosisAndAuditionTests", code: 2)
        }
        input.frameLength = totalFrames
        let step = 2.0 * Double.pi * hz / sampleRate
        for i in 0..<Int(totalFrames) {
            let s = Float(0.08 * sin(step * Double(i)))
            inData[0][i] = s
            inData[1][i] = s
        }
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let eq = AVAudioUnitEQ(numberOfBands: 10)
        engine.attach(node)
        engine.attach(eq)
        engine.connect(node, to: eq, format: format)
        engine.connect(eq, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: maxFrames)
        plan.apply(to: eq, mode: mode)
        try engine.start()
        defer { node.stop(); engine.stop() }
        node.scheduleBuffer(input, at: nil, options: [], completionHandler: nil)
        node.play()
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: maxFrames) else {
            throw NSError(domain: "DiagnosisAndAuditionTests", code: 3)
        }
        var rendered: AVAudioFrameCount = 0
        var retries = 0
        var sumSq = 0.0
        var count = 0
        while rendered < totalFrames {
            switch try engine.renderOffline(min(maxFrames, totalFrames - rendered), to: outBuf) {
            case .success:
                retries = 0
                let n = outBuf.frameLength
                guard n > 0, let data = outBuf.floatChannelData else {
                    throw NSError(domain: "DiagnosisAndAuditionTests", code: 4)
                }
                let start = min(Int(n), rendered < measureStart ? Int(measureStart - rendered) : 0)
                for f in start..<Int(n) {
                    let v = Double(data[0][f])
                    sumSq += v * v
                    count += 1
                }
                rendered += n
            case .cannotDoInCurrentContext:
                retries += 1
                if retries > 16 { throw NSError(domain: "DiagnosisAndAuditionTests", code: 5) }
            default:
                throw NSError(domain: "DiagnosisAndAuditionTests", code: 6)
            }
        }
        return sqrt(sumSq / Double(max(count, 1)))
    }
}

/// 叠加响应约束拟合（stackedFit）的数字回归。不声称与桌面端完全等效。
final class StackedFitRegressionTests: XCTestCase {
    private let none = [Bool](repeating: false, count: 10)
    private let base = TargetProfile.default.targetDB(for: SpeakerProbe.bands)

    private func measured(_ offsets: [Double]) -> [Double] {
        var out: [Double] = []
        for i in 0..<10 { out.append(base[i] + offsets[i] - 30.0) }
        return out
    }

    private func response(_ gains: [Float], rate: Double, at hz: Double) -> Double {
        EQPlan(gains: gains, sampleRate: rate).responseDB(at: hz)
    }

    private func desiredError(_ gains: [Float], desired: [Double], rate: Double) -> Double {
        let plan = EQPlan(gains: gains, sampleRate: rate)
        var sum = 0.0
        for i in 0..<10 {
            let e = plan.responseDB(at: SpeakerProbe.bands[i]) - desired[i]
            sum += e * e
        }
        return (sum / 10).squareRoot()
    }

    private func fullRMS(_ report: SpeakerProbe.Report, _ gains: [Float], rate: Double) -> Double {
        let plan = EQPlan(gains: gains, sampleRate: rate)
        var sum = 0.0
        for i in 0..<10 {
            let e = report.relativeDB[i] + plan.responseDB(at: SpeakerProbe.bands[i]) - report.targetDB[i]
            sum += e * e
        }
        return (sum / 10).squareRoot()
    }

    func testStandardStrengthTripletFallsBackToLegacyWhenFullRMSGuardRejectsFit() {
        // 70% 强度、三个相邻 +4 dB 峰：旧的三个 -2.8 dB 叠加后已接近 -4 dB，
        // 更接近 -2.8 的拟合会偏离全目标，应被 full RMS 守卫拒绝并退回基准。
        let report = SpeakerProbe.makeReport(measured: measured([0, 4, 4, 4, 0, 0, 0, 0, 0, 0]), poor: none)
        let legacy: [Float] = [0, -2.8, -2.8, -2.8, 0, 0, 0, 0, 0, 0]
        XCTAssertEqual(report.gains, legacy)
        XCTAssertLessThanOrEqual(fullRMS(report, report.gains, rate: 48_000),
                                 fullRMS(report, legacy, rate: 48_000) + 1e-9)
    }

    func testAdjacentPeakTripletBeatsIndependentGainsWithoutFlatteningEverything() {
        let profile = TargetProfile(slope: .standard, bassShelf: .none, strength: .firm)
        let report = SpeakerProbe.makeReport(measured: measured([0, 5, 5, 5, 0, 0, 0, 0, 0, 0]),
                                             poor: none, profile: profile)
        let legacy: [Float] = [0, -4.5, -4.5, -4.5, 0, 0, 0, 0, 0, 0]
        let factor = profile.strength.factor
        var desired: [Double] = []
        for i in 0..<10 { desired.append(factor * (report.targetDB[i] - report.relativeDB[i])) }

        let newErr = desiredError(report.gains, desired: desired, rate: 48_000)
        let oldErr = desiredError(legacy, desired: desired, rate: 48_000)
        XCTAssertLessThan(newErr, oldErr * 0.8, "叠加拟合应明显降低相对期望校正量的误差")
        XCTAssertLessThanOrEqual(fullRMS(report, report.gains, rate: 48_000),
                                 fullRMS(report, legacy, rate: 48_000) + 1e-9)
        // 中性段保持 0，三个峰值段仅衰减且不越界；并非把全频响强行拉平（仍留有约 30% 残差）。
        XCTAssertEqual(report.gains[0], 0)
        for i in 4..<10 { XCTAssertEqual(report.gains[i], 0, "中性段 \(i) 不应反向校正") }
        for i in 1...3 { XCTAssertTrue(report.gains[i] <= 0 && report.gains[i] >= -5) }
        let residual = report.relativeDB[2] + response(report.gains, rate: 48_000, at: 125) - report.targetDB[2]
        XCTAssertLessThan(abs(residual - 0.5), 0.16, "90% 强度下 125 Hz 理论残差约 +0.5 dB，不应被强行拉平")
    }

    func testSampleRateBoundariesProtectedAndUntrustedBands() {
        let offsets: [Double] = [-6, 0, 4, -4, 0, 0, 0, 4, -4, -6]
        let m = measured(offsets)
        for rate in [44_100, 48_000, 32_000] {
            let report = SpeakerProbe.makeReport(measured: m, poor: none, sampleRate: Double(rate))
            XCTAssertTrue(report.gains.allSatisfy { $0.isFinite && $0 >= -5.0001 && $0 <= 3.0001 })
            XCTAssertLessThanOrEqual(report.gains[0], 0.0001, "31 Hz 禁增益")
            XCTAssertLessThanOrEqual(report.gains[9], 0.0001, "16 kHz 禁增益")
            // 250 Hz 谷需要提升，不允许被邻段压成衰减；125/4k 峰不允许变为提升
            XCTAssertGreaterThanOrEqual(report.gains[3], 0)
            XCTAssertLessThanOrEqual(report.gains[2], 0)
            XCTAssertLessThanOrEqual(report.gains[7], 0)
            XCTAssertGreaterThanOrEqual(report.gains[8], 0)
        }
        // 32 kHz：16 kHz 超出 0.49 × fs，必须为 0 且 EQPlan 视为停用
        let low = SpeakerProbe.makeReport(measured: m, poor: none, sampleRate: 32_000)
        XCTAssertEqual(low.gains[9], 0)
        XCTAssertFalse(EQPlan(gains: low.gains, sampleRate: 32_000).active[9])
        // 无效采样率回退 48 kHz，与显式 48 kHz 一致
        XCTAssertEqual(SpeakerProbe.makeReport(measured: m, poor: none, sampleRate: .nan).gains,
                       SpeakerProbe.makeReport(measured: m, poor: none, sampleRate: 48_000).gains)

        // nullProtected：需要提升的 250 Hz 不得为正
        var protected = [Bool](repeating: false, count: 10)
        protected[3] = true
        let guarded = SpeakerProbe.makeReport(measured: m, poor: none, nullProtected: protected, sampleRate: 48_000)
        XCTAssertLessThanOrEqual(guarded.gains[3], 0.0001)

        // 未信任段为 0，且其测量值不影响其余段结果
        var poor = none
        poor[8] = true
        let a = SpeakerProbe.makeReport(measured: m, poor: poor)
        var altered = m
        altered[8] -= 9
        let b = SpeakerProbe.makeReport(measured: altered, poor: poor)
        XCTAssertEqual(a.gains[8], 0)
        XCTAssertEqual(a.gains, b.gains)
    }

    func testSinglePointMatchesRepeatedIdenticalPointsAndCustomProfileWorks() throws {
        let profile = TargetProfile(slope: .warm, bassShelf: .full, strength: .firm)
        let target = profile.targetDB(for: SpeakerProbe.bands)
        var m: [Double] = []
        let offsets: [Double] = [0, 0, 3.6, -3.4, 0, 0, 0, -3.2, 3.1, 0]
        for i in 0..<10 { m.append(target[i] + offsets[i] - 30.0) }
        let single = SpeakerProbe.makeReport(measured: m, poor: none, profile: profile)
        let take = SpeakerTake(report: single, systemVolume: 0.3, rate: 44_100)

        let one = try XCTUnwrap(SpeakerProbe.combine(takes: [take], profile: profile))
        let three = try XCTUnwrap(SpeakerProbe.combine(takes: [take, take, take], profile: profile))
        XCTAssertEqual(one.pointCount, 1)
        XCTAssertEqual(three.pointCount, 3)
        XCTAssertTrue(three.nullProtected.allSatisfy { !$0 })
        for i in 0..<10 {
            XCTAssertEqual(Double(one.report.gains[i]), Double(three.report.gains[i]), accuracy: 0.1001)
        }
        // 自定义 profile 下同样优于旧独立法，且全目标 RMS 不变差
        let factor = profile.strength.factor
        var desired: [Double] = []
        for i in 0..<10 { desired.append(factor * (one.report.targetDB[i] - one.report.relativeDB[i])) }
        var legacy = [Float](repeating: 0, count: 10)
        for i in 0..<10 {
            var g = min(3.0, max(-5.0, desired[i]))
            if SpeakerProbe.bands[i] < 60 || SpeakerProbe.bands[i] > 12_000 { g = min(g, 0) }
            legacy[i] = Float((g * 10).rounded() / 10)
        }
        XCTAssertLessThanOrEqual(desiredError(one.report.gains, desired: desired, rate: 44_100),
                                 desiredError(legacy, desired: desired, rate: 44_100) + 1e-9)
        XCTAssertLessThanOrEqual(fullRMS(one.report, one.report.gains, rate: 44_100),
                                 fullRMS(one.report, legacy, rate: 44_100) + 1e-9)
        XCTAssertTrue(one.report.gains.contains { abs($0) > 0.5 }, "不应退化为全零")
    }
}
