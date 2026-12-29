import XCTest
@testable import AutoEQMobile

final class ProbeRegressionTests: XCTestCase {
    private let rate = 44100

    // 目标每倍频程下降 0.8 dB，以 1 kHz 为基准，限制在 ±3 dB。
    private func expected(_ i: Int) -> Double {
        max(-3, min(3, -0.8 * log2(SpeakerProbe.bands[i] / 1000)))
    }

    // 按十段对数频率线性插值目标响度（dB）。
    private func interpolatedDB(at hz: Double, _ dB: [Double]) -> Double {
        let bands = SpeakerProbe.bands
        if hz <= bands[0] { return dB[0] }
        if hz >= bands[bands.count - 1] { return dB[bands.count - 1] }
        for i in 0..<(bands.count - 1) {
            if hz >= bands[i] && hz <= bands[i + 1] {
                let u = log2(hz / bands[i]) / log2(bands[i + 1] / bands[i])
                return dB[i] * (1.0 - u) + dB[i + 1] * u
            }
        }
        return 0
    }

    // 合成 1.3 秒静音、4 秒 Farina 对数正弦扫频和 1 秒静音，模拟各频段电平偏差与蓝牙时钟频偏。
    private func synth(_ dB: [Double] = Array(repeating: 0, count: 10), skip: Int? = nil,
                       clockPPM: Double = 0) -> [Float] {
        let fs = Double(rate)
        let fsEff = fs * (1.0 - clockPPM / 1_000_000.0)
        let lead = Int((1.3 * fs).rounded())
        let n = Int((SpeakerProbe.toneDuration * fsEff).rounded())
        let tail = Int((1.0 * fs).rounded())
        let r = Int((SpeakerProbe.ramp * fsEff).rounded())
        let f0 = SpeakerProbe.sweepF0, f1 = SpeakerProbe.sweepF1
        let dur = SpeakerProbe.toneDuration
        let ln = log(f1 / f0)
        let coeff = 2.0 * Double.pi * f0 * dur / ln

        var out = [Float](repeating: 0, count: lead + n + tail)
        for k in 0..<n {
            let t = Double(k) / fsEff
            let ratio = exp(t * ln / dur)
            let instHz = f0 * ratio
            let phase = coeff * (ratio - 1.0)
            let edge = min(k, n - 1 - k)
            let rampEnv = edge < r ? 0.5 - 0.5 * cos(.pi * Double(edge) / Double(r)) : 1.0
            var amp = 0.03 * pow(10.0, interpolatedDB(at: instHz, dB) / 20.0)
            if let skip {
                let fc = SpeakerProbe.bands[skip]
                let thirdOct = pow(2.0, 1.0 / 3.0)
                if instHz >= fc / thirdOct && instHz <= fc * thirdOct {
                    amp = 0
                }
            }
            out[lead + k] = Float(sin(phase) * rampEnv * amp)
        }
        return out
    }

    // 在后台计算，出错时返回 nil。
    private func run(_ s: [Float]) async -> SpeakerProbe.Report? {
        let rt = rate
        return await Task.detached { try? SpeakerProbe.report(s, rate: rt) }.value
    }

    private func assertFinite(_ r: SpeakerProbe.Report, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(r.relativeDB.count, 10, file: file, line: line)
        XCTAssertEqual(r.targetDB.count, 10, file: file, line: line)
        XCTAssertEqual(r.trusted.count, 10, file: file, line: line)
        XCTAssertEqual(r.gains.count, 10, file: file, line: line)
        XCTAssertTrue(r.relativeDB.allSatisfy { $0.isFinite }, file: file, line: line)
        XCTAssertTrue(r.targetDB.allSatisfy { $0.isFinite }, file: file, line: line)
        XCTAssertTrue(r.gains.allSatisfy { $0.isFinite && $0 >= -5.0001 && $0 <= 3.0001 }, file: file, line: line)
    }

