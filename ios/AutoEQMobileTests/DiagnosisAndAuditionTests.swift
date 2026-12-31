import AVFoundation
import UniformTypeIdentifiers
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

final class ParametricEQExportTests: XCTestCase {
    private struct ParsedFilter: Equatable {
        let number: Int
        let frequencyHz: Int
        let gainDB: Double
        let gainToken: String
        let qToken: String
    }

    private struct ParsedDocument {
        let preampDB: Double
        let preampToken: String
        let filters: [ParsedFilter]
    }

    private func parseParametricEQ(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws -> ParsedDocument {
        XCTAssertFalse(text.contains("\r"), "仅允许 LF 换行", file: file, line: line)
        XCTAssertTrue(text.unicodeScalars.allSatisfy(\.isASCII), "机器格式不得包含非 ASCII 或中文字符", file: file, line: line)
        let lines = text.components(separatedBy: "\n")
        XCTAssertGreaterThanOrEqual(lines.count, 2, "至少包含 Preamp 与一条 Filter", file: file, line: line)
        XCTAssertTrue(lines.allSatisfy { !$0.isEmpty }, "不得包含空行", file: file, line: line)

        let preampLine = lines[0]
        XCTAssertTrue(preampLine.hasPrefix("Preamp: "), "首行必须以 Preamp: 开头", file: file, line: line)
        XCTAssertTrue(preampLine.hasSuffix(" dB"), "首行必须以 dB 结尾", file: file, line: line)
        let preampToken = String(preampLine.dropFirst("Preamp: ".count).dropLast(" dB".count))
        XCTAssertFalse(preampToken.contains(","), "Preamp 必须使用 POSIX 小数点", file: file, line: line)
        XCTAssertTrue(preampToken.contains("."), "Preamp 应保留一位小数", file: file, line: line)
        XCTAssertNotEqual(preampToken, "-0.0", "不得输出负零预衰减", file: file, line: line)
        XCTAssertFalse(preampToken.hasPrefix("+"), "Preamp 不得带正号", file: file, line: line)
        let preampDB = try XCTUnwrap(Double(preampToken), "无法解析 Preamp 数值", file: file, line: line)
        XCTAssertLessThanOrEqual(preampDB, 0.0, "Preamp 必须非正", file: file, line: line)

        var filters: [ParsedFilter] = []
        for raw in lines.dropFirst() {
            let tokens = raw.split(separator: " ").map(String.init)
            XCTAssertEqual(tokens.count, 12, "Filter 行字段数量必须严格为 12: \(raw)", file: file, line: line)
            guard tokens.count == 12 else { continue }
            XCTAssertEqual(tokens[0], "Filter", file: file, line: line)
            XCTAssertTrue(tokens[1].hasSuffix(":"), file: file, line: line)
            let number = try XCTUnwrap(Int(tokens[1].dropLast()), file: file, line: line)
            XCTAssertEqual(tokens[2], "ON", file: file, line: line)
            XCTAssertEqual(tokens[3], "PK", file: file, line: line)
            XCTAssertEqual(tokens[4], "Fc", file: file, line: line)
            let hz = try XCTUnwrap(Int(tokens[5]), file: file, line: line)
            XCTAssertEqual(tokens[6], "Hz", file: file, line: line)
            XCTAssertEqual(tokens[7], "Gain", file: file, line: line)
            let gainToken = tokens[8]
            XCTAssertFalse(gainToken.contains(","), "Gain 必须使用 POSIX 小数点", file: file, line: line)
            XCTAssertTrue(gainToken.contains("."), "Gain 应保留一位小数", file: file, line: line)
            XCTAssertNotEqual(gainToken, "-0.0", "不得输出负零增益", file: file, line: line)
            let gainDB = try XCTUnwrap(Double(gainToken), file: file, line: line)
            XCTAssertGreaterThanOrEqual(abs(gainDB), 0.05, "不得输出零增益滤波器", file: file, line: line)
            XCTAssertEqual(tokens[9], "dB", file: file, line: line)
            XCTAssertEqual(tokens[10], "Q", file: file, line: line)
            let qToken = tokens[11]
            XCTAssertEqual(qToken, "1.41", file: file, line: line)
            filters.append(ParsedFilter(number: number, frequencyHz: hz, gainDB: gainDB, gainToken: gainToken, qToken: qToken))
        }
        return ParsedDocument(preampDB: preampDB, preampToken: preampToken, filters: filters)
    }

    func testSparseGainsExportContiguousFilterNumbersWithoutGaps() throws {
        // 索引 0(31Hz), 2(125Hz), 5(1000Hz), 8(8000Hz) 非零；其余为 0 或小于阈值 0.05 的微噪
        let gains: [Float] = [-2.5, 0.04, -3.5, 0, -0.04, 2.0, 0, 0, -1.5, 0]
        let text = try XCTUnwrap(AcousticSummary.exportParametricEQ(gains: gains, referenceSampleRate: 48_000))
        let parsed = try parseParametricEQ(text)

        XCTAssertEqual(parsed.filters.map(\.number), [1, 2, 3, 4], "滤波器编号必须从 1 连续递增且无跳空")
        XCTAssertEqual(parsed.filters.map(\.frequencyHz), [31, 125, 1000, 8000])
        XCTAssertEqual(parsed.filters.map(\.gainToken), ["-2.5", "-3.5", "2.0", "-1.5"])
        XCTAssertEqual(parsed.filters.map(\.qToken), ["1.41", "1.41", "1.41", "1.41"])
    }

    func testSignDecimalPointPreampAndCrossSampleRateHeadroom() throws {
        // 仅衰减时预衰减为 0.0 dB（非正且无负零）
        let cutsOnly: [Float] = [-3.2, 0, -4.5, 0, -1.8, 0, 0, 0, 0, 0]
        let cutsText = try XCTUnwrap(AcousticSummary.exportParametricEQ(gains: cutsOnly))
        let cutsParsed = try parseParametricEQ(cutsText)
        XCTAssertEqual(cutsParsed.preampToken, "0.0")
        XCTAssertEqual(cutsParsed.preampDB, 0.0, accuracy: 1e-9)

        // 含正向提升时，预衰减应不高于 44.1 kHz 与 48 kHz 中更保守（更负）的值
        let boosted: [Float] = [0, 0, 2.5, 3.0, 2.0, 0, -2.5, 0, 0, 1.5]
        let payload = try XCTUnwrap(AcousticSummary.parametricEQPayload(gains: boosted, referenceSampleRate: 44_100))
        let boostedParsed = try parseParametricEQ(payload.text)
        let plan441 = EQPlan(gains: boosted, sampleRate: 44_100)
        let plan48 = EQPlan(gains: boosted, sampleRate: 48_000)
        let safestPreamp = Double(min(plan441.preampDB, plan48.preampDB))
        XCTAssertEqual(boostedParsed.preampDB, safestPreamp, accuracy: 0.05)
        XCTAssertLessThan(boostedParsed.preampDB, -3.0)
        XCTAssertEqual(payload.filterCount, boostedParsed.filters.count)
        XCTAssertEqual(Double(payload.preampDB), boostedParsed.preampDB, accuracy: 0.05)

        // 32 kHz 参考采样率下 16 kHz 不满足 EQPlan.isActive，不应导出第 10 段
        let at32kText = try XCTUnwrap(AcousticSummary.exportParametricEQ(gains: boosted, referenceSampleRate: 32_000))
        let at32kParsed = try parseParametricEQ(at32kText)
        XCTAssertFalse(at32kParsed.filters.contains { $0.frequencyHz == 16000 })
        XCTAssertEqual(at32kParsed.filters.map(\.number), Array(1...at32kParsed.filters.count))
    }

    func testInvalidAndAllZeroGainsAreRejected() throws {
        XCTAssertNil(AcousticSummary.exportParametricEQ(gains: Array(repeating: 0, count: 10)))
        XCTAssertNil(AcousticSummary.exportParametricEQ(gains: [0.04, -0.04, 0, 0, 0, 0, 0, 0, 0, 0]))
        XCTAssertNil(AcousticSummary.exportParametricEQ(gains: []))
        XCTAssertNil(AcousticSummary.exportParametricEQ(gains: Array(repeating: -1, count: 9)))
        XCTAssertNil(AcousticSummary.exportParametricEQ(gains: Array(repeating: -1, count: 11)))
        XCTAssertNil(AcousticSummary.exportParametricEQ(gains: [0, .nan, 0, 0, 0, 0, 0, 0, 0, 0]))
        XCTAssertNil(AcousticSummary.exportParametricEQ(gains: [0, .infinity, 0, 0, 0, 0, 0, 0, 0, 0]))
        XCTAssertNil(AcousticSummary.exportParametricEQ(gains: [0, -.infinity, 0, 0, 0, 0, 0, 0, 0, 0]))
        // 32 kHz 下仅有被停用的 16 kHz 非零时也不得导出空滤波器文件
        XCTAssertNil(AcousticSummary.exportParametricEQ(gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 2.5], referenceSampleRate: 32_000))

        // 越界有限值应沿用 EQPlan 的 ±6 dB 限幅规整
        let extreme: [Float] = [12.0, -10.5, 0, 0, 0, 0, 0, 0, 0, 0]
        let clampedText = try XCTUnwrap(AcousticSummary.exportParametricEQ(gains: extreme))
        let clampedParsed = try parseParametricEQ(clampedText)
        XCTAssertEqual(clampedParsed.filters.map(\.gainToken), ["6.0", "-6.0"])
    }

    func testExportContainsNoReportDeviceIdentityOrTimestampMetadata() throws {
        let gains: [Float] = [-1.5, -3.0, -2.5, 0.5, 1.0, 0, -0.5, 1.5, -1.0, -2.0]
        let text = try XCTUnwrap(AcousticSummary.exportParametricEQ(gains: gains, referenceSampleRate: 48_000))
        let parsed = try parseParametricEQ(text)
        XCTAssertEqual(parsed.filters.count, 9)

        let forbidden = ["AutoEQ", "声学", "输出设备", "目标曲线", "说明", "蓝牙", "iPhone", "http", "://", "202"]
        for token in forbidden {
            XCTAssertFalse(text.contains(token), "纯参数文件不应包含报告/设备/时间码字段: \(token)")
        }

        // 旧 exportText 保持中文报告行为不变，二者职责分离
        let reportText = AcousticSummary.exportText(gains: gains, preampDB: -2.0, speakerName: "Living Room BT")
        XCTAssertTrue(reportText.contains("AutoEQ 声学测量摘要"))
        XCTAssertTrue(reportText.contains("Living Room BT"))
    }

