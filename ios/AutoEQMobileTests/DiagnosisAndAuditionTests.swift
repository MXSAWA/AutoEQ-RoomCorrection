import XCTest
@testable import AutoEQMobile

final class DiagnosisAndAuditionTests: XCTestCase {
    func testBuiltInAuditionTracksAreSafeFiniteAndDistinct() {
        var rmsByTrack: [AuditionTrack: Double] = [:]
        for track in AuditionTrack.allCases {
            let samples = track.samples(sampleRate: 48_000)
            XCTAssertEqual(samples.count, 48_000 * 4, "\(track.rawValue) 长度应为 4 秒")
            XCTAssertTrue(samples.allSatisfy(\.isFinite), "\(track.rawValue) 样本必须全部有限")
            let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
            XCTAssertGreaterThan(peak, 0.05, "\(track.rawValue) 不能接近静音")
            XCTAssertLessThanOrEqual(peak, AuditionTrack.peakCeiling + 0.001, "\(track.rawValue) 峰值不得超过安全上限")
            // 验证首尾渐变避免循环爆音
            XCTAssertLessThan(abs(samples[0]), 0.001)
            XCTAssertLessThan(abs(samples[samples.count - 1]), 0.001)
            let rms = sqrt(samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count))
            rmsByTrack[track] = rms
            XCTAssertNotNil(track.makeBuffer(sampleRate: 48_000))
        }
        XCTAssertEqual(rmsByTrack.count, 3)
        XCTAssertTrue(AuditionTrack.bass.samples(sampleRate: 16_000).isEmpty)
    }

    func testAcousticSummaryDetectsBassBoomAndVerificationImprovement() {
        let poor = [true, false, false, false, false, false, false, false, false, false]
        let before = SpeakerTake(
            report: SpeakerProbe.makeReport(measured: [-34, -32, -23, -27, -30, -30, -30, -32, -34, -38], poor: poor),
            systemVolume: 0.3, rate: 48_000
        )
        let after = SpeakerTake(
            report: SpeakerProbe.makeReport(measured: [-34, -31, -27.5, -28.5, -30, -30, -30, -31.5, -33, -38], poor: poor),
            systemVolume: 0.3, rate: 48_000
        )
        let verification = Verification(reference: before, measured: after)
        XCTAssertNotNil(verification)
        let summary = AcousticSummary(report: before.report, verification: verification)
        XCTAssertEqual(summary.ratingLabel, "低频偏重")
        XCTAssertTrue(summary.headline.contains("125 Hz"))
        XCTAssertTrue(summary.tips.contains(where: { $0.contains("摆位建议") }))
        XCTAssertTrue(summary.tips.contains(where: { $0.contains("复测验证") }))
    }

    func testAcousticSummaryDetectsBalancedResponse() {
        let poor = [Bool](repeating: false, count: 10)
        // 贴合 -0.8 dB/oct 目标的平顺响应
        let target = SpeakerProbe.bands.map { min(3, max(-3, -0.8 * log2($0 / 1000))) - 30.0 }
        let report = SpeakerProbe.makeReport(measured: target, poor: poor)
        let summary = AcousticSummary(report: report)
        XCTAssertEqual(summary.ratingLabel, "均衡")
        XCTAssertFalse(summary.tips.isEmpty)
    }

    func testExportTextContainsGraphicAndParametricBlocks() {
        let poor = [true, false, false, false, false, false, false, false, false, false]
        let report = SpeakerProbe.makeReport(measured: [-34, -31, -24, -28, -30, -30, -30, -32, -34, -38], poor: poor)
        let text = AcousticSummary.exportText(gains: report.gains, preampDB: -1.8, speakerName: "书房蓝牙音箱", report: report, verification: nil)
        XCTAssertTrue(text.contains("书房蓝牙音箱"))
        XCTAssertTrue(text.contains("Preamp: -1.8 dB"))
        XCTAssertTrue(text.contains("31 Hz: +0.0 dB（信号不足，保持 0）"))
        XCTAssertTrue(text.contains("Filter 3: ON PK Fc 125 Hz Gain"))
    }

    @MainActor
    func testLocalPlayerDefaultsToBuiltInAuditionAndSupportsTrackSwitchAndSeek() {
        let player = LocalPlayer()
        XCTAssertEqual(player.source, .builtin(.bass))
        XCTAssertTrue(player.canPlay)
        XCTAssertEqual(player.duration, AuditionTrack.durationSeconds, accuracy: 0.01)

        player.selectBuiltIn(.chords)
        XCTAssertEqual(player.source, .builtin(.chords))
        XCTAssertEqual(player.title, AuditionTrack.chords.title)
        XCTAssertEqual(player.currentTime, 0, accuracy: 0.01)

        player.seek(to: 1.5)
        XCTAssertEqual(player.currentTime, 1.5, accuracy: 0.01)
        player.seek(to: 99.0)
        XCTAssertLessThan(player.currentTime, player.duration)
        player.setLoop(false)
        XCTAssertFalse(player.loop)
    }
}
