import AVFoundation
import Combine
import Foundation

/// Preallocated scratch storage owned exclusively by the realtime audio render thread
/// while the AVAudioEngine graph is running.
private final class RenderScratch: @unchecked Sendable {
    static let sampleLimit: Float = 16.0

    let capacity: Int
    let interleaved: UnsafeMutablePointer<Float>

    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        let count = capacity * 2
        interleaved = UnsafeMutablePointer<Float>.allocate(capacity: count)
        interleaved.initialize(repeating: 0, count: count)
    }

    deinit {
        interleaved.deallocate()
    }
}

/// Independent realtime receiver & AutoEQ rendering engine for the iOS 27 Media Device Extension.
///
/// Audio graph:
///   AVAudioSourceNode (48 kHz, 2ch non-interleaved)
///     -> AVAudioUnitEQ (10 bands, EQPlan @ 48 kHz with matched headroom preamp)
///     -> AVAudioEngine.mainMixerNode (converts 48 kHz to actual hardware sample rate)
///     -> outputNode (bound physical Bluetooth A2DP speaker only)
///
/// Deliberately never uses microphone input/taps, never defaults to built-in speaker,
/// never registers Now Playing / remote commands, never writes audio to disk, and never
/// auto-starts after interruptions, route changes, or media resets.
@MainActor
final class MediaOutputEngine: ObservableObject {

    enum State: Equatable {
        case stopped
        case waitingForSelection
        case connectedNoAudio
        case receiving(bypassEQ: Bool)
        case failed(String)

        var isActive: Bool {
            switch self {
            case .waitingForSelection, .connectedNoAudio, .receiving:
                return true
            case .stopped, .failed:
                return false
            }
        }
    }

    enum RouteStatus: Equatable {
        case matched(name: String)
        case noOutput
        case multipleOutputs(count: Int)
        case notBluetoothA2DP(name: String)
        case wrongDevice(currentName: String)
        case virtualLoopback

        var isValid: Bool {
            if case .matched = self { return true }
            return false
        }

        var failureMessage: String {
            switch self {
            case .matched:
                return ""
            case .noOutput:
                return "未检测到可用的蓝牙音箱输出。"
            case .multipleOutputs(let count):
                return "当前存在 \(count) 个并发音频输出，请仅保留目标蓝牙音箱后重试。"
            case .notBluetoothA2DP(let name):
                return "当前物理输出为「\(name)」，并非目标蓝牙 A2DP 音箱。"
            case .wrongDevice(let currentName):
                return "当前蓝牙输出已切换为「\(currentName)」，与已绑定音箱不一致。"
            case .virtualLoopback:
                return "检测到输出指向虚拟 AutoEQ 通道，为避免自激回环已阻止启动。"
            }
        }

        var badgeText: String {
            switch self {
            case .matched:
                return "A2DP 已匹配"
            case .noOutput:
                return "无输出"
            case .multipleOutputs:
                return "多输出冲突"
            case .notBluetoothA2DP:
                return "非 A2DP"
            case .wrongDevice:
                return "设备不一致"
            case .virtualLoopback:
                return "虚拟通道"
            }
        }
    }

    static let linkSampleRate: Double = 48_000
    static let scratchCapacity: Int = 8192
    static let idleTimeoutSeconds: TimeInterval = 90
    static let activeMediaGraceSeconds: TimeInterval = 1.5
    private static let pollIntervalMs: Int = 250
    private static let virtualDeviceUID = "6A1F3C52-9B7E-4D08-A5C1-2E8B47D0F9A3"

    let boundGains: [Float]
    let boundOutputID: String
    let boundOutputName: String
    let eqPlan: EQPlan
    let parameterError: String?

    @Published private(set) var state: State = .stopped
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var isBypassingEQ: Bool = false
    @Published private(set) var hasPeer: Bool = false
    @Published private(set) var receivedFrames: UInt64 = 0
    @Published private(set) var consumedFrames: UInt64 = 0
    @Published private(set) var bufferedFrames: UInt32 = 0
    @Published private(set) var hardwareSampleRate: Double = 48_000
    @Published private(set) var routeStatus: RouteStatus = .noOutput
    @Published private(set) var idleSecondsRemaining: Int = Int(idleTimeoutSeconds)