    func testPreampDisplayFormattingAndAudiomaxxerRangeBoundaries() throws {
        // 仅衰减时为 0.0 dB，与机器文本首行完全一致且在 Audiomaxxer 范围内
        let cutsPayload = try XCTUnwrap(AcousticSummary.parametricEQPayload(
            gains: [-3.2, 0, -4.5, 0, -1.8, 0, 0, 0, 0, 0],
            referenceSampleRate: 48_000
        ))
        XCTAssertEqual(cutsPayload.preampDisplayText, "0.0 dB")
        XCTAssertTrue(cutsPayload.text.hasPrefix("Preamp: \(cutsPayload.preampDisplayText)\n"))
        XCTAssertTrue(cutsPayload.isWithinAudiomaxxerGainRange)

        // 含正向提升时，展示值严格对齐首行 POSIX 一位小数
        let boostedPayload = try XCTUnwrap(AcousticSummary.parametricEQPayload(
            gains: [0, 0, 2.5, 3.0, 2.0, 0, -2.5, 0, 0, 1.5],
            referenceSampleRate: 44_100
        ))
        XCTAssertTrue(boostedPayload.text.hasPrefix("Preamp: \(boostedPayload.preampDisplayText)\n"))
        XCTAssertFalse(boostedPayload.preampDisplayText.contains(","))
        XCTAssertTrue(boostedPayload.isWithinAudiomaxxerGainRange)

        // 关键边界：-12.0 dB 恰好在范围内；-12.1 dB 超出范围且不静默截断；-0.0 / -0.04 规整为 0.0 dB
        let atLimit = AcousticSummary.ParametricEQPayload(
            text: "Preamp: -12.0 dB\nFilter 1: ON PK Fc 1000 Hz Gain 6.0 dB Q 1.41",
            preampDB: -12.0,
            filterCount: 1
        )
        XCTAssertEqual(atLimit.preampDisplayText, "-12.0 dB")
        XCTAssertTrue(atLimit.isWithinAudiomaxxerGainRange)

        let beyondLimit = AcousticSummary.ParametricEQPayload(
            text: "Preamp: -12.1 dB\nFilter 1: ON PK Fc 1000 Hz Gain 6.0 dB Q 1.41",
            preampDB: -12.1,
            filterCount: 1
        )
        XCTAssertEqual(beyondLimit.preampDisplayText, "-12.1 dB")
        XCTAssertFalse(beyondLimit.isWithinAudiomaxxerGainRange)

        let negZero = AcousticSummary.ParametricEQPayload(
            text: "Preamp: 0.0 dB\nFilter 1: ON PK Fc 125 Hz Gain -2.0 dB Q 1.41",
            preampDB: -0.04,
            filterCount: 1
        )
        XCTAssertEqual(negZero.normalizedPreampDB, 0)
        XCTAssertEqual(negZero.preampDisplayText, "0.0 dB")
        XCTAssertTrue(negZero.isWithinAudiomaxxerGainRange)

        let nanPayload = AcousticSummary.ParametricEQPayload(text: "", preampDB: .nan, filterCount: 1)
        XCTAssertFalse(nanPayload.isWithinAudiomaxxerGainRange)
    }

    func testExternalEQExportSnapshotAndFeedbackBranches() throws {
        let negative = AcousticSummary.ParametricEQPayload(
            text: "Preamp: -4.1 dB\nFilter 1: ON PK Fc 500 Hz Gain 2.6 dB Q 1.41",
            preampDB: -4.1,
            filterCount: 1
        )
        let zero = AcousticSummary.ParametricEQPayload(
            text: "Preamp: 0.0 dB\nFilter 1: ON PK Fc 125 Hz Gain -3.0 dB Q 1.41",
            preampDB: 0.0,
            filterCount: 1
        )
        let overLimit = AcousticSummary.ParametricEQPayload(
            text: "Preamp: -12.5 dB\nFilter 1: ON PK Fc 1000 Hz Gain 6.0 dB Q 1.41",
            preampDB: -12.5,
            filterCount: 1
        )

        // 通用完整复制：保留 Preamp 与 Filter，区分尚未生效，且不得出现「绝对值/绝对范围」歧义
        let copiedNeg = ExternalEQFeedback.copied(payload: negative).text
        XCTAssertTrue(copiedNeg.contains("-4.1 dB"))
        XCTAssertFalse(copiedNeg.contains("+4.1"))
        XCTAssertFalse(copiedNeg.contains("绝对值"))
        XCTAssertFalse(copiedNeg.contains("绝对范围"))
        XCTAssertTrue(copiedNeg.contains("Preamp"))
        XCTAssertTrue(copiedNeg.contains("尚未生效"))

        let copiedZero = ExternalEQFeedback.copied(payload: zero).text
        XCTAssertTrue(copiedZero.contains("0.0 dB"))
        XCTAssertTrue(copiedZero.contains("尚未生效"))
        XCTAssertFalse(copiedZero.contains("绝对值"))

        let copiedOver = ExternalEQFeedback.copied(payload: overLimit).text
        XCTAssertTrue(copiedOver.contains("-12.5 dB"))
        XCTAssertTrue(copiedOver.contains("-12.0 dB"))
        XCTAssertFalse(copiedOver.contains("绝对值"))

        // Audiomaxxer 专属滤波行复制反馈：仅 Filter、不含 Preamp、精确负号或 0.0 dB 复位，明确尚未生效
        let amxNeg = try XCTUnwrap(negative.audiomaxxerExport)
        let amxCopiedNeg = ExternalEQFeedback.copiedAudiomaxxerFilters(export: amxNeg).text
        XCTAssertTrue(amxCopiedNeg.contains("-4.1 dB"))
        XCTAssertFalse(amxCopiedNeg.contains("+4.1"))
        XCTAssertFalse(amxCopiedNeg.contains("绝对值"))
        XCTAssertFalse(amxCopiedNeg.contains("绝对范围"))
        XCTAssertTrue(amxCopiedNeg.contains("⋯ → Import"))
        XCTAssertTrue(amxCopiedNeg.contains("全局 Gain"))
        XCTAssertTrue(amxCopiedNeg.contains("不含 Preamp"))
        XCTAssertTrue(amxCopiedNeg.contains("尚未生效"))

        let amxZero = try XCTUnwrap(zero.audiomaxxerExport)
        let amxCopiedZero = ExternalEQFeedback.copiedAudiomaxxerFilters(export: amxZero).text
        XCTAssertTrue(amxCopiedZero.contains("0.0 dB"))
        XCTAssertTrue(amxCopiedZero.contains("复位"))
        XCTAssertTrue(amxCopiedZero.contains("尚未生效"))
        XCTAssertFalse(amxCopiedZero.contains("绝对值"))

        // 冻结快照：保存回调引用导出时冻结的 payload，不受后续新方案影响
        let frozen = ParametricEQExportSnapshot(payload: negative)
        XCTAssertEqual(frozen.document.text, negative.text)
        let savedFrozen = ExternalEQFeedback.saved(fileName: "ParametricEQ.txt", payload: frozen.payload).text
        XCTAssertTrue(savedFrozen.contains("ParametricEQ.txt"))
        XCTAssertTrue(savedFrozen.contains("-4.1 dB"))
        XCTAssertTrue(savedFrozen.contains("尚未生效"))
        XCTAssertFalse(savedFrozen.contains("0.0 dB"))
        XCTAssertFalse(savedFrozen.contains("+4.1"))
        XCTAssertFalse(savedFrozen.contains("绝对值"))

        let savedZero = ExternalEQFeedback.saved(fileName: "ParametricEQ.txt", payload: zero).text
        XCTAssertTrue(savedZero.contains("0.0 dB"))
        XCTAssertTrue(savedZero.contains("尚未生效"))

        let savedOver = ExternalEQFeedback.saved(fileName: "ParametricEQ.txt", payload: overLimit).text
        XCTAssertTrue(savedOver.contains("-12.5 dB"))
        XCTAssertTrue(savedOver.contains("-12.0 dB"))

        // 取消与失败分支保持原语义
        XCTAssertTrue(ExternalEQFeedback.cancelled.text.contains("取消"))
        XCTAssertTrue(ExternalEQFeedback.failed("磁盘已满").text.contains("磁盘已满"))

        // 接收器切换选项与参数键变化检测：预设切换或采样率变化必须触发过期反馈清除
        XCTAssertEqual(ExternalEQTarget.allCases, [.genericFile, .audiomaxxer])
        XCTAssertEqual(ExternalEQTarget.genericFile.title, "通用参数文件")
        XCTAssertEqual(ExternalEQTarget.audiomaxxer.title, "Audiomaxxer")

        let keyA = ExternalEQParameterKey(gains: [0, 0, -3.0, 0, 0, 0, 0, 0, 0, 0], referenceSampleRate: 48_000)
        let keyB = ExternalEQParameterKey(gains: [0, 0, -2.5, 0, 0, 0, 0, 0, 0, 0], referenceSampleRate: 48_000)
        let keyRate = ExternalEQParameterKey(gains: [0, 0, -3.0, 0, 0, 0, 0, 0, 0, 0], referenceSampleRate: 44_100)
        XCTAssertNotEqual(keyA, keyB)
        XCTAssertNotEqual(keyA, keyRate)
        let keyNan1 = ExternalEQParameterKey(gains: [.nan], referenceSampleRate: .nan)
        let keyNan2 = ExternalEQParameterKey(gains: [.nan], referenceSampleRate: .nan)
        XCTAssertEqual(keyNan1, keyNan2)
    }