    func testSweepTrajectoryCoversAllTenBands() {
        XCTAssertEqual(SpeakerProbe.bands.count, 10)
        var prev = -1.0
        for hz in SpeakerProbe.bands {
            let t = SpeakerProbe.sweepTime(for: hz)
            XCTAssertGreaterThan(t, prev)
            XCTAssertGreaterThan(t, 0)
            XCTAssertLessThan(t, SpeakerProbe.toneDuration)
            prev = t
        }
    }

    func testOnTargetGivesNearUnity() async throws {
        let candidate = await run(synth((0..<10).map { expected($0) }))
        let r = try XCTUnwrap(candidate)
        assertFinite(r)
        for i in 0..<10 {
            XCTAssertEqual(r.targetDB[i], expected(i), accuracy: 0.01)
            XCTAssertEqual(r.relativeDB[i], expected(i), accuracy: 0.6)
            XCTAssertEqual(Double(r.gains[i]), 0, accuracy: 0.5)
            XCTAssertTrue(r.trusted[i])
        }
    }

    func testColouredBumpAndDipHaveCorrectSignAndLevel() async throws {
        var c = (0..<10).map { expected($0) }
        c[2] += 8   // 125 Hz 凸起 +8 dB
        c[7] -= 6   // 4 kHz 凹陷 -6 dB
        let candidate = await run(synth(c))
        let r = try XCTUnwrap(candidate)
        assertFinite(r)
        XCTAssertEqual(r.relativeDB[2], expected(2) + 8, accuracy: 0.8)
        XCTAssertEqual(r.relativeDB[7], expected(7) - 6, accuracy: 0.8)
        XCTAssertEqual(r.gains[2], -5, accuracy: 0.1)   // 70% 平滑后受限于 -5 dB
        XCTAssertEqual(r.gains[7], 3, accuracy: 0.1)    // 受限于 +3 dB
    }

    func testCannotBoostBottomOrTopBand() async throws {
        var c = (0..<10).map { expected($0) }
        c[0] -= 10; c[9] -= 10
        let candidate = await run(synth(c))
        let r = try XCTUnwrap(candidate)
        assertFinite(r)
        XCTAssertLessThanOrEqual(r.gains[0], 0.0001)
        XCTAssertLessThanOrEqual(r.gains[9], 0.0001)
    }

    func testClippingIsNotTrusted() async {
        let s = synth().map { max(-1, min(1, $0 * 400)) }
        let result = await run(s)
        XCTAssertNil(result)
    }

    func testUnstableInterruptionIsNotTrusted() async {
        var s = synth()
        let start = Int(2.8 * Double(rate))
        for i in start..<(start + Int(0.8 * Double(rate))) { s[i] = 0 }
        let result = await run(s)
        XCTAssertNil(result)
    }

    func testMissingMidrangeCannotSkewTheOtherBands() async {
        let result = await run(synth(skip: 5))
        XCTAssertNil(result, "缺少 1 kHz 基准时不能给出整体增益")
    }

    func testIndependentBluetoothClock() async throws {
        let target = (0..<10).map { expected($0) }
        let candidate = await run(synth(target, clockPPM: 400))
        let result = try XCTUnwrap(candidate)
        XCTAssertEqual(result.relativeDB[8], target[8], accuracy: 0.5)
        XCTAssertEqual(result.relativeDB[9], target[9], accuracy: 0.5)
        XCTAssertTrue(result.trusted.allSatisfy { $0 })
    }

    func testMissingToneGroupIsUntrustedWithZeroGain() async throws {
        let candidate = await run(synth(skip: 8)) // 缺失 8000 Hz 频段
        let r = try XCTUnwrap(candidate)
        assertFinite(r)
        XCTAssertFalse(r.trusted[8])
        XCTAssertEqual(r.gains[8], 0)
        XCTAssertTrue(r.trusted[4])
    }
}
