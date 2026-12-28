import XCTest
@testable import AutoEQMobile

final class InvitationTests: XCTestCase {
    private let token = String(repeating: "A", count: 43)
    private let pin = String(repeating: "ab", count: 32)

    private func make(_ host: String, suffix: String? = nil) throws -> Invitation {
        try Invitation("https://\(host)/#\(suffix ?? "\(token).\(pin)")")
    }

    func testValidInvitation() throws {
        let inv = try make("192.168.1.10:54321")
        XCTAssertEqual(inv.baseURL.host, "192.168.1.10")
        XCTAssertEqual(inv.baseURL.port, 54321)
        XCTAssertEqual(inv.token, token)
        XCTAssertEqual(inv.fingerprint.count, 32)
        XCTAssertEqual(inv.fingerprint, Data(repeating: 0xab, count: 32))
    }

    func testAcceptsPrivateRanges() throws {
        XCTAssertNoThrow(try make("10.0.0.5:1234"))
        XCTAssertNoThrow(try make("172.16.0.1:1234"))
    }

    func testRejectsBadHosts() {
        for host in ["169.254.1.1:1234", "8.8.8.8:1234", "192.168.1.10",
                     "user@192.168.1.10:1234", "192.168.01.10:1234", "172.32.0.1:1234"] {
            XCTAssertThrowsError(try make(host), host)
        }
    }

    func testRejectsPathQueryAndEscapes() {
        XCTAssertThrowsError(try Invitation("https://192.168.1.10:54321/x#\(token).\(pin)"))
        XCTAssertThrowsError(try Invitation("https://192.168.1.10:54321/?a=1#\(token).\(pin)"))
        XCTAssertThrowsError(try Invitation("https://192.168.1.10:54321/#%41\(token.dropFirst(1)).\(pin)"))
    }

    func testRejectsMalformedTokenAndPin() {
        XCTAssertThrowsError(try make("192.168.1.10:54321", suffix: "short.\(pin)"))
        XCTAssertThrowsError(try make("192.168.1.10:54321", suffix: "\(token)"))
        XCTAssertThrowsError(try make("192.168.1.10:54321", suffix: "\(token).abcd"))
        XCTAssertThrowsError(try make("192.168.1.10:54321", suffix: "\(token).\(String(repeating: "g", count: 64))"))
        XCTAssertThrowsError(try make("192.168.1.10:54321", suffix: "\(token)+.\(pin)"))
    }
}

final class CaptureBufferTests: XCTestCase {
    private func push(_ b: CaptureBuffer, _ v: [Float], at t: Int64) {
        v.withUnsafeBufferPointer { b.push($0.baseAddress!, frames: v.count, sampleTime: t) }
    }

    func testPCMLittleEndian() throws {
        let b = CaptureBuffer()
        try b.arm(id: "a", capacity: 8)
        push(b, [0.5, -1.0], at: 0)
        let d = try b.finish(id: "a")
        XCTAssertEqual(Array(d), [0, 0, 0, 0x3f, 0, 0, 0x80, 0xbf])
    }

    func testGapFails() throws {
        let b = CaptureBuffer()
        var events: [CaptureBuffer.Event] = []
        b.onEvent = { events.append($0) }
        try b.arm(id: "g", capacity: 100)
        push(b, [0, 0, 0, 0], at: 0)
        push(b, [0, 0], at: 100)
        XCTAssertTrue(events.contains { if case .failed = $0 { return true } else { return false } })
        XCTAssertThrowsError(try b.finish(id: "g"))
    }

    func testOverflowFails() throws {
        let b = CaptureBuffer()
        try b.arm(id: "o", capacity: 2)
        push(b, [0, 0, 0, 0], at: 0)
        XCTAssertThrowsError(try b.finish(id: "o"))
    }

    func testDiscardCancels() throws {
        let b = CaptureBuffer()
        try b.arm(id: "c", capacity: 4)
        push(b, [0.1], at: 0)
        b.discard()
        XCTAssertThrowsError(try b.finish(id: "c"))
    }

    func testFreshTakeAfterDiscard() throws {
        let b = CaptureBuffer()
        try b.arm(id: "1", capacity: 4)
        push(b, [0.1, 0.1], at: 0)
        b.discard()
        try b.arm(id: "2", capacity: 4)
        push(b, [0.2], at: 0)
        XCTAssertEqual(try b.finish(id: "2").count, 4)
    }
}


final class SpeakerProbeTests: XCTestCase {
    private func makeSignal(rate: Int) -> [Float] {
        let stim = SpeakerProbe.stimulus(rate: rate)
        let pre = [Float](repeating: 0, count: Int(0.8 * Double(rate)))
        let lat = [Float](repeating: 0, count: Int(0.3 * Double(rate)))
        let trail = [Float](repeating: 0, count: rate)
        return pre + lat + stim + trail
    }

    private func checkRate(_ rate: Int) async {
        let stim = SpeakerProbe.stimulus(rate: rate)
        XCTAssertEqual(stim.count, rate * 43 / 10)
        XCTAssertLessThanOrEqual(stim.map { abs($0) }.max() ?? 1, 0.10001)
        let signal = makeSignal(rate: rate)
        do {
            let bands = try await SpeakerProbe.analyzeInBackground(signal, rate: rate)
            XCTAssertEqual(bands.count, 10)
            XCTAssertTrue(bands.allSatisfy { $0.isFinite && $0 >= -5 && $0 <= 3 })
            XCTAssertLessThanOrEqual(bands.first ?? 1, 0)
            XCTAssertLessThanOrEqual(bands.last ?? 1, 0)
        } catch {
            XCTFail("分析失败: \(error)")
        }
    }

    func testRate44100() async { await checkRate(44100) }
    func testRate48000() async { await checkRate(48000) }

    func testUnsupportedRateAndSilenceThrow() async {
        XCTAssertTrue(SpeakerProbe.stimulus(rate: 22050).isEmpty)
        do {
            _ = try await SpeakerProbe.analyzeInBackground([Float](repeating: 0, count: 48000 * 6), rate: 48000)
            XCTFail("静音应抛出错误")
        } catch {
            XCTAssertNotNil(error)
        }
    }
}