    nonisolated(unsafe) private var engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var eqNode: AVAudioUnitEQ?
    private var renderScratch: RenderScratch?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var pollTimer: DispatchSourceTimer?
    nonisolated(unsafe) private var sessionActivated: Bool = false
    nonisolated(unsafe) private var linkStarted: Bool = false

    private var sessionToken: UInt64 = 0
    private var lastActivityUptime: TimeInterval = 0
    private var lastPeerFrameUptime: TimeInterval?
    private var lastAdvertisementUptime: TimeInterval = 0

    init(gains: [Float], outputID: String, outputName: String) {
        self.boundGains = gains
        self.boundOutputID = outputID
        self.boundOutputName = outputName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.eqPlan = EQPlan(gains: gains, sampleRate: Self.linkSampleRate)
        self.parameterError = Self.validateParameters(gains: gains, outputID: outputID)
        inspectCurrentRoute()
    }

    deinit {
        pollTimer?.cancel()
        pollTimer = nil
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        observers.removeAll()
        if linkStarted {
            MDPLinkReceiver.shared.stop()
            linkStarted = false
        }
        if engine.isRunning {
            engine.stop()
        }
        if sessionActivated {
            try? AVAudioSession.sharedInstance().setActive(false)
            sessionActivated = false
        }
    }

    // MARK: - Public Controls

    /// Read-only inspection of the current physical route without activating AVAudioSession
    /// or registering any long-lived observers.
    func inspectCurrentRoute() {
        let status = evaluateRoute(AVAudioSession.sharedInstance().currentRoute)
        if routeStatus != status {
            routeStatus = status
        }
    }