    func testAudiomaxxerDerivedExportPreservesExactFiltersAndEnforcesBoundaries() throws {
        // 1. 最大十段真实导出：通用载荷保留 Preamp，Audiomaxxer 派生精确省略 Preamp 并完整保留十段顺序与 Q 1.41
        let allTenGains: [Float] = [-2.0, 1.5, -3.0, 2.0, -1.0, 1.2, -0.8, 1.8, -1.5, -2.5]
        let tenPayload = try XCTUnwrap(AcousticSummary.parametricEQPayload(gains: allTenGains, referenceSampleRate: 48_000))
        let tenParsed = try parseParametricEQ(tenPayload.text)
        XCTAssertEqual(tenParsed.filters.count, 10)
        XCTAssertEqual(tenParsed.filters.map(\.frequencyHz), [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000])
        XCTAssertTrue(tenParsed.filters.allSatisfy { $0.qToken == "1.41" })

        let tenAmx = try XCTUnwrap(tenPayload.audiomaxxerExport)
        XCTAssertNil(tenPayload.audiomaxxerBlockedReason)
        XCTAssertEqual(tenAmx.filterCount, 10)
        XCTAssertLessThanOrEqual(tenAmx.filterCount, AcousticSummary.ParametricEQPayload.audiomaxxerMaxBandCount)
        XCTAssertEqual(tenAmx.globalGainDisplayText, tenPayload.preampDisplayText)
        XCTAssertLessThan(tenAmx.globalGainDB, 0)
        XCTAssertFalse(tenAmx.requiresZeroReset)
        XCTAssertFalse(tenAmx.filterOnlyText.contains("Preamp:"))

        let expectedFilterBlock = tenPayload.text.components(separatedBy: "\n").dropFirst().joined(separator: "\n")
        XCTAssertEqual(tenAmx.filterOnlyText, expectedFilterBlock, "Audiomaxxer 派生必须直接复用同一导出载荷的滤波行，保留编号、格式与顺序")
        let amxLines = tenAmx.filterOnlyText.components(separatedBy: "\n")
        XCTAssertEqual(amxLines.count, 10)
        XCTAssertTrue(amxLines.first?.hasPrefix("Filter 1: ON PK Fc 31 Hz ") == true)
        XCTAssertTrue(amxLines.last?.hasPrefix("Filter 10: ON PK Fc 16000 Hz ") == true)
        XCTAssertTrue(amxLines.allSatisfy { $0.hasSuffix(" Q 1.41") })
        XCTAssertTrue(ExternalEQCard.canCopyAudiomaxxer(payload: tenPayload, canExport: true))
        XCTAssertFalse(ExternalEQCard.canCopyAudiomaxxer(payload: tenPayload, canExport: false))
        XCTAssertFalse(ExternalEQCard.canCopyAudiomaxxer(payload: nil, canExport: true))

        // 2. 纯衰减真实导出（0.0 dB 前级）：明确标记 requiresZeroReset
        let cutsPayload = try XCTUnwrap(AcousticSummary.parametricEQPayload(
            gains: [-1.5, 0, -2.5, 0, -1.0, 0, 0, 0, -0.5, 0],
            referenceSampleRate: 48_000
        ))
        let cutsAmx = try XCTUnwrap(cutsPayload.audiomaxxerExport)
        XCTAssertEqual(cutsAmx.globalGainDisplayText, "0.0 dB")
        XCTAssertEqual(cutsAmx.globalGainDB, 0)
        XCTAssertTrue(cutsAmx.requiresZeroReset)
        XCTAssertEqual(cutsAmx.filterCount, 4)
        XCTAssertFalse(cutsAmx.filterOnlyText.contains("Preamp:"))

        // 3. 0.1 dB 浮点精度与 [-12.0, 0.0] 边界：-0.1 / -0.04 / -12.0 允许，低于 -12.0（含 -12.04/-12.1/-12.5）禁用且不截断
        let fineStepPayload = try XCTUnwrap(AcousticSummary.parametricEQPayload(
            gains: [-0.1, 0.2, -0.3, 0.4, -0.5, 0.6, -0.7, 0.8, -0.9, -1.1],
            referenceSampleRate: 48_000
        ))
        let fineStepAmx = try XCTUnwrap(fineStepPayload.audiomaxxerExport)
        XCTAssertEqual(fineStepAmx.filterCount, 10)
        XCTAssertEqual(fineStepAmx.globalGainDisplayText, fineStepPayload.preampDisplayText)
        XCTAssertEqual(fineStepAmx.filterOnlyText, fineStepPayload.text.components(separatedBy: "\n").dropFirst().joined(separator: "\n"))

        let minorNeg = AcousticSummary.ParametricEQPayload(
            text: "Preamp: -0.1 dB\nFilter 1: ON PK Fc 125 Hz Gain -1.0 dB Q 1.41",
            preampDB: -0.1,
            filterCount: 1
        )
        let minorNegAmx = try XCTUnwrap(minorNeg.audiomaxxerExport)
        XCTAssertEqual(minorNegAmx.globalGainDisplayText, "-0.1 dB")
        XCTAssertFalse(minorNegAmx.requiresZeroReset)

        let negZero = AcousticSummary.ParametricEQPayload(
            text: "Preamp: 0.0 dB\nFilter 1: ON PK Fc 125 Hz Gain -2.0 dB Q 1.41",
            preampDB: -0.04,
            filterCount: 1
        )
        let negZeroAmx = try XCTUnwrap(negZero.audiomaxxerExport)
        XCTAssertEqual(negZeroAmx.globalGainDisplayText, "0.0 dB")
        XCTAssertTrue(negZeroAmx.requiresZeroReset)

        let exactLimit = AcousticSummary.ParametricEQPayload(
            text: "Preamp: -12.0 dB\nFilter 1: ON PK Fc 1000 Hz Gain 6.0 dB Q 1.41",
            preampDB: -12.0,
            filterCount: 1
        )
        let exactLimitAmx = try XCTUnwrap(exactLimit.audiomaxxerExport)
        XCTAssertEqual(exactLimitAmx.globalGainDisplayText, "-12.0 dB")
        XCTAssertFalse(exactLimitAmx.requiresZeroReset)
        XCTAssertNil(exactLimit.audiomaxxerBlockedReason)
        XCTAssertTrue(ExternalEQCard.canCopyAudiomaxxer(payload: exactLimit, canExport: true))

        for tooLow in [(-12.04 as Float, "-12.0 dB"), (-12.1 as Float, "-12.1 dB"), (-12.5 as Float, "-12.5 dB")] {
            let belowLimit = AcousticSummary.ParametricEQPayload(
                text: "Preamp: \(tooLow.1)\nFilter 1: ON PK Fc 1000 Hz Gain 6.0 dB Q 1.41",
                preampDB: tooLow.0,
                filterCount: 1
            )
            XCTAssertFalse(belowLimit.isWithinAudiomaxxerGainRange)
            XCTAssertNil(belowLimit.audiomaxxerExport)
            XCTAssertEqual(belowLimit.audiomaxxerBlockedReason, .preampOutOfRange)
            XCTAssertEqual(belowLimit.preampDisplayText, tooLow.1)
            XCTAssertFalse(ExternalEQCard.canCopyAudiomaxxer(payload: belowLimit, canExport: true))
        }

        let maxBoostPayload = try XCTUnwrap(AcousticSummary.parametricEQPayload(
            gains: Array(repeating: 6.0, count: 10),
            referenceSampleRate: 48_000
        ))
        XCTAssertEqual(maxBoostPayload.filterCount, 10)
        XCTAssertEqual(maxBoostPayload.preampDB, -11.1, accuracy: 0.15)
        let maxBoostAmx = try XCTUnwrap(maxBoostPayload.audiomaxxerExport)
        XCTAssertEqual(maxBoostAmx.filterCount, 10)
        XCTAssertEqual(maxBoostAmx.globalGainDisplayText, maxBoostPayload.preampDisplayText)
        XCTAssertFalse(maxBoostAmx.filterOnlyText.contains("Preamp:"))

        // 4. 正前级、非有限、不支持频率、重复频率、错误 Q、越界/零增益、CRLF 及不完整载荷均必须禁用专属复制
        let crlfValidForImport = "Preamp: -2.0 dB\r\nFilter 1: ON PK Fc 500 Hz Gain 1.0 dB Q 1.41"
        XCTAssertNoThrow(try ParametricEQImport.parse(text: crlfValidForImport), "外部文件解析仍应兼容 CRLF")

        let invalidPayloads: [AcousticSummary.ParametricEQPayload] = [
            // 正前级不得被当作 0 dB 放行
            .init(text: "Preamp: 0.0 dB\nFilter 1: ON PK Fc 500 Hz Gain 1.0 dB Q 1.41", preampDB: 0.1, filterCount: 1),
            .init(text: "Preamp: 0.0 dB\nFilter 1: ON PK Fc 500 Hz Gain 1.0 dB Q 1.41", preampDB: 2.5, filterCount: 1),
            .init(text: "Preamp: +1.5 dB\nFilter 1: ON PK Fc 500 Hz Gain 1.0 dB Q 1.41", preampDB: 1.5, filterCount: 1),
            // 非有限前级
            .init(text: "Preamp: 0.0 dB\nFilter 1: ON PK Fc 500 Hz Gain 1.0 dB Q 1.41", preampDB: .nan, filterCount: 1),
            .init(text: "Preamp: 0.0 dB\nFilter 1: ON PK Fc 500 Hz Gain 1.0 dB Q 1.41", preampDB: -.infinity, filterCount: 1),
            .init(text: "Preamp: 0.0 dB\nFilter 1: ON PK Fc 500 Hz Gain 1.0 dB Q 1.41", preampDB: .infinity, filterCount: 1),
            // 复用 ParametricEQImport.parse 严格拦截不支持频率、重复频率、错误 Q、越界 gain、零增益行与错误类型
            .init(text: "Preamp: -2.0 dB\nFilter 1: ON PK Fc 400 Hz Gain 1.0 dB Q 1.41", preampDB: -2.0, filterCount: 1),
            .init(text: "Preamp: -2.0 dB\nFilter 1: ON PK Fc 500 Hz Gain 1.0 dB Q 1.41\nFilter 2: ON PK Fc 500 Hz Gain -1.0 dB Q 1.41", preampDB: -2.0, filterCount: 2),
            .init(text: "Preamp: -2.0 dB\nFilter 1: ON PK Fc 500 Hz Gain 1.0 dB Q 1.50", preampDB: -2.0, filterCount: 1),
            .init(text: "Preamp: -2.0 dB\nFilter 1: ON PK Fc 500 Hz Gain 6.1 dB Q 1.41", preampDB: -2.0, filterCount: 1),
            .init(text: "Preamp: -2.0 dB\nFilter 1: ON PK Fc 500 Hz Gain -6.5 dB Q 1.41", preampDB: -2.0, filterCount: 1),
            .init(text: "Preamp: -2.0 dB\nFilter 1: ON PK Fc 500 Hz Gain 1.25 dB Q 1.41", preampDB: -2.0, filterCount: 1),
            .init(text: "Preamp: -2.0 dB\nFilter 1: ON PK Fc 500 Hz Gain 0.0 dB Q 1.41\nFilter 2: ON PK Fc 1000 Hz Gain -2.0 dB Q 1.41", preampDB: -2.0, filterCount: 2),
            .init(text: "Preamp: -2.0 dB\nFilter 1: OFF PK Fc 500 Hz Gain 1.0 dB Q 1.41", preampDB: -2.0, filterCount: 1),
            // 缺项、不一致、非规范 LF 与坏输入
            .init(text: "", preampDB: -2.0, filterCount: 1),
            .init(text: "Preamp: -2.0 dB", preampDB: -2.0, filterCount: 1),
            .init(text: "Filter 1: ON PK Fc 500 Hz Gain 1.0 dB Q 1.41", preampDB: -2.0, filterCount: 1),
            .init(text: "Preamp: -1.0 dB\nFilter 1: ON PK Fc 500 Hz Gain 1.0 dB Q 1.41", preampDB: -2.0, filterCount: 1),
            .init(text: "Preamp: -2.0 dB\nFilter 1: ON PK Fc 500 Hz Gain 1.0 dB Q 1.41", preampDB: -2.0, filterCount: 2),
            .init(text: "Preamp: -2.0 dB\nFilter 2: ON PK Fc 500 Hz Gain 1.0 dB Q 1.41", preampDB: -2.0, filterCount: 1),
            .init(text: crlfValidForImport, preampDB: -2.0, filterCount: 1),
            .init(text: "\u{FEFF}Preamp: -2.0 dB\nFilter 1: ON PK Fc 500 Hz Gain 1.0 dB Q 1.41", preampDB: -2.0, filterCount: 1),
            .init(text: "Preamp: -2.0 dB\nFilter 1: ON PK Fc 500 Hz Gain nan dB Q 1.41", preampDB: -2.0, filterCount: 1),
        ]
        for bad in invalidPayloads {
            XCTAssertNil(bad.audiomaxxerExport)
            XCTAssertEqual(bad.audiomaxxerBlockedReason, .invalidPayload)
            XCTAssertFalse(ExternalEQCard.canCopyAudiomaxxer(payload: bad, canExport: true))
        }
        // 正前级同时触发 isWithinAudiomaxxerGainRange == false
        XCTAssertFalse(invalidPayloads[0].isWithinAudiomaxxerGainRange)
        XCTAssertFalse(invalidPayloads[1].isWithinAudiomaxxerGainRange)
    }
}

final class AutoTuneRecomputeAndRetestStateTests: XCTestCase {
    private let allTrusted = [Bool](repeating: false, count: 10)

    private func makeTake(offsets: [Double], volume: Float = 0.35, rate: Int = 48_000) -> SpeakerTake {
        let baseTarget = TargetProfile.default.targetDB(for: SpeakerProbe.bands)
        let measured = SpeakerProbe.bands.indices.map { baseTarget[$0] + offsets[$0] - 30.0 }
        let report = SpeakerProbe.makeReport(measured: measured, poor: allTrusted, sampleRate: Double(rate))
        return SpeakerTake(report: report, systemVolume: volume, rate: rate)
    }

