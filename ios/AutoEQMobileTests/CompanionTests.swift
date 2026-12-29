#if DEBUG && targetEnvironment(simulator)
import Foundation
import XCTest
@testable import AutoEQMobile

final class CompanionTests: XCTestCase {
    private struct LoopbackConfig: Decodable { let url, number: String? }
    private struct PollTimeout: LocalizedError {
        let detail: String
        var errorDescription: String? { "轮询超时：\(detail)" }
    }

    @MainActor
    func testDesktopLoopback() async throws {
        guard let fileURL = Bundle(for: CompanionTests.self).url(forResource: "Loopback", withExtension: "json") else {
            return XCTFail("测试包缺少 Loopback.json")
        }
        let config = try JSONDecoder().decode(LoopbackConfig.self, from: Data(contentsOf: fileURL))
        guard let rawURL = config.url, let lastHex = rawURL.last,
              let expectedNumber = config.number, !expectedNumber.isEmpty else {
            throw XCTSkip("桌面回环配置为空")
        }

        let wrongPinURL = String(rawURL.dropLast()) + (lastHex == "0" ? "1" : "0")
        do {
            let badConn = Connection(try Invitation(simulatorLoopback: wrongPinURL))
            defer { badConn.close(reason: nil) }
            do {
                _ = try await badConn.pair()
                XCTFail("证书指纹不匹配时配对应失败")
                return
            } catch MobileError.untrustedComputer {
                // Other failures, including an expired fixture, must fail the test.
            }
        }

        let conn = Connection(try Invitation(simulatorLoopback: rawURL))
        defer { conn.close(reason: nil) }

        let pairedNumber = try await conn.pair()
        XCTAssertTrue(pairedNumber == expectedNumber, "配对码不匹配")

        let pending = try await conn.poll()
        XCTAssertNil(pending.approved)
        XCTAssertEqual(pending.actions, [])
        let reused = Connection(try Invitation(simulatorLoopback: rawURL))
        defer { reused.close(reason: nil) }
        await assertThrowsMobileError(.expired, "同一邀请不应再次配对") { _ = try await reused.pair() }
        await assertThrowsMobileError(.invalidReply, "未授权时不应接受主操作") {
            try await conn.send("action", ["action": "main"])
        }
        try await conn.send("permission", ["state": "starting"])
        try await conn.send("ready", ["device": "Simulator", "processing": "Test", "rate": 48000])
        _ = try await waitForStatus(conn, detail: "等待授权与主操作") {
            $0.approved == true && ($0.actions?.contains("main") == true)
        }

        try await conn.send("action", ["action": "main"])

        let buffer = CaptureBuffer()
        let totalFrames = 48_000
        let blockFrames = 24_000
        var sampleTime: Int64 = 0
        var leftID: String?

        for (channel, sample) in [("左声道", Float(0.125)), ("右声道", Float(-0.25))] {
            let startStatus = try await waitForStatus(conn, detail: "等待声道\(channel)开始采集") {
                $0.channel == channel && $0.capture?.phase == "start"
            }
            let take = try XCTUnwrap(startStatus.capture, "缺少采集参数")
            try buffer.arm(id: take.id, capacity: totalFrames)
            if let oldID = leftID {
                // Desktop answers 409 for a finished job; the client treats that as a no-op.
                try await conn.send("started", ["id": oldID])
                try await conn.upload(oldID, pcm: Data([0, 0, 0, 0]))
                let after = try await conn.poll()
                XCTAssertEqual(after.capture?.id, take.id, "迟到消息不应改变当前录音")
                XCTAssertEqual(after.capture?.phase, take.phase, "迟到消息不应改变录音阶段")
            }

            pushBlock(buffer, sample: sample, frames: blockFrames, sampleTime: sampleTime)
            sampleTime += Int64(blockFrames)
            try await conn.send("started", ["id": take.id])

            pushBlock(buffer, sample: sample, frames: blockFrames, sampleTime: sampleTime)
            sampleTime += Int64(blockFrames)

            _ = try await waitForStatus(conn, detail: "等待声道\(channel)停止采集") {
                $0.capture?.id == take.id && $0.capture?.phase == "stop"
            }
            let pcm = try buffer.finish(id: take.id)
            try await conn.upload(take.id, pcm: pcm)
            if leftID == nil { leftID = take.id }
        }

        let finished = try await waitForStatus(conn, detail: "等待测量完成") {
            $0.points == 1 && $0.measuring == false && $0.actions?.contains("tune") == true
        }
        XCTAssertEqual(finished.curve?.raw, [2.0, 0.0, -1.0], "原始曲线不匹配")
        try await conn.send("disconnect", ["reason": "closed"])
        await assertThrowsMobileError(.expired, "断开后轮询应过期") { _ = try await conn.poll() }
    }

    @MainActor
    private func assertThrowsMobileError(
        _ expected: MobileError, _ message: String, _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail(message)
        } catch let error as MobileError {
            XCTAssertTrue(error == expected, message)
        } catch {
            XCTFail("\(message)：错误类型不符")
        }
    }

    @MainActor
    private func waitForStatus(
        _ conn: Connection, timeout: Duration = .seconds(10),
        detail: String, until matches: (MobileStatus) -> Bool
    ) async throws -> MobileStatus {
        let deadline = ContinuousClock.now + timeout
        while true {
            let status = try await conn.poll()
            if matches(status) { return status }
            if ContinuousClock.now >= deadline { throw PollTimeout(detail: detail) }
            try await Task.sleep(for: .milliseconds(60))
        }
    }

    private func pushBlock(_ buffer: CaptureBuffer, sample: Float, frames: Int, sampleTime: Int64) {
        [Float](repeating: sample, count: frames).withUnsafeBufferPointer {
            if let base = $0.baseAddress { buffer.push(base, frames: frames, sampleTime: sampleTime) }
        }
    }
}
#endif