    /// Starts receiving only after explicit user action, full parameter validation,
    /// audio session setup, and strict physical Bluetooth A2DP route verification.
    func start() {
        if let parameterError {
            state = .failed(parameterError)
            return
        }

        stop(failureMessage: nil)
        sessionToken &+= 1
        let activeToken = sessionToken

        let session = AVAudioSession.sharedInstance()
        do {
            // Keep routing independent of the playing music app (.playAndRecord + .mixWithOthers + .allowBluetoothA2DP).
            // Never set .defaultToSpeaker, never open input taps, and never register Now Playing.
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.mixWithOthers, .allowBluetoothA2DP]
            )
            try session.setPreferredSampleRate(Self.linkSampleRate)
            try session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
            sessionActivated = true
        } catch {
            rollbackStart(message: "无法启用独立音频会话，请确认无通话或独占音频占用后重试。")
            return
        }

        let checkedRoute = evaluateRoute(session.currentRoute)
        routeStatus = checkedRoute
        guard checkedRoute.isValid else {
            rollbackStart(message: checkedRoute.failureMessage)
            return
        }

        guard let sourceFormat = AVAudioFormat(
            standardFormatWithSampleRate: Self.linkSampleRate,
            channels: 2
        ) else {
            rollbackStart(message: "无法创建 48 kHz 立体声音频格式。")
            return
        }

        let scratch = RenderScratch(capacity: Self.scratchCapacity)
        let receiver = MDPLinkReceiver.shared
        let source = Self.makeSourceNode(format: sourceFormat, scratch: scratch, receiver: receiver)
        let eq = AVAudioUnitEQ(numberOfBands: SpeakerProbe.bands.count)
        eqPlan.apply(to: eq, mode: isBypassingEQ ? .original : .full)

        renderScratch = scratch
        engine.attach(source)
        sourceNode = source
        engine.attach(eq)
        eqNode = eq

        do {
            try engine.connectNode(source, to: eq, format: sourceFormat)
            try engine.connectNode(eq, to: engine.mainMixerNode, format: sourceFormat)
        } catch {
            rollbackStart(message: "无法建立实时均衡音频链路，请检查蓝牙连接后重试。")
            return
        }

        engine.prepare()

        do {
            try engine.start()
        } catch {
            rollbackStart(message: "无法启动实时均衡引擎，请检查蓝牙连接后重试。")
            return
        }

        guard engine.isRunning else {
            rollbackStart(message: "实时均衡引擎启动后未能保持运行，请检查蓝牙连接后重试。")
            return
        }

        // Re-verify the physical output after engine startup to guarantee no route drift.
        let postStartRoute = evaluateRoute(session.currentRoute)
        routeStatus = postStartRoute
        guard postStartRoute.isValid else {
            rollbackStart(message: postStartRoute.failureMessage)
            return
        }

        // Do not expose the output until both the audio engine and the bound route are ready.
        guard receiver.start() else {
            rollbackStart(message: "无法打开本机接收通道，请检查应用组权限或稍后重试。")
            return
        }
        linkStarted = true
        let now = ProcessInfo.processInfo.systemUptime
        lastAdvertisementUptime = now
        hardwareSampleRate = session.sampleRate > 0 ? session.sampleRate : Self.linkSampleRate
        lastActivityUptime = now
        lastPeerFrameUptime = nil
        consumedFrames = receiver.consumedFrames
        hasPeer = receiver.hasPeer
        receivedFrames = receiver.receivedFrames
        bufferedFrames = receiver.bufferedFrames
        idleSecondsRemaining = Int(Self.idleTimeoutSeconds)
        isRunning = true
        state = hasPeer ? .connectedNoAudio : .waitingForSelection

        observeSession(token: activeToken)
        startPollTimer(token: activeToken)
    }

    /// Toggles reversible headroom-matched original vs. AutoEQ comparison.
    func setBypassEQ(_ bypass: Bool) {
        guard isBypassingEQ != bypass else { return }
        isBypassingEQ = bypass
        if let eqNode {
            eqPlan.apply(to: eqNode, mode: bypass ? .original : .full)
        }
        if case .receiving = state {
            state = .receiving(bypassEQ: bypass)
        }
    }

    /// Immediately stops audio rendering, clears the authenticated link, deactivates the audio session,
    /// and removes all timers and notification subscriptions.
    func stop(failureMessage: String? = nil) {
        sessionToken &+= 1
        teardownActiveResources(resetEngineInstance: false)

        isRunning = false
        hasPeer = false
        receivedFrames = 0
        bufferedFrames = 0
        consumedFrames = 0
        lastPeerFrameUptime = nil
        lastActivityUptime = 0
        idleSecondsRemaining = Int(Self.idleTimeoutSeconds)

        if let failureMessage, !failureMessage.isEmpty {
            state = .failed(failureMessage)
        } else {
            state = .stopped
        }
        inspectCurrentRoute()
    }

    // MARK: - Validation & Route Verification

    private static func validateParameters(gains: [Float], outputID: String) -> String? {
        if outputID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "未指定蓝牙音箱输出设备，请返回主界面先连接并选中蓝牙音箱。"
        }
        guard gains.count == SpeakerProbe.bands.count else {
            return "均衡参数段数无效（需要 \(SpeakerProbe.bands.count) 段）。"
        }
        guard gains.allSatisfy(\.isFinite) else {
            return "均衡参数包含无效数值，已阻止启动。"
        }
        let clamped = gains.map { min(Float(6), max(Float(-6), $0)) }
        guard clamped.contains(where: { abs($0) > 1e-5 }) else {
            return "当前 10 段均衡全为 0 dB，请先完成测量或调整均衡后再开启。"
        }
        return nil
    }

    private func evaluateRoute(_ route: AVAudioSessionRouteDescription) -> RouteStatus {
        let outputs = route.outputs
        guard !outputs.isEmpty else { return .noOutput }
        guard outputs.count == 1, let port = outputs.first else {
            return .multipleOutputs(count: outputs.count)
        }
        if Self.isVirtualAutoEQPort(port) {
            return .virtualLoopback
        }
        guard port.portType == .bluetoothA2DP else {
            return .notBluetoothA2DP(name: port.portName)
        }
        guard port.uid == boundOutputID else {
            return .wrongDevice(currentName: port.portName)
        }
        return .matched(name: port.portName)
    }

    private static func isVirtualAutoEQPort(_ port: AVAudioSessionPortDescription) -> Bool {
        if port.uid.caseInsensitiveCompare(virtualDeviceUID) == .orderedSame {
            return true
        }
        let name = port.portName
        if port.portType == .airPlay &&
            (name.localizedCaseInsensitiveContains("AutoEQ") ||
             name.localizedCaseInsensitiveContains("Passthrough")) {
            return true
        }
        return false
    }

    // MARK: - Teardown & Rollback

    private func rollbackStart(message: String) {
        sessionToken &+= 1
        teardownActiveResources(resetEngineInstance: false)
        isRunning = false
        hasPeer = false
        receivedFrames = 0
        bufferedFrames = 0
        consumedFrames = 0
        lastPeerFrameUptime = nil
        lastActivityUptime = 0
        idleSecondsRemaining = Int(Self.idleTimeoutSeconds)
        state = .failed(message)
        inspectCurrentRoute()
    }

    private func teardownActiveResources(resetEngineInstance: Bool) {
        stopPollTimer()
        removeObservers()

        // Mute and close the loopback link first so the audio render thread immediately receives silence.
        if linkStarted || MDPLinkReceiver.shared.listening {
            MDPLinkReceiver.shared.stop()
            linkStarted = false
        }

        if engine.isRunning {
            engine.stop()
        }
        if let sourceNode {
            engine.detach(sourceNode)
            self.sourceNode = nil
        }
        if let eqNode {
            engine.detach(eqNode)
            self.eqNode = nil
        }
        engine.reset()
        renderScratch = nil

        if resetEngineInstance {
            engine = AVAudioEngine()
        }

        if sessionActivated {
            try? AVAudioSession.sharedInstance().setActive(false)
            sessionActivated = false
        }
    }

    // MARK: - Session Notifications & Polling

    private func observeSession(token: UInt64) {
        removeObservers()
        let nc = NotificationCenter.default

        observers.append(nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let prevRoute = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            let prevOutputIDs = prevRoute?.outputs.map(\.uid) ?? []
            Task { @MainActor [weak self] in
                self?.handleRouteChange(
                    token: token,
                    reasonRaw: reasonRaw,
                    previousOutputIDs: prevOutputIDs
                )
            }
        })

        observers.append(nc.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSessionDidBecomeInactive(token: token)
            }
        })

        observers.append(nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMediaServicesReset(token: token)
            }
        })
    }

    private func removeObservers() {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        observers.removeAll()
    }

    private func handleRouteChange(
        token: UInt64,
        reasonRaw: UInt?,
        previousOutputIDs: [String]
    ) {
        guard isRunning, sessionToken == token else { return }

        let session = AVAudioSession.sharedInstance()
        let currentStatus = evaluateRoute(session.currentRoute)
        routeStatus = currentStatus

        let reason = reasonRaw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))

        // Ignore our own categoryChange notification as long as the physical bound A2DP route is intact.
        if reason == .categoryChange && currentStatus.isValid {
            return
        }

        if reason == .oldDeviceUnavailable {
            if !currentStatus.isValid || previousOutputIDs.contains(boundOutputID) {
                stop(failureMessage: "蓝牙音箱已断开或拔出，已立即停止接收。")
                return
            }
        }

        if !currentStatus.isValid {
            stop(failureMessage: currentStatus.failureMessage)
            return
        }

        let sr = session.sampleRate
        if sr > 0 && abs(sr - hardwareSampleRate) > 1 {
            hardwareSampleRate = sr
        }
    }

    private func handleSessionDidBecomeInactive(token: UInt64) {
        guard isRunning, sessionToken == token else { return }
        stop(failureMessage: "系统音频会话已停用（如来电或闹钟），已停止接收，请确认无音频占用后手动重新开启。")
    }

    private func handleMediaServicesReset(token: UInt64) {
        guard isRunning, sessionToken == token else { return }
        sessionToken &+= 1
        teardownActiveResources(resetEngineInstance: true)
        isRunning = false
        hasPeer = false
        receivedFrames = 0
        bufferedFrames = 0
        consumedFrames = 0
        lastPeerFrameUptime = nil
        lastActivityUptime = 0
        idleSecondsRemaining = Int(Self.idleTimeoutSeconds)
        state = .failed("系统媒体服务已重置，已停止接收，请确认蓝牙音箱后手动重新开启。")
        inspectCurrentRoute()
    }

    private func startPollTimer(token: UInt64) {
        stopPollTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + .milliseconds(Self.pollIntervalMs),
            repeating: .milliseconds(Self.pollIntervalMs),
            leeway: .milliseconds(50)
        )
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.pollStatus(token: token)
            }
        }
        pollTimer = timer
        timer.resume()
    }

    private func stopPollTimer() {
        pollTimer?.cancel()
        pollTimer = nil
    }

    private func pollStatus(token: UInt64) {
        guard isRunning, sessionToken == token else { return }

        guard engine.isRunning else {
            stop(failureMessage: "音频引擎已意外停止，请重新开启。")
            return
        }

        let session = AVAudioSession.sharedInstance()
        let currentRoute = evaluateRoute(session.currentRoute)
        if routeStatus != currentRoute {
            routeStatus = currentRoute
        }
        guard currentRoute.isValid else {
            stop(failureMessage: currentRoute.failureMessage)
            return
        }

        let sr = session.sampleRate
        if sr > 0 && abs(sr - hardwareSampleRate) > 1 {
            hardwareSampleRate = sr
        }

        let link = MDPLinkReceiver.shared
        guard link.listening else {
            stop(failureMessage: "本地接收通道已关闭，已停止运行。")
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let peerConnected = link.hasPeer
        let totalFrames = link.receivedFrames
        let buffered = link.bufferedFrames
        if now - lastAdvertisementUptime >= 2 {
            lastAdvertisementUptime = now
            link.renewAdvertisement()
        }
        let consumed = link.consumedFrames
        let delivered = consumed > consumedFrames
        if consumedFrames != consumed { consumedFrames = consumed }

        if hasPeer != peerConnected { hasPeer = peerConnected }
        if receivedFrames != totalFrames { receivedFrames = totalFrames }
        if bufferedFrames != buffered { bufferedFrames = buffered }

        if !peerConnected {
            lastPeerFrameUptime = nil
        } else if delivered {
            lastPeerFrameUptime = now
            lastActivityUptime = now
        }

        let elapsedIdle = max(0, now - lastActivityUptime)
        let remaining = max(0, Int(ceil(Self.idleTimeoutSeconds - elapsedIdle)))
        if idleSecondsRemaining != remaining {
            idleSecondsRemaining = remaining
        }

        if elapsedIdle >= Self.idleTimeoutSeconds {
            stop(failureMessage: "连续 90 秒没有音频进入播放引擎，接收已停止。")
            return
        }

        let nextState: State
        if !peerConnected {
            nextState = .waitingForSelection
        } else if let lastMedia = lastPeerFrameUptime,
                  (now - lastMedia) <= Self.activeMediaGraceSeconds {
            nextState = .receiving(bypassEQ: isBypassingEQ)
        } else {
            nextState = .connectedNoAudio
        }

        if state != nextState {
            state = nextState
        }
    }

    // MARK: - Realtime Source Node (Nonisolated, Lock-Free, Allocation-Free)

    private nonisolated static func zeroBuffers(_ abl: UnsafeMutableAudioBufferListPointer) {
        for idx in 0..<abl.count {
            let byteCount = Int(abl[idx].mDataByteSize)
            if let data = abl[idx].mData, byteCount > 0 {
                data.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
            }
        }
    }

    private nonisolated static func makeSourceNode(
        format: AVAudioFormat,
        scratch: RenderScratch,
        receiver: MDPLinkReceiver
    ) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard frameCount > 0 else { return noErr }

            let frames = Int(frameCount)
            guard frames <= scratch.capacity else {
                zeroBuffers(abl)
                return noErr
            }

            guard abl.count == 2,
                  abl[0].mNumberChannels == 1,
                  abl[1].mNumberChannels == 1,
                  let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let outR = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                zeroBuffers(abl)
                return noErr
            }

            let bytesNeeded = frames * MemoryLayout<Float>.stride
            guard Int(abl[0].mDataByteSize) >= bytesNeeded,
                  Int(abl[1].mDataByteSize) >= bytesNeeded else {
                zeroBuffers(abl)
                return noErr
            }

            let src = scratch.interleaved
            let readCount = receiver.readInterleaved(src, frames: frameCount)
            let got = min(Int(readCount), frames)

            let limit = RenderScratch.sampleLimit
            var outOfBounds = false
            for i in 0..<got {
                let l = src[i &* 2]
                let r = src[i &* 2 &+ 1]
                if !l.isFinite || !r.isFinite || abs(l) > limit || abs(r) > limit {
                    outOfBounds = true
                    break
                }
                outL[i] = l
                outR[i] = r
            }

            if outOfBounds {
                zeroBuffers(abl)
                return noErr
            }

            if got < frames {
                for i in got..<frames {
                    outL[i] = 0
                    outR[i] = 0
                }
            }

            return noErr
        }
    }
}