    @MainActor
    func testRecomputeMeasuredPlanWithoutMeasurementPreservesManualGainsAndRefusesFakeAutoTune() {
        let speaker = LocalPlayer.Output(id: "speaker", name: "Speaker", isBluetooth: false)
        let player = LocalPlayer(outputProvider: { speaker })

        XCTAssertFalse(player.hasMeasuredAutoTuneData)
        XCTAssertFalse(player.willAutoTuneReplaceManualEdits)
        XCTAssertFalse(player.canStartVerification)

        player.setBand(2, -2.5)
        let outcome = player.recomputeMeasuredPlan()
        XCTAssertEqual(outcome, .noMeasurement)
        XCTAssertEqual(player.gains[2], -2.5, accuracy: 0.01)
        XCTAssertNil(player.report)
        XCTAssertNil(player.spatial)
        XCTAssertTrue(player.message.contains("主听位测量"))
    }

    @MainActor
    func testRecomputeMeasuredPlanUnchangedPreservesVerificationAndChangesRefitAndSyncFullMode() throws {
        let bt = LocalPlayer.Output(id: "bt-1", name: "Reference BT", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })

        let main = makeTake(offsets: [0, 0, 5.5, -1.5, 0, 0, 0, -2.5, 0, 0])
        let left = makeTake(offsets: [0, 0, 5.0, -1.0, 0, 0, 0, -2.0, 0, 0])
        let verified = makeTake(offsets: [0, 0, 1.2, -0.5, 0, 0, 0, -0.6, 0, 0])

        player.apply(main, outputID: bt.id, role: .main)
        player.apply(left, outputID: bt.id, role: .extraPoint)
        player.apply(verified, outputID: bt.id, role: .verify)

        let expectedCombined = try XCTUnwrap(SpeakerProbe.combine(takes: player.takes, profile: player.targetProfile))
        XCTAssertTrue(player.hasMeasuredAutoTuneData)
        XCTAssertFalse(player.willAutoTuneReplaceManualEdits)
        XCTAssertNotNil(player.verification)
        XCTAssertEqual(player.spatial, expectedCombined)
        XCTAssertEqual(player.gains, expectedCombined.report.gains)

        // 结果完全一致时返回 .unchanged，且保留有效复测记录
        let unchangedOutcome = player.recomputeMeasuredPlan()
        XCTAssertEqual(unchangedOutcome, .unchanged)
        XCTAssertNotNil(player.verification, "方案未变化时必须保留有效复测记录")
        XCTAssertEqual(player.gains, expectedCombined.report.gains)
        XCTAssertEqual(player.auditionMode, .full)
        XCTAssertTrue(player.message.contains("已是最新测量方案"))

        // 切至仅低频模式后：enabled 仍为 true，但复测资格必须为 false；重算应同步回 .full 并清除失效复测
        player.setAuditionMode(.bassOnly)
        XCTAssertTrue(player.enabled)
        XCTAssertFalse(player.canStartVerification, "仅低频模式不可执行完整带 EQ 复测")
        XCTAssertFalse(player.willAutoTuneReplaceManualEdits)
        XCTAssertFalse(player.isPlaying)

        let modeSyncOutcome = player.recomputeMeasuredPlan()
        XCTAssertEqual(modeSyncOutcome, .updated)
        XCTAssertEqual(player.auditionMode, .full)
        XCTAssertEqual(player.spatial, expectedCombined)
        XCTAssertEqual(player.gains, expectedCombined.report.gains)
        XCTAssertNil(player.verification, "有实质变化时应清除已失效的复测结论")
        XCTAssertTrue(player.canStartVerification)

        // 手动改动增益后触发 willAutoTuneReplaceManualEdits，重算后恢复拟合方案并清空失效复测
        player.apply(verified, outputID: bt.id, role: .verify)
        XCTAssertNotNil(player.verification)
        player.setBand(2, 3.0)
        XCTAssertTrue(player.willAutoTuneReplaceManualEdits)
        XCTAssertNil(player.verification)

        let refitOutcome = player.recomputeMeasuredPlan()
        XCTAssertEqual(refitOutcome, .updated)
        XCTAssertEqual(player.gains, expectedCombined.report.gains)
        XCTAssertEqual(player.auditionMode, .full)
        XCTAssertFalse(player.willAutoTuneReplaceManualEdits)

        // 盲听会话期间锁定复测资格；退出后恢复且保持 .restoreSuggestion() 行为不变
        player.startBlindTest(compareMode: .full, roundOrders: [true, false, true])
        XCTAssertFalse(player.canStartVerification)
        player.cancelBlindTest()
        XCTAssertTrue(player.canStartVerification)

        player.setBand(3, -3.5)
        player.setAuditionMode(.original)
        XCTAssertFalse(player.canStartVerification)
        player.restoreSuggestion()
        XCTAssertEqual(player.gains, expectedCombined.report.gains)
        XCTAssertEqual(player.auditionMode, .full)
        XCTAssertTrue(player.canStartVerification)
    }
}

final class SnapshotExportAndVerificationGuidanceTests: XCTestCase {
    private let allTrusted = [Bool](repeating: false, count: 10)

    private func makeTake(offsets: [Double],
                          poor: [Bool]? = nil,
                          volume: Float = 0.35,
                          rate: Int = 48_000) -> SpeakerTake {
        let target = TargetProfile.default.targetDB(for: SpeakerProbe.bands)
        let measured = SpeakerProbe.bands.indices.map { target[$0] + offsets[$0] - 30.0 }
        let report = SpeakerProbe.makeReport(
            measured: measured,
            poor: poor ?? allTrusted,
            sampleRate: Double(rate)
        )
        return SpeakerTake(report: report, systemVolume: volume, rate: rate)
    }

    private func parseJSONObject(_ text: String,
                                 file: StaticString = #filePath,
                                 line: UInt = #line) throws -> [String: Any] {
        let data = try XCTUnwrap(text.data(using: .utf8), file: file, line: line)
        let obj = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(obj as? [String: Any], file: file, line: line)
    }

    func testSnapshotJSONWithoutVerificationOmitsVerifiedFieldsAndPreservesPrivacy() throws {
        let poorBefore = [true, false, false, false, false, false, false, false, false, false]
        let take = makeTake(offsets: [0, -2.0, 4.5, 1.5, 0, 0, 0, -1.5, -2.5, -4.0], poor: poorBefore)
        let predicted = EQPlan(gains: take.report.gains, sampleRate: 48_000).predictedRelativeDB(from: take.report)

        let json = try XCTUnwrap(AcousticSummary.exportSnapshotJSON(
            report: take.report,
            gains: take.report.gains,
            preampDB: -1.4,
            profile: .default,
            pointCount: 2,
            predictedDB: predicted,
            verification: nil
        ))
        let dict = try parseJSONObject(json)

        XCTAssertEqual(dict["format"] as? String, "AutoEQ.mobile.snapshot.1")
        XCTAssertEqual(dict["pointCount"] as? Int, 2)
        XCTAssertEqual((dict["bandsHz"] as? [Double])?.count, 10)
        XCTAssertEqual(dict["trusted"] as? [Bool], take.report.trusted)
        XCTAssertNotNil(dict["predictedDB"] as? [Double])
        XCTAssertNil(dict["mainDB"], "无复测时必须省略 mainDB")
        XCTAssertNil(dict["mainTrusted"], "无复测时必须省略 mainTrusted")
        XCTAssertNil(dict["verifiedDB"], "无复测时必须省略 verifiedDB")
        XCTAssertNil(dict["verifiedTrusted"], "无复测时必须省略 verifiedTrusted")
        XCTAssertFalse(json.contains("\"mainDB\""))
        XCTAssertFalse(json.contains("\"mainTrusted\""))
        XCTAssertFalse(json.contains("\"verifiedDB\""))
        XCTAssertFalse(json.contains("\"verifiedTrusted\""))

        let forbiddenTokens = [
            "speakerName", "deviceName", "deviceID", "uuid", "token", "secret",
            "privateKey", "samples", "rawAudio", "pcm", "iPhone", "书房音箱"
        ]
        for token in forbiddenTokens {
            XCTAssertFalse(json.contains(token), "匿名快照不得包含敏感或录音字段：\(token)")
        }
    }

    func testSnapshotJSONWithVerificationExportsTenBoolVerifiedTrustedUnderDifferingMasks() throws {
        // 初测跳过 31 Hz；复测跳过 8 kHz 与 16 kHz，共同可信 7 段（63 Hz–4 kHz）
        let poorBefore = [true, false, false, false, false, false, false, false, false, false]
        let poorAfter = [false, false, false, false, false, false, false, false, true, true]
        let before = makeTake(offsets: [0, -1.5, 4.5, 1.5, 0, 0, 0, -2.0, -1.5, -3.0], poor: poorBefore)
        let after = makeTake(offsets: [0, -0.5, 0.8, 0.3, 0, 0, 0, -0.5, -1.0, -2.5], poor: poorAfter)
        let verification = try XCTUnwrap(Verification(reference: before, measured: after))
        XCTAssertEqual(verification.included.count, 7)

        let json = try XCTUnwrap(AcousticSummary.exportSnapshotJSON(
            report: before.report,
            gains: before.report.gains,
            preampDB: -1.2,
            profile: .default,
            pointCount: 1,
            predictedDB: nil,
            verification: verification
        ))
        let dict = try parseJSONObject(json)

        XCTAssertEqual(dict["format"] as? String, "AutoEQ.mobile.snapshot.1")
        XCTAssertEqual(dict["trusted"] as? [Bool], before.report.trusted)
        let verifiedDB = try XCTUnwrap(dict["verifiedDB"] as? [Double])
        let verifiedTrusted = try XCTUnwrap(dict["verifiedTrusted"] as? [Bool])
        XCTAssertEqual(verifiedDB.count, 10)
        XCTAssertEqual(verifiedTrusted.count, 10)
        XCTAssertEqual(verifiedTrusted, after.report.trusted, "verifiedTrusted 必须来自复测报告的可信掩码")
        XCTAssertNotEqual(verifiedTrusted, before.report.trusted)
        XCTAssertNil(dict["mainDB"], "单点（pointCount == 1）时必须省略 mainDB")
        XCTAssertNil(dict["mainTrusted"], "单点（pointCount == 1）时必须省略 mainTrusted")

        XCTAssertEqual(MeasurementSnapshotDocument.readableContentTypes, [.json])
        XCTAssertEqual(MeasurementSnapshotDocument.writableContentTypes, [.json])
        XCTAssertEqual(MeasurementSnapshotFeedback.defaultFilename, "AutoEQ-Mobile.json")
    }

