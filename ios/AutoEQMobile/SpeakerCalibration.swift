import AVFoundation
import Combine
import UIKit

/// 只能在用户明确看到并确认测试音提示后调用 start。
@MainActor
final class SpeakerCalibration: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var message = ""

    private struct Failure: Error { let text: String }
    private let capture = CaptureBuffer()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var tapInstalled = false
    private var observers: [NSObjectProtocol] = []
    private var task: Task<Void, Never>?
    private var token: UUID?
    private var played = false
    private var receiving = false

    func start(onResult: @escaping ([Float]) -> Void) {
        guard !busy else { return }
        task?.cancel()
        let id = UUID()
        token = id
        played = false
        receiving = false
        busy = true
        message = "正在准备测量…"
        task = Task { [weak self] in await self?.run(id, onResult) }
    }

    func cancel() {
        guard busy else { return }
        abort("已取消测量")
    }

    private func abort(_ text: String) {
        token = nil
        task?.cancel()
        task = nil
        teardown()
        capture.discard()
        busy = false
        message = text
    }

    private func check(_ id: UUID) throws {
        try Task.checkCancellation()
        guard token == id else { throw CancellationError() }
    }

    private func markPlayed(_ id: UUID) {
        if token == id { played = true }
    }

    private func run(_ id: UUID, _ onResult: @escaping ([Float]) -> Void) async {
        do {
            guard await AVAudioApplication.requestRecordPermission() else {
                throw Failure(text: "未获得麦克风权限，请在“设置”中开启")
            }
            try check(id)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.allowBluetoothA2DP])
            try session.setActive(true)
            if session.currentRoute.inputs.first?.portType != .builtInMic,
               let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try session.setPreferredInput(mic)
            }
            if let problem = Self.routeProblem(session) { throw Failure(text: problem) }
            guard session.outputVolume <= 0.4 else {
                throw Failure(text: "系统音量过高，请先手动调低到 40% 以下（本功能不会自动调节音量）")
            }
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            self.engine = engine
            self.player = player
            let input = engine.inputNode
            let inFormat = input.outputFormat(forBus: 0)
            let rate = inFormat.sampleRate
            guard inFormat.channelCount > 0, !inFormat.isInterleaved, inFormat.commonFormat == .pcmFormatFloat32,
                  rate == 44_100 || rate == 48_000 else {
                throw Failure(text: "麦克风采样率不受支持（仅支持 44.1/48 kHz）")
            }
            let stimulus = await Task.detached(priority: .userInitiated) {
                SpeakerProbe.stimulus(rate: Int(rate))
            }.value
            try check(id)
            guard UIApplication.shared.applicationState == .active else { throw CancellationError() }
            guard !stimulus.isEmpty, stimulus.allSatisfy({ abs($0) <= 0.1 }),
                  let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
                  let buffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(stimulus.count)),
                  let dst = buffer.floatChannelData?[0] else { throw Failure(text: "无法生成测试信号") }
            stimulus.withUnsafeBufferPointer { dst.update(from: $0.baseAddress!, count: stimulus.count) }
            buffer.frameLength = AVAudioFrameCount(stimulus.count)
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: mono)
            capture.onEvent = { [weak self] event in
                Task { @MainActor in
                    guard let self, self.token == id else { return }
                    switch event {
                    case .started(let take) where take == id.uuidString: self.receiving = true
                    case .failed(let take) where take == id.uuidString: self.abort("采样不连续，请重新测量。")
                    default: break
                    }
                }
            }
            try capture.arm(id: id.uuidString, capacity: Int(rate * 0.8) + stimulus.count + Int(rate * 3))
            input.installTap(onBus: 0, bufferSize: 4096, format: inFormat, block: Self.tapBlock(capture))
            tapInstalled = true
            observe(session: session, engine: engine)
            engine.prepare()
            try engine.start()
            let deadline = ContinuousClock.now + .seconds(13.5)
            let inputDeadline = ContinuousClock.now + .seconds(2)
            while !receiving {
                guard ContinuousClock.now < inputDeadline else { throw Failure(text: "没有收到麦克风采样。") }
                try await Task.sleep(for: .milliseconds(30))
                try check(id)
            }
            message = "正在录制环境底噪…"
            try await Task.sleep(for: .milliseconds(800))
            try check(id)
            if let problem = Self.routeProblem(session) { throw Failure(text: problem) }
            guard session.outputVolume > 0, session.outputVolume <= 0.4 else {
                throw Failure(text: "请在较低的非零音量下重新测量。")
            }
            player.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack,
                                  completionHandler: { @Sendable [weak self] _ in
                                      Task { @MainActor in self?.markPlayed(id) }
                                  })
            player.play()
            message = "正在播放测试音…"
            while !played {
                guard ContinuousClock.now < deadline else { throw Failure(text: "测量超时，已中止") }
                try await Task.sleep(for: .milliseconds(50))
                try check(id)
            }
            message = "正在录制余响…"
            try await Task.sleep(for: .milliseconds(1100))
            try check(id)
            input.removeTap(onBus: 0)
            tapInstalled = false
            let data = try capture.finish(id: id.uuidString)
            teardown()
            message = "正在分析…"
            let r = Int(rate)
            let result = try await Task.detached(priority: .userInitiated) {
                try SpeakerProbe.analyze(Self.decode(data), rate: r)
            }.value
            try check(id)
            token = nil
            task = nil
            busy = false
            message = "校准完成"
            onResult(result)
        } catch {
            guard token == id else { return }
            let text = (error as? Failure)?.text
                ?? (error is CancellationError ? "已取消测量" : "测量失败：\(error.localizedDescription)")
            abort(text)
        }
    }

    private func observe(session: AVAudioSession, engine: AVAudioEngine) {
        let nc = NotificationCenter.default
        func add(_ name: Notification.Name, _ object: AnyObject?, _ text: String,
                 ignore: @escaping @Sendable (Notification) -> Bool = { _ in false }) {
            observers.append(nc.addObserver(forName: name, object: object, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, self.busy, !ignore(note) else { return }
                    self.abort(text)
                }
            })
        }
        add(AVAudioSession.routeChangeNotification, session, "音频路由发生变化，测量已中止") { note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            return reason == AVAudioSession.RouteChangeReason.categoryChange.rawValue
                && Self.routeProblem(AVAudioSession.sharedInstance()) == nil
        }
        add(AVAudioSession.interruptionNotification, session, "音频被中断，测量已中止")
        add(AVAudioSession.mediaServicesWereResetNotification, session, "音频服务已重置，测量已中止")
        add(.AVAudioEngineConfigurationChange, engine, "音频配置发生变化，测量已中止")
        add(UIApplication.willResignActiveNotification, nil, "应用离开前台，测量已中止")
        add(UIApplication.didEnterBackgroundNotification, nil, "应用进入后台，测量已中止")
    }

    private func teardown() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        if tapInstalled { engine?.inputNode.removeTap(onBus: 0); tapInstalled = false }
        capture.onEvent = nil
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private nonisolated static func routeProblem(_ session: AVAudioSession) -> String? {
        let route = session.currentRoute
        guard route.outputs.count == 1, route.outputs.first?.portType == .bluetoothA2DP else {
            return "当前输出不是蓝牙 A2DP 设备，已拒绝测量"
        }
        guard route.inputs.count == 1, route.inputs.first?.portType == .builtInMic else {
            return "当前输入不是 iPhone 内置麦克风，已拒绝测量"
        }
        return nil
    }

    private nonisolated static func tapBlock(_ capture: CaptureBuffer) -> AVAudioNodeTapBlock {
        { buffer, time in
            guard time.isSampleTimeValid, !buffer.format.isInterleaved,
                  let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
            capture.push(channels[0], frames: Int(buffer.frameLength), sampleTime: time.sampleTime)
        }
    }

    private nonisolated static func decode(_ data: Data) -> [Float] {
        data.withUnsafeBytes { raw in
            (0..<raw.count / 4).map {
                Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)))
            }
        }
    }
}
