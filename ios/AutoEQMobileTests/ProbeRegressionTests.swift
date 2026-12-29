import XCTest
@testable import AutoEQMobile

final class ProbeRegressionTests: XCTestCase {
    private let rate = 44100

    // 目标每倍频程下降 0.8 dB，以 1 kHz 为基准，限制在 ±3 dB。
    private func expected(_ i: Int) -> Double {
        max(-3, min(3, -0.8 * log2(SpeakerProbe.bands[i] / 1000)))
    }

    // 合成 1.3 秒静音、4 秒多音和 1 秒静音，模拟各频段的电平偏差。
    private func synth(_ dB: [Double] = Array(repeating: 0, count: 10), skip: Int? = nil,
                       clockPPM: Double = 0) -> [Float] {
        let r = Double(rate), lead = Int(1.3 * r), n = Int(4 * r), tail = Int(1 * r)
        var out = [Float](repeating: 0, count: lead + n + tail)
        for b in 0..<10 where b != skip {
            let amp = 0.003 * pow(10, dB[b] / 20)
            for (j, f) in SpeakerProbe.toneFrequencies(band: b).enumerated() {
                let w = 2 * Double.pi * f / r * (1 + clockPPM / 1_000_000)
                let ph = Double(b * 3 + j) * 0.9 + 0.3
                for i in 0..<n { out[lead + i] += Float(amp * sin(w * Double(i) + ph)) }
            }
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

    func testToneFrequenciesLayout() {
        XCTAssertEqual(SpeakerProbe.bands.count, 10)
        for b in 0..<10 {
            let f = SpeakerProbe.toneFrequencies(band: b)
            XCTAssertEqual(f.count, 3)
            XCTAssertTrue(f.allSatisfy { $0 > 0 && $0 < Double(rate) / 2 })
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
        XCTAssertEqual(r.relativeDB[2], expected(2) + 8, accuracy: 0.6)
        XCTAssertEqual(r.relativeDB[7], expected(7) - 6, accuracy: 0.6)
        XCTAssertEqual(r.gains[2], -5, accuracy: 0.1)   // 70% 平滑后受限于 -5 dB
        XCTAssertEqual(r.gains[7], 3, accuracy: 0.1) // 受限于 +3 dB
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
        let start = Int(2.6 * Double(rate))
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
        let candidate = await run(synth(skip: 8)) // 缺失 8000 Hz 音组
        let r = try XCTUnwrap(candidate)
        assertFinite(r)
        XCTAssertFalse(r.trusted[8])
        XCTAssertEqual(r.gains[8], 0)
        XCTAssertTrue(r.trusted[4])
    }
}