    func testSnapshotExportFreezingAndChineseFeedbackBranches() throws {
        let before = makeTake(offsets: [0, -1.0, 4.0, 1.0, 0, 0, 0, -1.5, -1.0, -2.0])
        let after = makeTake(offsets: [0, -0.4, 0.8, 0.3, 0, 0, 0, -0.4, -0.3, -1.0])
        let verification = try XCTUnwrap(Verification(reference: before, measured: after))

        let frozenWithoutVer = try XCTUnwrap(MeasurementSnapshotExport.make(
            report: before.report,
            gains: before.report.gains,
            preampDB: -1.0,
            verification: nil
        ))
        let frozenWithVer = try XCTUnwrap(MeasurementSnapshotExport.make(
            report: before.report,
            gains: before.report.gains,
            preampDB: -1.0,
            verification: verification
        ))
        XCTAssertFalse(frozenWithoutVer.includesVerification)
        XCTAssertTrue(frozenWithVer.includesVerification)
        XCTAssertEqual(frozenWithoutVer.document.text, frozenWithoutVer.jsonText)
        XCTAssertEqual(frozenWithVer.document.text, frozenWithVer.jsonText)
        XCTAssertFalse(frozenWithoutVer.jsonText.contains("verifiedTrusted"))
        XCTAssertTrue(frozenWithVer.jsonText.contains("verifiedTrusted"))

        let url = URL(fileURLWithPath: "/tmp/AutoEQ-Mobile.json")
        let savedWithVer = MeasurementSnapshotFeedback.from(result: .success(url), snapshot: frozenWithVer)
        XCTAssertEqual(savedWithVer, .saved(fileName: "AutoEQ-Mobile.json", includesVerification: true))
        XCTAssertTrue(savedWithVer.text.contains("AutoEQ-Mobile.json"))
        XCTAssertTrue(savedWithVer.text.contains("复测"))
        XCTAssertTrue(savedWithVer.text.contains("电脑端对比"))
        XCTAssertTrue(savedWithVer.text.contains("十段相对响应"))
        XCTAssertTrue(savedWithVer.text.contains("不是可恢复的工程"))

        let savedNoVer = MeasurementSnapshotFeedback.from(result: .success(url), snapshot: frozenWithoutVer)
        XCTAssertEqual(savedNoVer, .saved(fileName: "AutoEQ-Mobile.json", includesVerification: false))
        XCTAssertFalse(savedNoVer.text.contains("复测"))
        XCTAssertTrue(savedNoVer.text.contains("不是可恢复的工程"))

        let missingSnapshot = MeasurementSnapshotFeedback.from(result: .success(url), snapshot: nil)
        XCTAssertTrue(missingSnapshot.text.contains("失败"))

        let userCancelled = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
        XCTAssertEqual(MeasurementSnapshotFeedback.from(result: .failure(userCancelled), snapshot: frozenWithVer), .cancelled)
        XCTAssertTrue(MeasurementSnapshotFeedback.cancelled.text.contains("取消"))

        let diskFull = NSError(domain: "SnapshotTests", code: 28, userInfo: [NSLocalizedDescriptionKey: "磁盘空间不足"])
        let failed = MeasurementSnapshotFeedback.from(result: .failure(diskFull), snapshot: frozenWithVer)
        XCTAssertEqual(failed, .failed("磁盘空间不足"))
        XCTAssertTrue(failed.text.contains("保存快照失败"))
        XCTAssertTrue(failed.text.contains("磁盘空间不足"))
    }

    func testVerificationGuidanceOutcomesMasksAndMultiPointScope() throws {
        // 无复测时 verificationGuidance 必须为 nil
        let baseBefore = makeTake(offsets: [0, 2.0, 2.0, 2.0, 0, 0, 0, 2.0, 2.0, 2.0])
        let noVerSummary = AcousticSummary(report: baseBefore.report, verification: nil)
        XCTAssertNil(noVerSummary.verificationGuidance)

        // 1) MAE 与 RMS 均明显改善（>= 0.3 dB）：建议等响 A/B，不断言更好听
        let improvedAfter = makeTake(offsets: [0, 0.5, 0.5, 0.5, 0, 0, 0, 0.5, 0.5, 0.5])
        let improvedVer = try XCTUnwrap(Verification(reference: baseBefore, measured: improvedAfter))
        let improved = AcousticSummary.verificationGuidance(for: improvedVer, pointCount: 1)
        XCTAssertEqual(improved.status, .improved)
        XCTAssertTrue(improved.badgeText.contains("降低"))
        XCTAssertTrue(improved.nextStep.contains("等响 A/B"))
        XCTAssertFalse(improved.nextStep.contains("更好听"))
        XCTAssertFalse(improved.scopeNote.contains("更好听"))

        // 2) 小差异（MAE/RMS 变化 < 0.3 dB）：不得误判为明显改善
        let tinyAfter = makeTake(offsets: [0, 1.8, 1.8, 1.8, 0, 0, 0, 1.8, 1.8, 1.8])
        let tinyVer = try XCTUnwrap(Verification(reference: baseBefore, measured: tinyAfter))
        let unchanged = AcousticSummary.verificationGuidance(for: tinyVer, pointCount: 1)
        XCTAssertEqual(unchanged.status, .unchanged)
        XCTAssertTrue(unchanged.nextStep.contains("主听位"))
        XCTAssertTrue(unchanged.nextStep.contains("音量"))
        XCTAssertTrue(unchanged.nextStep.contains("勿盲目叠加"))

        // 3) 指标分歧：MAE 下降（1.20 -> 0.70 dB），但 RMS 上升（1.55 -> 1.90 dB）
        let divergentAfter = makeTake(offsets: [0, 0.2, 6.0, 0.2, 0, 0, 0, 0.2, 0.2, 0.2])
        let divergentVer = try XCTUnwrap(Verification(reference: baseBefore, measured: divergentAfter))
        XCTAssertGreaterThan(divergentVer.beforeDB - divergentVer.afterDB, 0.3)
        XCTAssertLessThan(divergentVer.beforeRMS - divergentVer.afterRMS, -0.2)
        let divergent = AcousticSummary.verificationGuidance(for: divergentVer, pointCount: 1)
        XCTAssertEqual(divergent.status, .divergent)
        XCTAssertTrue(divergent.badgeText.contains("分歧"))
        XCTAssertTrue(divergent.nextStep.contains("主听位"))
        XCTAssertTrue(divergent.nextStep.contains("音量"))
        XCTAssertTrue(divergent.nextStep.contains("勿盲目叠加"))

        // 4) 变差：MAE 与 RMS 均增大
        let worsenedAfter = makeTake(offsets: [0, 3.2, 3.2, 3.2, 0, 0, 0, 3.2, 3.2, 3.2])
        let worsenedVer = try XCTUnwrap(Verification(reference: baseBefore, measured: worsenedAfter))
        let worsened = AcousticSummary.verificationGuidance(for: worsenedVer, pointCount: 1)
        XCTAssertEqual(worsened.status, .worsened)
        XCTAssertTrue(worsened.badgeText.contains("增大"))
        XCTAssertTrue(worsened.nextStep.contains("主听位"))
        XCTAssertTrue(worsened.nextStep.contains("音量"))
        XCTAssertTrue(worsened.nextStep.contains("勿盲目叠加"))

        // 5) 多点方案 + 主听位复测 + 不同可信掩码：仅说主听位、不推及全区
        let poorA = [true, false, false, false, false, false, false, false, false, false]
        let poorB = [false, false, false, false, false, false, false, false, true, true]
        let refMasked = makeTake(offsets: [0, 2.0, 3.0, 2.0, 0, 0, 0, 2.0, 2.0, 2.0], poor: poorA)
        let measMasked = makeTake(offsets: [0, 0.6, 0.8, 0.6, 0, 0, 0, 0.6, 0.6, 0.6], poor: poorB)
        let maskedVer = try XCTUnwrap(Verification(reference: refMasked, measured: measMasked))
        let multiPoint = AcousticSummary.verificationGuidance(for: maskedVer, pointCount: 3)
        XCTAssertEqual(multiPoint.commonBandCount, 7)
        XCTAssertEqual(multiPoint.totalBandCount, 10)
        XCTAssertEqual(multiPoint.pointCount, 3)
        XCTAssertTrue(multiPoint.trustMasksDiffer)
        XCTAssertTrue(multiPoint.scopeNote.contains("3 点"))
        XCTAssertTrue(multiPoint.scopeNote.contains("主听位"))
        XCTAssertTrue(multiPoint.scopeNote.contains("7/10"))
        XCTAssertTrue(multiPoint.scopeNote.contains("不推及 3 点全区"))

        let spatial = try XCTUnwrap(SpeakerProbe.combine(takes: [refMasked, refMasked, refMasked]))
        let summaryWithSpatial = AcousticSummary(report: refMasked.report,
                                                 verification: maskedVer,
                                                 spatial: spatial)
        XCTAssertEqual(summaryWithSpatial.verificationGuidance, multiPoint)
    }

    @MainActor
    func testMultiPointLocalPlayerVerifyUsesOriginalMainReferenceCurrentTargetAndRetainsBothInSnapshot() throws {
        let bt = LocalPlayer.Output(id: "bt-mp", name: "MultiPoint BT", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })

        // 主听位 31 Hz 不可信，125 Hz +6 dB 峰、250 Hz -5 dB 谷、4 kHz +3 dB
        let poorMain = [true, false, false, false, false, false, false, false, false, false]
        let main = makeTake(offsets: [0, -1.0, 6.0, -5.0, 0, 0, 0, 3.0, -2.0, -4.0], poor: poorMain)
        // 左右两测点全段可信且与主听位存在明显差异 -> 区域平均 31 Hz 变为可信且 125/250/4k 明显不同
        let left = makeTake(offsets: [-1.0, -1.0, 2.0, 1.5, 0, 0, 0, -1.0, -1.0, -2.0], poor: allTrusted)
        let right = makeTake(offsets: [-1.2, -1.0, 2.5, 2.0, 0, 0, 0, -0.5, -1.0, -2.0], poor: allTrusted)

        player.apply(main, outputID: bt.id, role: .main)
        player.apply(left, outputID: bt.id, role: .extraPoint)
        player.apply(right, outputID: bt.id, role: .extraPoint)

        // 切换目标曲线以验证复测必须沿用当前目标曲线，而非初测时的旧默认目标
        let warm = TargetProfile(slope: .warm, bassShelf: .mild, strength: .standard)
        player.updateTargetProfile(warm)

        // 主听位复测：31 Hz 可信、8 kHz 与 16 kHz 不可信
        let poorVerify = [false, false, false, false, false, false, false, false, true, true]
        let verified = makeTake(offsets: [0, -0.5, 1.5, -2.0, 0, 0, 0, 0.8, -1.5, -3.5], poor: poorVerify)
        player.apply(verified, outputID: bt.id, role: .verify)

        let spatial = try XCTUnwrap(player.spatial)
        let ver = try XCTUnwrap(player.verification)
        XCTAssertEqual(spatial.pointCount, 3)

        // 复测基准必须是原始主听位（takes.first），而非三点区域平均
        XCTAssertEqual(ver.reference, main)
        XCTAssertEqual(ver.reference.report.relativeDB, main.report.relativeDB)
        XCTAssertNotEqual(ver.reference.report.relativeDB, spatial.report.relativeDB)
        XCTAssertEqual(ver.reference.report.trusted, main.report.trusted)
        XCTAssertTrue(spatial.report.trusted[0], "三点平均因左右可信使 31 Hz 为 true")
        XCTAssertFalse(main.report.trusted[0], "原始主听位 31 Hz 不可信")
        // 共同可信频段必须取主听位与复测的交集（不含 31 Hz，也不含 8k/16k）
        XCTAssertEqual(ver.included, [1, 2, 3, 4, 5, 6, 7])
        // 目标曲线必须为当前生效的 warm 目标
        XCTAssertEqual(ver.targetDB, spatial.report.targetDB)
        XCTAssertEqual(ver.targetDB, warm.targetDB(for: SpeakerProbe.bands))
        XCTAssertNotEqual(ver.targetDB, main.report.targetDB)

