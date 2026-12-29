import Foundation
import SwiftUI
import UIKit

@MainActor
final class Session: ObservableObject {
    enum Phase { case idle, pairing, paired, starting, listening }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var status: MobileStatus?
    @Published private(set) var number = ""
    @Published private(set) var peak = -100.0
    @Published private(set) var rate = 0
    @Published private(set) var countdown = 0
    @Published var message = ""
    @Published private(set) var networkIssue = false
    @Published private(set) var lastRetryQR: String?
    private var connection: Connection?
    private let mic = MeasurementMic()
    private var loop: Task<Void, Never>?
    private var delay: Task<Void, Never>?
    private var lastBlock = ContinuousClock.now
    private var recording: String?
    private var sent: String?
    private var sending = false
    private var oldIdleSetting: Bool?

    var approved: Bool { phase == .listening && status?.approved == true }
    var points: Int { min(3, max(0, status?.points ?? 0)) }
    var position: Int {
        if status?.verifying == true { return 0 }
        if status?.measuring == true {
            if status?.point?.contains("左") == true { return 1 }
            if status?.point?.contains("右") == true { return 2 }
            return 0
        }
        return points == 3 ? -1 : points
    }

    func pair(_ qr: String) {
        guard phase == .idle else { return }
        networkIssue = false
        lastRetryQR = nil
        let server: Connection
        do { server = Connection(try Invitation(qr)) }
        catch { message = error.localizedDescription; return }
        phase = .pairing
        connection = server
        message = ""
        loop = Task { [weak self] in
            guard let self else { return }
            do {
                let code = try await server.pair()
                guard connection === server else { return }
                lastRetryQR = nil
                number = code
                phase = .paired
                while !Task.isCancelled {
                    let update = try await server.poll()
                    guard connection === server else { return }
                    status = update
                    if phase == .listening {
                        guard lastBlock.duration(to: .now) < .seconds(3) else { throw MobileError.missingSamples }
                        if approved { try await follow(update.capture, server: server) }
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
            } catch {
                guard connection === server else { return }
                let cause = error as? MobileError
                let isNet = cause == .timeout || cause == .unreachable
                let detail: String
                if isNet {
                    let kind = cause == .timeout ? "超时" : "无法连通"
                    detail = "连接电脑 \(server.endpointLabel) \(kind)。请确认：① 电脑 Windows 防火墙已放行 AutoEQ（点「临时放行手机」或将 Wi-Fi 改为专用网络）；② 手机与电脑连同一 Wi-Fi 且未开启代理/VPN；③ 已允许 AutoEQ「本地网络」权限。"
                } else if let cause {
                    detail = cause.localizedDescription
                } else {
                    let ns = error as NSError
                    detail = "连接中断（\(ns.domain) \(ns.code)）。请检查局域网权限、电脑地址和证书，重新扫码。"
                }
                disconnect(detail, cause: "interrupted", keepRetryQR: isNet ? qr : nil)
                networkIssue = isNet
            }
        }
    }

    func retryLastPair() {
        guard phase == .idle, let qr = lastRetryQR else { return }
        pair(qr)
    }

    func enable() {
        guard phase == .paired, let server = connection else { return }
        phase = .starting
        message = ""
        mic.onMeter = { [weak self] value in
            self?.lastBlock = .now
            self?.peak = 20 * log10(max(0.00001, Double(value)))
        }
        mic.onFailure = { [weak self] reason in
            self?.disconnect("输入改变或录音中断，请从主听位重新测量。", cause: reason)
        }
        mic.buffer.onEvent = { [weak self, weak server] event in
            Task { @MainActor in
                guard let self, let server, self.connection === server else { return }
                switch event {
                case .started(let id):
                    guard self.recording == id else { return }
                    do { try await server.send("started", ["id": id]) }
                    catch {
                        if self.connection === server && self.recording == id {
                            self.disconnect("电脑未能确认录音开始。", cause: "interrupted")
                        }
                    }
                case .failed(let id):
                    if self.recording == id { self.disconnect("录音丢帧，本段已作废。", cause: "interrupted") }
                }
            }
        }
        Task {
            try? await server.send("permission", ["state": "starting"])
            guard connection === server else { return }
            do {
                let hz = try await mic.start()
                guard connection === server else { return }
                rate = hz
                lastBlock = .now
                try await server.send("ready", ["rate": hz, "device": "iPhone 内置麦克风",
                                                "processing": "iOS 测量模式 · 单声道 · 未单独标定"])
                guard connection === server else { return }
                phase = .listening
                oldIdleSetting = UIApplication.shared.isIdleTimerDisabled
                UIApplication.shared.isIdleTimerDisabled = true
            } catch {
                guard connection === server else { return }
                if rate > 0 { disconnect("电脑未确认采样格式，请重新配对。"); return }
                mic.stop()
                message = error.localizedDescription
                let denied: Bool
                if case MeasurementMicError.denied = error { denied = true } else { denied = false }
                try? await server.send("permission", ["state": denied ? "denied" : "noaudio"])
                if connection === server { phase = .paired }
            }
        }
    }

    private func follow(_ take: MobileStatus.Take?, server: Connection) async throws {
        if recording != take?.id {
            mic.buffer.discard()
            recording = nil
        }
        guard let take else { return }
        guard Invitation.validID(take.id, length: 22), take.seconds > 0, take.seconds <= 60 else {
            throw MobileError.invalidReply
        }
        if take.phase == "start", recording == nil, sent != take.id {
            recording = take.id
            try mic.buffer.arm(id: take.id, capacity: Int(ceil(take.seconds * Double(rate))))
        } else if take.phase == "stop", recording == take.id {
            let pcm = try mic.buffer.finish(id: take.id)
            sent = take.id
            recording = nil
            try await server.upload(take.id, pcm: pcm)
        }
    }

    func available(_ action: String) -> Bool {
        approved && status?.actions?.contains(action) == true
    }

    func cancelCountdown() {
        delay?.cancel()
        delay = nil
        countdown = 0
    }

    func perform(_ action: String) {
        guard let server = connection, available(action), countdown == 0 else { return }
        let waits = ["main", "level", "left", "right", "verify"].contains(action)
        let output = status?.output, previous = points
        message = ""
        if waits { countdown = 3 }
        delay = Task {
            if waits {
                defer { countdown = 0 }
                for n in (1...3).reversed() {
                    countdown = n
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
            guard !Task.isCancelled, connection === server, available(action), !sending,
                  status?.output == output, points == previous else { return }
            sending = true
            defer { if connection === server { sending = false } }
            do { try await server.send("action", ["action": action]) }
            catch { if connection === server { message = "未执行该操作，请检查电脑提示。" } }
        }
    }

    func disconnect(_ detail: String = "", cause: String = "closed", keepRetryQR: String? = nil) {
        let server = connection
        connection = nil
        loop?.cancel()
        loop = nil
        cancelCountdown()
        mic.stop()
        mic.buffer.discard()
        mic.buffer.onEvent = nil
        if let oldIdleSetting { UIApplication.shared.isIdleTimerDisabled = oldIdleSetting }
        oldIdleSetting = nil
        server?.close(reason: number.isEmpty ? nil : cause)
        phase = .idle
        number = ""
        peak = -100
        rate = 0
        recording = nil
        sent = nil
        sending = false
        status = nil
        lastRetryQR = keepRetryQR
        message = detail
    }
}
