import AVFoundation
import XCTest
@testable import AutoEQMobile

final class EQRenderTests: XCTestCase {
    private struct RenderError: LocalizedError { let errorDescription: String? }
    private struct Capture { let rms: Double; let nonZero: Int; let finite: Bool }
    private let sampleRate: Double = 48_000

    func testInactiveAndInvalidBandsDoNotCauseAttenuation() {
        let plan = EQPlan(gains: [.infinity, -.infinity, .nan, -10, 0, 0, 0, 0, 0, 6], sampleRate: 32_000)
        XCTAssertFalse(plan.active[9])
        XCTAssertEqual(plan.preampDB, 0)
        XCTAssertEqual(Array(plan.gains.prefix(4)), [0, 0, 0, -6])
        XCTAssertEqual(EQPlan(gains: [], sampleRate: .nan).gains.count, 10)
    }

    func testSingle1kBoostVsBypass() throws {
        let plan = EQPlan(gains: [0, 0, 0, 0, 0, 6, 0, 0, 0, 0], sampleRate: sampleRate)
        let on = try renderSine1k(plan: plan, enabled: true)
        let off = try renderSine1k(plan: plan, enabled: false)
        assertValid(on); assertValid(off)
        XCTAssertEqual(ratioDB(on.rms, off.rms), 6.0, accuracy: 0.5, "1kHz +6dB 开启与旁路输出比应相差 +6dB")
    }

    func testAllBandsBoostWithHeadroomNoOverallGain() throws {
        let plan = EQPlan(gains: [Float](repeating: 6, count: 10), sampleRate: sampleRate)
        XCTAssertLessThan(plan.preampDB, 0, "全频段 +6dB 应应用负前置余量")
        let out = try renderSine1k(plan: plan, enabled: true)
        assertValid(out)
        let gainDB = ratioDB(out.rms, 0.08 / sqrt(2.0))
        XCTAssertLessThanOrEqual(gainDB, 0.5, "应用余量后 1kHz 附近不应产生总体正增益")
        XCTAssertGreaterThanOrEqual(gainDB, -3.0, "应用余量后 1kHz 附近不应过度衰减")
    }

    private func assertValid(_ c: Capture) {
        XCTAssertTrue(c.finite, "渲染输出样本必须全部为有限值")
        XCTAssertGreaterThan(c.nonZero, 100, "渲染输出应包含多个非零样本")
    }

    private func ratioDB(_ a: Double, _ b: Double) -> Double { 20.0 * log10(max(a, 1e-12) / max(b, 1e-12)) }

    private func renderSine1k(plan: EQPlan, enabled: Bool) throws -> Capture {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false) else {
            throw RenderError(errorDescription: "无法创建 48kHz 立体声非交错格式")
        }
        let totalFrames = AVAudioFrameCount(sampleRate * 0.3), maxFrames: AVAudioFrameCount = 1024
        let measureStart = totalFrames - AVAudioFrameCount(sampleRate * 0.1)
        guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames), let inData = input.floatChannelData else {
            throw RenderError(errorDescription: "无法创建输入音频缓冲")
        }
        input.frameLength = totalFrames
        let step = 2.0 * Double.pi * 1000.0 / sampleRate
        for i in 0..<Int(totalFrames) {
            let s = Float(0.08 * sin(step * Double(i)))
            inData[0][i] = s; inData[1][i] = s
        }
        let engine = AVAudioEngine(), player = AVAudioPlayerNode(), eq = AVAudioUnitEQ(numberOfBands: 10)
        engine.attach(player); engine.attach(eq)
        engine.connect(player, to: eq, format: format); engine.connect(eq, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: maxFrames)
        plan.apply(to: eq, enabled: enabled)
        try engine.start()
        defer { player.stop(); engine.stop() }
        player.scheduleBuffer(input, at: nil, options: [], completionHandler: nil); player.play()
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: maxFrames) else {
            throw RenderError(errorDescription: "无法创建离线渲染输出缓冲")
        }
        var rendered: AVAudioFrameCount = 0, retries = 0, count = 0, nonZero = 0
        var sumSq = 0.0, finite = true
        while rendered < totalFrames {
            switch try engine.renderOffline(min(maxFrames, totalFrames - rendered), to: outBuf) {
            case .success:
                retries = 0; let n = outBuf.frameLength
                guard n > 0, let data = outBuf.floatChannelData else { throw RenderError(errorDescription: "离线渲染返回空缓冲") }
                let start = min(Int(n), rendered < measureStart ? Int(measureStart - rendered) : 0)
                for f in start..<Int(n) {
                    for ch in 0..<2 {
                        let v = data[ch][f]
                        if !v.isFinite { finite = false }
                        if abs(v) > 1e-6 { nonZero += 1 }
                        sumSq += Double(v) * Double(v); count += 1
                    }
                }
                rendered += n
            case .cannotDoInCurrentContext:
                retries += 1; if retries > 16 { throw RenderError(errorDescription: "离线渲染重试超限") }
            default: throw RenderError(errorDescription: "离线渲染失败")
            }
        }
        return Capture(rms: sqrt(sumSq / Double(max(count, 1))), nonZero: nonZero, finite: finite)
    }
}