        // AcousticSummary 分段 RMS：复测前/后严格取自 verification.reference / measured 共同可信段，不把区域平均当作复测前
        let summary = AcousticSummary(report: spatial.report,
                                      verification: ver,
                                      predictedDB: player.predictedRelativeDB,
                                      spatial: spatial)
        let allMetric = try XCTUnwrap(summary.bandMetrics.first { $0.id == "all" })
        XCTAssertEqual(try XCTUnwrap(allMetric.verifiedBeforeRMS), ver.beforeRMS, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(allMetric.verifiedRMS), ver.afterRMS, accuracy: 1e-9)
        XCTAssertNotEqual(try XCTUnwrap(allMetric.originalRMS), ver.beforeRMS)

        // 文字报告区分区域平均与主听位复测
        let reportText = AcousticSummary.exportText(gains: player.gains,
                                                    preampDB: player.preampDB,
                                                    speakerName: bt.name,
                                                    report: spatial.report,
                                                    verification: ver,
                                                    predictedDB: player.predictedRelativeDB,
                                                    spatial: spatial,
                                                    profile: warm)
        XCTAssertTrue(reportText.contains("3 点区域平均"))
        XCTAssertTrue(reportText.contains("主听位复测"))
        XCTAssertTrue(reportText.contains("不推及 3 点全区"))

        // 多点 + 复测快照同时保留区域平均（relativeDB/trusted）、主听位基准（mainDB/mainTrusted）与复测（verifiedDB/verifiedTrusted）
        let json = try XCTUnwrap(AcousticSummary.exportSnapshotJSON(
            report: spatial.report,
            gains: player.gains,
            preampDB: player.preampDB,
            profile: warm,
            pointCount: spatial.pointCount,
            predictedDB: player.predictedRelativeDB,
            verification: ver
        ))
        let dict = try parseJSONObject(json)
        XCTAssertEqual(dict["format"] as? String, "AutoEQ.mobile.snapshot.1")
        XCTAssertEqual(dict["pointCount"] as? Int, 3)
        XCTAssertEqual(dict["trusted"] as? [Bool], spatial.report.trusted)
        XCTAssertEqual(dict["mainTrusted"] as? [Bool], main.report.trusted)
        XCTAssertEqual(dict["verifiedTrusted"] as? [Bool], verified.report.trusted)
        let areaDB = try XCTUnwrap(dict["relativeDB"] as? [Double])
        let mainDB = try XCTUnwrap(dict["mainDB"] as? [Double])
        let verifiedDB = try XCTUnwrap(dict["verifiedDB"] as? [Double])
        XCTAssertEqual(areaDB.count, 10)
        XCTAssertEqual(mainDB.count, 10)
        XCTAssertEqual(verifiedDB.count, 10)
        XCTAssertNotEqual(areaDB, mainDB)
        for i in 0..<10 {
            XCTAssertEqual(mainDB[i], (main.report.relativeDB[i] * 100).rounded() / 100, accuracy: 1e-6)
            XCTAssertEqual(verifiedDB[i], (verified.report.relativeDB[i] * 100).rounded() / 100, accuracy: 1e-6)
        }
        XCTAssertFalse(json.contains(bt.name))

        // 不可信缺口分段检查：折线不得跨过不可信频段连接
        XCTAssertEqual(MeasurementCard.contiguousSegments(for: [0, 1, 3, 4, 5, 8]), [[0, 1], [3, 4, 5], [8]])
        XCTAssertEqual(MeasurementCard.contiguousSegments(for: []), [])
    }

    @MainActor
    func testSyntheticExportFixturesEmitBase64ForCrossPlatformVerification() throws {
        // 仅使用测试内合成匿名数据，绝无真实设备或测量信息
        let bt = LocalPlayer.Output(id: "synthetic-fixture", name: "Synthetic Speaker", isBluetooth: true)
        let player = LocalPlayer(outputProvider: { bt })

        let poorMain = [true, false, false, false, false, false, false, false, false, false]
        let main = makeTake(offsets: [0, -1.2, 5.4, -3.6, 0, 0, 0, 2.4, -2.2, -3.5], poor: poorMain)
        let left = makeTake(offsets: [-1.0, -1.0, 3.2, 1.2, 0, 0, 0, 1.4, -1.8, -2.5], poor: allTrusted)
        let right = makeTake(offsets: [-0.8, -0.9, 3.8, 1.5, 0, 0, 0, 1.6, -1.6, -2.4], poor: allTrusted)
        player.apply(main, outputID: bt.id, role: .main)
        player.apply(left, outputID: bt.id, role: .extraPoint)
        player.apply(right, outputID: bt.id, role: .extraPoint)

        let poorVerify = [false, false, false, false, false, false, false, false, true, true]
        let verified = makeTake(offsets: [0, -0.4, 1.1, -1.2, 0, 0, 0, 0.5, -1.4, -3.0], poor: poorVerify)
        player.apply(verified, outputID: bt.id, role: .verify)

        let spatial = try XCTUnwrap(player.spatial)
        let ver = try XCTUnwrap(player.verification)

        let snapshotJSON = try XCTUnwrap(AcousticSummary.exportSnapshotJSON(
            report: spatial.report,
            gains: player.gains,
            preampDB: player.preampDB,
            profile: player.targetProfile,
            pointCount: spatial.pointCount,
            predictedDB: player.predictedRelativeDB,
            verification: ver
        ))
        let peqText = try XCTUnwrap(AcousticSummary.exportParametricEQ(
            gains: player.gains,
            referenceSampleRate: Double(main.rate)
        ))

        let jsonBase64 = Data(snapshotJSON.utf8).base64EncodedString()
        let peqBase64 = Data(peqText.utf8).base64EncodedString()
        XCTAssertFalse(jsonBase64.isEmpty)
        XCTAssertFalse(peqBase64.isEmpty)
        XCTAssertFalse(jsonBase64.contains("\n"))
        XCTAssertFalse(peqBase64.contains("\n"))
        XCTAssertEqual(String(data: try XCTUnwrap(Data(base64Encoded: jsonBase64)), encoding: .utf8), snapshotJSON)
        XCTAssertEqual(String(data: try XCTUnwrap(Data(base64Encoded: peqBase64)), encoding: .utf8), peqText)

        print("AUTOEQ_FIXTURE_JSON=\(jsonBase64)")
        print("AUTOEQ_FIXTURE_PEQ=\(peqBase64)")
    }
}

final class MainSeatRepeatabilityTests: XCTestCase {
    private let allTrusted = [Bool](repeating: false, count: 10)

    private func makeTake(offsets: [Double],
                          poor: [Bool]? = nil,
                          volume: Float = 0.35,
                          rate: Int = 48_000,
                          profile: TargetProfile = .default) -> SpeakerTake {
        let target = profile.targetDB(for: SpeakerProbe.bands)
        let measured = SpeakerProbe.bands.indices.map { target[$0] + offsets[$0] - 30.0 }
        let report = SpeakerProbe.makeReport(
            measured: measured,
            poor: poor ?? allTrusted,
            profile: profile,
            sampleRate: Double(rate)
        )
        return SpeakerTake(report: report, systemVolume: volume, rate: rate)
    }

    func testRepeatabilityIdenticalSlightBoundaryImprovedAndWorsenedSemantics() throws {
        // 基准主听位：6 个非中频段各偏离目标 +2.0 dB（beforeRMS = sqrt(0.6) * 2.0）
        let main = makeTake(offsets: [0, 2.0, 2.0, 2.0, 0, 0, 0, 2.0, 2.0, 2.0])

        // 1) 仅有两次原声（相同样本）：可见同位波动 0.00 dB，但无带 EQ 复测时不能给改善结论
        let twoTakeSame = try XCTUnwrap(SpeakerTake.Repeatability(reference: main, repeated: main))
        XCTAssertEqual(twoTakeSame.included, Array(0..<10))
        XCTAssertEqual(twoTakeSame.rmsDB, 0.0, accuracy: 1e-12)
        let summaryOnlyRaw = AcousticSummary(report: main.report, verification: nil, repeatability: twoTakeSame)
        XCTAssertNil(summaryOnlyRaw.verificationGuidance, "没有带 EQ 复测时不得输出改善结论")
        let repSummary = try XCTUnwrap(summaryOnlyRaw.repeatabilitySummary)
        XCTAssertEqual(repSummary.commonBandCount, 10)
        XCTAssertEqual(repSummary.repeatRMSDB, 0.0, accuracy: 1e-12)
        XCTAssertTrue(repSummary.nextStep.contains("尚未执行带 EQ 复测"))
        let rawExport = AcousticSummary.exportText(
            gains: main.report.gains, preampDB: -1.0, speakerName: "Test BT",
            report: main.report, verification: nil, repeatability: twoTakeSame
        )
        XCTAssertTrue(rawExport.contains("主听位原声重复波动：RMS 0.00 dB"))
        XCTAssertTrue(rawExport.contains("尚未执行带 EQ 复测"))
        XCTAssertFalse(rawExport.contains("偏差降低"))
        XCTAssertFalse(rawExport.contains("改善超出"))

        // 2) 相同原声 + 明显改善复测：改善严格超出 0.00 dB 原声波动
        let clearAfter = makeTake(offsets: [0, 0.4, 0.4, 0.4, 0, 0, 0, 0.4, 0.4, 0.4])
        let legacyVer = try XCTUnwrap(Verification(reference: main, measured: clearAfter))
        let sameRepeatVer = try XCTUnwrap(Verification(reference: main, measured: clearAfter, repeated: main))
        XCTAssertNil(legacyVer.repeatability)
        // 原有 Verification 指标与残差建议必须保持不变
        XCTAssertEqual(sameRepeatVer.included, legacyVer.included)
        XCTAssertEqual(sameRepeatVer.beforeDB, legacyVer.beforeDB, accuracy: 1e-12)
        XCTAssertEqual(sameRepeatVer.afterDB, legacyVer.afterDB, accuracy: 1e-12)
        XCTAssertEqual(sameRepeatVer.beforeRMS, legacyVer.beforeRMS, accuracy: 1e-12)
        XCTAssertEqual(sameRepeatVer.afterRMS, legacyVer.afterRMS, accuracy: 1e-12)
        XCTAssertEqual(sameRepeatVer.residualRefinement(currentGains: main.report.gains, sampleRate: 48_000),
                       legacyVer.residualRefinement(currentGains: main.report.gains, sampleRate: 48_000))
        let sameComp = try XCTUnwrap(sameRepeatVer.repeatability)
        XCTAssertTrue(sameComp.hasSufficientBands)
        XCTAssertEqual(try XCTUnwrap(sameComp.repeatRMS), 0.0, accuracy: 1e-12)
        XCTAssertTrue(sameComp.exceedsRepeatRMS)
        let sameGuidance = AcousticSummary.verificationGuidance(for: sameRepeatVer)
        XCTAssertEqual(sameGuidance.status, .improved)
        XCTAssertEqual(sameGuidance.badgeText, "改善超出原声波动")

        // 3) 略变（改善存在但小于重复原声波动）：不得同时肯定改善
        let modestAfter = makeTake(offsets: [0, 1.4, 1.4, 1.4, 0, 0, 0, 1.4, 1.4, 1.4])
        let legacyModest = try XCTUnwrap(Verification(reference: main, measured: modestAfter))
        XCTAssertEqual(AcousticSummary.verificationGuidance(for: legacyModest).status, .improved,
                       "无重复时该样例原本满足改善门槛")
        let noisyRepeat = makeTake(offsets: [0, 2.7, 2.7, 2.7, 0, 0, 0, 2.7, 2.7, 2.7])
        let withinNoiseVer = try XCTUnwrap(Verification(reference: main, measured: modestAfter, repeated: noisyRepeat))
        let withinComp = try XCTUnwrap(withinNoiseVer.repeatability)
        XCTAssertTrue(withinComp.hasSufficientBands)
        XCTAssertLessThan(try XCTUnwrap(withinComp.improvementRMS), try XCTUnwrap(withinComp.repeatRMS))
        XCTAssertFalse(withinComp.exceedsRepeatRMS)
        let withinGuidance = AcousticSummary.verificationGuidance(for: withinNoiseVer)
        XCTAssertEqual(withinGuidance.status, .withinRepeatNoise)
        XCTAssertEqual(withinGuidance.badgeText, "变化在原声波动内")
        XCTAssertFalse(withinGuidance.badgeText.contains("降低"))
        XCTAssertFalse(withinGuidance.nextStep.contains("误差已降"))
        let withinExport = AcousticSummary.exportText(
            gains: main.report.gains, preampDB: -1.0, speakerName: "Test BT",
            report: main.report, verification: withinNoiseVer,
            repeatability: SpeakerTake.Repeatability(reference: main, repeated: noisyRepeat)
        )
        XCTAssertTrue(withinExport.contains("变化在原声波动内"))
        XCTAssertFalse(withinExport.contains("改善超出原声波动"))

        // 4) 相等边界：同交集改善幅度 == 重复原声 RMS（含浮点误差容忍），不得判定超出波动
        let boundaryRepeat = makeTake(offsets: [0, 2.6, 2.6, 2.6, 0, 0, 0, 2.6, 2.6, 2.6])
        let boundaryVer = try XCTUnwrap(Verification(reference: main, measured: modestAfter, repeated: boundaryRepeat))
        let boundaryComp = try XCTUnwrap(boundaryVer.repeatability)
        XCTAssertEqual(try XCTUnwrap(boundaryComp.improvementRMS),
                       try XCTUnwrap(boundaryComp.repeatRMS),
                       accuracy: 1e-12)
        XCTAssertFalse(boundaryComp.exceedsRepeatRMS, "相等边界必须视为未超出原声波动")
        let boundaryGuidance = AcousticSummary.verificationGuidance(for: boundaryVer)
        XCTAssertEqual(boundaryGuidance.status, .withinRepeatNoise)
        XCTAssertEqual(boundaryGuidance.badgeText, "变化在原声波动内")

        // 5) 明显改善（改善大幅超过轻微原声波动）：且不出现过度声称
        let slightRepeat = makeTake(offsets: [0, 2.2, 2.2, 2.2, 0, 0, 0, 2.2, 2.2, 2.2])
        let clearVer = try XCTUnwrap(Verification(reference: main, measured: clearAfter, repeated: slightRepeat))
        let clearComp = try XCTUnwrap(clearVer.repeatability)
        XCTAssertTrue(clearComp.exceedsRepeatRMS)
        let clearGuidance = AcousticSummary.verificationGuidance(for: clearVer)
        XCTAssertEqual(clearGuidance.status, .improved)
        XCTAssertEqual(clearGuidance.badgeText, "改善超出原声波动")
        let combinedGuidanceText = [clearGuidance.badgeText, clearGuidance.scopeNote,
                                    clearGuidance.nextStep, clearGuidance.repeatNote ?? ""].joined(separator: " ")
        for banned in ["统计显著", "耳听必好", "更好听", "测得绝对声压"] {
            XCTAssertFalse(combinedGuidanceText.contains(banned), "不得包含过度声称：\(banned)")
        }

        // 6) 恶化 + 有效重复原声：保持恶化判断，不误判改善
        let worsenedAfter = makeTake(offsets: [0, 3.4, 3.4, 3.4, 0, 0, 0, 3.4, 3.4, 3.4])
        let worsenedVer = try XCTUnwrap(Verification(reference: main, measured: worsenedAfter, repeated: slightRepeat))
        let worsenedComp = try XCTUnwrap(worsenedVer.repeatability)
        XCTAssertLessThan(try XCTUnwrap(worsenedComp.improvementRMS), 0)
        XCTAssertFalse(worsenedComp.exceedsRepeatRMS)
        let worsenedGuidance = AcousticSummary.verificationGuidance(for: worsenedVer)
        XCTAssertEqual(worsenedGuidance.status, .worsened)
        XCTAssertTrue(worsenedGuidance.badgeText.contains("增大"))
        XCTAssertNotNil(worsenedGuidance.repeatNote)
    }

    func testRepeatabilityDifferingMasksAndBadDataHandling() throws {
        // 1) 三者不同掩码且共同可信为 7 段（索引 1...7）：
        //    8 kHz（索引 8）在 main/verify 上有巨大改善，但在 repeat 中不可信，不应混入三者同交集对比
        let poorMain = [true, false, false, false, false, false, false, false, false, false]
        let poorVerify = [false, false, false, false, false, false, false, false, false, true]
        let poorRepeat = [false, false, false, false, false, false, false, false, true, false]
        let main = makeTake(offsets: [0, 1.5, 1.5, 1.5, 0, 0, 0, 1.5, 8.0, 0], poor: poorMain)
        let verify = makeTake(offsets: [0, 1.2, 1.2, 1.2, 0, 0, 0, 1.2, 0.2, 0], poor: poorVerify)
        let repeatTake = makeTake(offsets: [0, 2.0, 2.0, 2.0, 0, 0, 0, 2.0, 1.0, 0], poor: poorRepeat)

        let ver = try XCTUnwrap(Verification(reference: main, measured: verify, repeated: repeatTake))
        XCTAssertEqual(ver.included, Array(1...8), "原有 Verification.included 保持初测与复测 8 段交集不变")
        let comp = try XCTUnwrap(ver.repeatability)
        XCTAssertEqual(comp.included, Array(1...7), "重复对比必须严格在三者 7 段共同可信交集上计算")
        XCTAssertTrue(comp.hasSufficientBands)
        // 在 [1...7] 上改善仅约 sqrt(4/7)*0.3 ≈ 0.227 dB，小于重复波动 sqrt(4/7)*0.5 ≈ 0.378 dB
        let expectedRepRMS = sqrt(4.0 * 0.25 / 7.0)
        let expectedImpRMS = sqrt(4.0 * 2.25 / 7.0) - sqrt(4.0 * 1.44 / 7.0)
        XCTAssertEqual(try XCTUnwrap(comp.repeatRMS), expectedRepRMS, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(comp.improvementRMS), expectedImpRMS, accuracy: 1e-9)
        XCTAssertFalse(comp.exceedsRepeatRMS)
        let guidance = AcousticSummary.verificationGuidance(for: ver)
        XCTAssertEqual(guidance.status, .withinRepeatNoise)
        XCTAssertEqual(guidance.repeatCommonBandCount, 7)

        // 2) 三者共同可信 < 6（5 段）：保留原 Verification，但明确「证据不足」且不肯定改善
        let poorM2 = [true, false, false, false, false, false, false, false, false, true] // 1..8 (8)
        let poorV2 = [true, true, false, false, false, false, false, false, true, true]   // 2..7 (6)
        let poorR2 = [true, false, false, false, false, false, false, true, true, true]   // 1..6 (6)
        let m2 = makeTake(offsets: [0, 2.0, 2.0, 2.0, 0, 0, 0, 2.0, 2.0, 0], poor: poorM2)
        let v2 = makeTake(offsets: [0, 0.4, 0.4, 0.4, 0, 0, 0, 0.4, 0.4, 0], poor: poorV2)
        let r2 = makeTake(offsets: [0, 2.0, 2.0, 2.0, 0, 0, 0, 2.0, 2.0, 0], poor: poorR2)
        XCTAssertNotNil(SpeakerTake.Repeatability(reference: m2, repeated: r2))
        let verFew = try XCTUnwrap(Verification(reference: m2, measured: v2, repeated: r2))
        XCTAssertEqual(verFew.included, [2, 3, 4, 5, 6, 7])
        let fewComp = try XCTUnwrap(verFew.repeatability)
        XCTAssertEqual(fewComp.included, [2, 3, 4, 5, 6])
        XCTAssertFalse(fewComp.hasSufficientBands)
        XCTAssertNil(fewComp.repeatRMS)
        XCTAssertNil(fewComp.improvementRMS)
        XCTAssertFalse(fewComp.exceedsRepeatRMS)
        let fewGuidance = AcousticSummary.verificationGuidance(for: verFew)
        XCTAssertEqual(fewGuidance.status, .insufficientEvidence)
        XCTAssertEqual(fewGuidance.badgeText, "证据不足")
        XCTAssertEqual(fewGuidance.repeatCommonBandCount, 5)
        XCTAssertTrue(fewGuidance.nextStep.contains("证据不足"))
        XCTAssertFalse(fewGuidance.badgeText.contains("降低"))

        // 3) 坏数据：短数组、非有限值、采样率/音量不一致均不得崩溃且必须被安全拒绝
        let shortReport = SpeakerProbe.Report(relativeDB: [0, 1, 2], targetDB: [0, 1, 2],
                                              trusted: [true, true, true], gains: [0, 0, 0])
        let shortTake = SpeakerTake(report: shortReport, systemVolume: 0.35, rate: 48_000)
        var nanRel = main.report.relativeDB
        nanRel[2] = .nan
        let nanTake = SpeakerTake(
            report: SpeakerProbe.Report(relativeDB: nanRel, targetDB: main.report.targetDB,
                                        trusted: main.report.trusted, gains: main.report.gains),
            systemVolume: 0.35, rate: 48_000
        )
        var infGains = main.report.gains
        infGains[3] = .infinity
        let infGainTake = SpeakerTake(
            report: SpeakerProbe.Report(relativeDB: main.report.relativeDB, targetDB: main.report.targetDB,
                                        trusted: main.report.trusted, gains: infGains),
            systemVolume: 0.35, rate: 48_000
        )
        let nanVolTake = SpeakerTake(report: main.report, systemVolume: .nan, rate: 48_000)
        let wrongRateTake = makeTake(offsets: [0, 2, 2, 2, 0, 0, 0, 2, 2, 2], rate: 44_100)
        let wrongVolTake = makeTake(offsets: [0, 2, 2, 2, 0, 0, 0, 2, 2, 2], volume: 0.365)

        for bad in [shortTake, nanTake, infGainTake, nanVolTake, wrongRateTake, wrongVolTake] {
            XCTAssertNil(SpeakerTake.Repeatability(reference: main, repeated: bad))
            let verWithBadRep = try XCTUnwrap(Verification(reference: main, measured: verify, repeated: bad))
            let badComp = try XCTUnwrap(verWithBadRep.repeatability)
            XCTAssertFalse(badComp.hasSufficientBands)
            XCTAssertFalse(badComp.exceedsRepeatRMS)
            XCTAssertEqual(AcousticSummary.verificationGuidance(for: verWithBadRep).status, .insufficientEvidence)
        }
        XCTAssertNil(Verification(reference: shortTake, measured: verify))
        XCTAssertNil(Verification(reference: main, measured: shortTake))
        XCTAssertNil(Verification(reference: nanVolTake, measured: verify))
    }

    @MainActor
    func testLocalPlayerRepeatMainLifecycleMultiPointPresetDeviceBlindResetAndOrder() throws {
        let btA = LocalPlayer.Output(id: "bt-a", name: "Speaker A", isBluetooth: true)
        let btB = LocalPlayer.Output(id: "bt-b", name: "Speaker B", isBluetooth: true)
        let wired = LocalPlayer.Output(id: "speaker", name: "Speaker", isBluetooth: false)
        var currentOutput: LocalPlayer.Output? = btA
        let player = LocalPlayer(outputProvider: { currentOutput })

        let main = makeTake(offsets: [0, 2.0, 4.0, -3.0, 0, 0, 0, 2.0, 2.0, 2.0])
        let repeatSmall = makeTake(offsets: [0, 2.15, 4.15, -2.85, 0, 0, 0, 2.15, 2.15, 2.15])
        let repeatNoisy = makeTake(offsets: [0, 4.5, 6.5, -0.5, 0, 0, 0, 4.5, 4.5, 4.5])
        let left = makeTake(offsets: [0, 1.0, 2.0, 1.5, 0, 0, 0, 0.5, 1.0, 1.0])
        let right = makeTake(offsets: [0, 1.2, 2.4, 1.8, 0, 0, 0, 0.6, 1.1, 1.1])
        let verifiedGood = makeTake(offsets: [0, 0.5, 0.8, -0.6, 0, 0, 0, 0.5, 0.5, 0.5])

        // 1) 无主听位时不可执行原声再测
        XCTAssertFalse(player.canStartRepeatMain)
        player.apply(repeatSmall, outputID: btA.id, role: .repeatMain)
        XCTAssertNil(player.repeatMeasurement)

        // 2) 完成主听位后，在非完整模式与手动微调状态下执行原声再测：不改 takes/gains/mode/target
        player.apply(main, outputID: btA.id, role: .main)
        XCTAssertTrue(player.canStartRepeatMain)
        player.setAuditionMode(.bassOnly)
        player.setBand(2, -1.5)
        let savedGains = player.gains
        let savedSpatial = player.spatial
        player.apply(repeatSmall, outputID: btA.id, role: .repeatMain)
        XCTAssertEqual(player.repeatMeasurement, repeatSmall)
        XCTAssertEqual(player.takes, [main], "原声再测不得计入 takes")
        XCTAssertEqual(player.spatial, savedSpatial, "原声再测不得改变空间拟合")
        XCTAssertEqual(player.gains, savedGains, "原声再测不得修改当前增益")
        XCTAssertEqual(player.auditionMode, .bassOnly, "原声再测不得修改监听模式")
        XCTAssertNotNil(player.mainSeatRepeatability)

        // 3) 拒绝无效原声再测并保留先前有效重复与当前方案
        let wrongRate = makeTake(offsets: [0, 2, 4, -3, 0, 0, 0, 2, 2, 2], rate: 44_100)
        let wrongVol = makeTake(offsets: [0, 2, 4, -3, 0, 0, 0, 2, 2, 2], volume: 0.40)
        let shortBad = SpeakerTake(
            report: SpeakerProbe.Report(relativeDB: [0, 1], targetDB: [0, 1], trusted: [true, true], gains: [0, 0]),
            systemVolume: 0.35, rate: 48_000
        )
        var nanVals = main.report.relativeDB
        nanVals[1] = .nan
        let nanBad = SpeakerTake(
            report: SpeakerProbe.Report(relativeDB: nanVals, targetDB: main.report.targetDB,
                                        trusted: main.report.trusted, gains: main.report.gains),
            systemVolume: 0.35, rate: 48_000
        )
        let tooFewTrusted = makeTake(
            offsets: [0, 2, 4, -3, 0, 0, 0, 2, 2, 2],
            poor: [true, true, true, true, false, false, false, false, false, true] // 仅 5 段可信
        )
        for bad in [wrongRate, wrongVol, shortBad, nanBad, tooFewTrusted] {
            player.apply(bad, outputID: btA.id, role: .repeatMain)
            XCTAssertEqual(player.repeatMeasurement, repeatSmall, "无效样本必须保留先前有效重复")
            XCTAssertEqual(player.gains, savedGains)
            XCTAssertEqual(player.takes, [main])
        }
        // 错误 outputID 也必须拒绝并保留
        player.apply(repeatNoisy, outputID: btB.id, role: .repeatMain)
        XCTAssertEqual(player.repeatMeasurement, repeatSmall)

        // 4) 双点与三点追加仍保留同次原声重复，复测仅对比第一主听位而非三点区域平均
        player.apply(left, outputID: btA.id, role: .extraPoint)
        XCTAssertEqual(player.takes.count, 2)
        XCTAssertEqual(player.repeatMeasurement, repeatSmall)
        player.apply(right, outputID: btA.id, role: .extraPoint)
        XCTAssertEqual(player.takes.count, 3)
        XCTAssertEqual(player.spatial?.pointCount, 3)
        XCTAssertEqual(player.repeatMeasurement, repeatSmall)

        player.apply(verifiedGood, outputID: btA.id, role: .verify)
        let mpVer = try XCTUnwrap(player.verification)
        XCTAssertEqual(mpVer.reference, main, "三点方案复测仍以第一主听位为基准")
        XCTAssertEqual(mpVer.repeatability?.repeated, repeatSmall)
        let mpGuidance = AcousticSummary.verificationGuidance(for: mpVer, pointCount: player.spatial?.pointCount ?? 1)
        XCTAssertEqual(mpGuidance.status, .improved)
        XCTAssertTrue(mpGuidance.scopeNote.contains("不推及 3 点全区"))

        // 5) 手动调音作废带 EQ 复测，但保留原声重复
        player.setBand(3, -1.2)
        XCTAssertNil(player.verification)
        XCTAssertEqual(player.repeatMeasurement, repeatSmall)

        // 6) 先验证后补测原声重复：不删验证，而是刷新对应提示（波动内 -> 明显改善 -> 证据不足）
        player.apply(main, outputID: btA.id, role: .main)
        XCTAssertNil(player.repeatMeasurement, "主位被覆盖时应清除原声重复")
        player.apply(verifiedGood, outputID: btA.id, role: .verify)
        let preRepeatVer = try XCTUnwrap(player.verification)
        XCTAssertNil(preRepeatVer.repeatability)
        XCTAssertEqual(AcousticSummary.verificationGuidance(for: preRepeatVer).status, .improved)

        player.apply(repeatNoisy, outputID: btA.id, role: .repeatMain)
        let afterNoisyVer = try XCTUnwrap(player.verification, "补测原声重复不得删除既有有效验证")
        XCTAssertEqual(afterNoisyVer.repeatability?.repeated, repeatNoisy)
        XCTAssertEqual(AcousticSummary.verificationGuidance(for: afterNoisyVer).status, .withinRepeatNoise)

        player.apply(repeatSmall, outputID: btA.id, role: .repeatMain)
        let afterSmallVer = try XCTUnwrap(player.verification)
        XCTAssertEqual(afterSmallVer.repeatability?.repeated, repeatSmall)
        XCTAssertEqual(AcousticSummary.verificationGuidance(for: afterSmallVer).status, .improved)

        // 6b) 既有验证后补测原声重复（两者各 >= 6，但三者交集仅 5 段 < 6）：不删验证，刷新为「证据不足」
        let mMask = [true, false, false, false, false, false, false, false, false, true]  // 1..8 (8)
        let vMask = [true, true, false, false, false, false, false, false, true, true]    // 2..7 (6)
        let rMask = [true, false, false, false, false, false, false, true, true, true]    // 1..6 (6) -> triple 2..6 (5)
        let mainMasked = makeTake(offsets: [0, 2.0, 4.0, -3.0, 0, 0, 0, 2.0, 2.0, 0], poor: mMask)
        let verMasked = makeTake(offsets: [0, 0.5, 0.8, -0.6, 0, 0, 0, 0.5, 0.5, 0], poor: vMask)
        let repMasked = makeTake(offsets: [0, 2.1, 4.1, -2.9, 0, 0, 0, 2.1, 2.1, 0], poor: rMask)
        player.apply(mainMasked, outputID: btA.id, role: .main)
        player.apply(verMasked, outputID: btA.id, role: .verify)
        XCTAssertEqual(AcousticSummary.verificationGuidance(for: try XCTUnwrap(player.verification)).status, .improved)
        player.apply(repMasked, outputID: btA.id, role: .repeatMain)
        XCTAssertEqual(player.repeatMeasurement, repMasked)
        let afterFewTriple = try XCTUnwrap(player.verification)
        XCTAssertEqual(afterFewTriple.repeatability?.included, [2, 3, 4, 5, 6])
        XCTAssertEqual(AcousticSummary.verificationGuidance(for: afterFewTriple).status, .insufficientEvidence)

        // 恢复为全可信样例继续检查后续生命周期
        player.apply(main, outputID: btA.id, role: .main)
        player.apply(repeatSmall, outputID: btA.id, role: .repeatMain)

        // 7) 盲听与个人偏好测试期间不得执行原声再测，且不得中断盲听会话
        player.startBlindTest(compareMode: .full, roundOrders: [true, false, true])
        XCTAssertFalse(player.canStartRepeatMain)
        player.apply(repeatNoisy, outputID: btA.id, role: .repeatMain)
        XCTAssertNotNil(player.blindTest, "盲听期间拒绝原声再测不得误取消盲听")
        XCTAssertEqual(player.repeatMeasurement, repeatSmall)
        player.cancelBlindTest()

        player.startTonePreferenceTest(firstIsBoostOrders: [true, false, true, false, true, false])
        XCTAssertFalse(player.canStartRepeatMain)
        player.apply(repeatNoisy, outputID: btA.id, role: .repeatMain)
        XCTAssertNotNil(player.toneTest)
        XCTAssertEqual(player.repeatMeasurement, repeatSmall)
        player.cancelTonePreferenceTest()

        // 8) 预设：无效预设保留原声重复，有效预设清除原声重复
        let badPreset = PresetStore.Preset(id: UUID(), name: "Bad", gains: [0, 1], saved: Date())
        XCTAssertFalse(player.loadPreset(badPreset, expectedOutputID: btA.id))
        XCTAssertEqual(player.repeatMeasurement, repeatSmall)
        let goodPreset = PresetStore.Preset(id: UUID(), name: "Flat", gains: Array(repeating: -1.0, count: 10), saved: Date())
        XCTAssertTrue(player.loadPreset(goodPreset, expectedOutputID: btA.id))
        XCTAssertNil(player.repeatMeasurement, "载入预设时应清除原声重复")

        // 9) 换设备与非蓝牙输出：清除原声重复并拒绝应用
        player.apply(main, outputID: btA.id, role: .main)
        player.apply(repeatSmall, outputID: btA.id, role: .repeatMain)
        XCTAssertNotNil(player.repeatMeasurement)
        currentOutput = btB
        player.refreshOutput()
        XCTAssertNil(player.repeatMeasurement, "切换输出设备时应清除原声重复")
        XCTAssertTrue(player.takes.isEmpty)

        currentOutput = wired
        player.refreshOutput()
        XCTAssertFalse(player.canStartRepeatMain)
        player.apply(repeatSmall, outputID: wired.id, role: .repeatMain)
        XCTAssertNil(player.repeatMeasurement)

        // 10) reset 清除原声重复
        currentOutput = btB
        player.refreshOutput()
        player.apply(main, outputID: btB.id, role: .main)
        player.apply(repeatSmall, outputID: btB.id, role: .repeatMain)
        XCTAssertNotNil(player.repeatMeasurement)
        player.reset()
        XCTAssertNil(player.repeatMeasurement, "reset 时应清除原声重复")
    }
}
