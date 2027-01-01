//  AutoEQ Media Device Extension (iOS 27+, Swift 5)
//
//  Shows one device named "AutoEQ" in the system route picker. When the user explicitly
//  selects it, the extension verifies an authenticated loopback handshake with the main
//  app (bounded async poll, never blocking main) before publishing the audio device.
//  If the main app is not receiving, activation fails cleanly instead of stealing output.
//
//  Structure derived from satomasahiro2005/ios27-media-device-passthrough @ 0ed6091
//  (MIT-0, Copyright (c) 2026 nemut.ai). See ios/MediaOutput/THIRD_PARTY.md.

import ExtensionFoundation
import Foundation
import MediaDevice
import Network
import UniformTypeIdentifiers
import os

// Must be identical in: extension entitlement, Info.plist UTExportedTypeDeclarations, and here.
let kProtocolID = "media-device-protocol.com.mxsawa.autoeq"

let log = Logger(subsystem: "com.mxsawa.AutoEQMobile.mde", category: "extension")

@main
@MainActor
@available(iOS 27.0, *)
final class AutoEQMediaDeviceExtension: MediaDeviceExtension, RealtimeSampleHandling {

    var protocolType: UTType { UTType(exportedAs: kProtocolID) }

    var supportsSimultaneousSessions: Bool { false }

    lazy var routingManager: MediaDeviceRoutingManager = .routingManager(for: self)

    /// Delay before exiting so the system can finish its own teardown (see reference notes).
    private static let quitGrace: TimeInterval = 2

    /// Bounded async wait for the main app's authenticated loopback handshake on activation.
    private static let activationTimeoutMs: Int = 1200
    private static let activationPollMs: Int = 40
    private static let activationPollLeewayMs: Int = 10

    private var discoveryTask: Task<Void, Never>?
    private var discoveryToken: UInt64 = 0
    private var visible = false
    private var offeredSession: UInt64 = 0
    private var selectedSession: UInt64 = 0
    private var activationToken: UInt64 = 0
    private var activationTask: Task<Void, Never>?
    private var quitTask: Task<Void, Never>?
    private var pendingActivation: (device: MediaOutputDevice, session: MediaOutputSession)?
    private var isActivated: Bool = false
    private var isQuitting: Bool = false

    /// Fixed, AutoEQ-specific device id; must equal the AudioServerPlugIn device UID.
    static let deviceUUID = UUID(uuidString: "6A1F3C52-9B7E-4D08-A5C1-2E8B47D0F9A3")!

    /// Loopback endpoint the main app binds; port comes from LocalLink.h (single source of truth).
    static let linkEndpoint: NWEndpoint = .hostPort(
        host: .ipv4(.loopback),
        port: NWEndpoint.Port(rawValue: UInt16(MDP_LINK_PORT)) ?? 47931
    )

    private let localDevice: MediaOutputDevice?

    required init() {
        self.localDevice = MediaOutputDevice(
            id: Self.deviceUUID,
            displayName: "AutoEQ",
            capabilities: [.realtimeAudioStreaming],
            canGroupWithCurrentlyActivatedDevices: false,
            deviceType: .hifiSpeaker,
            volumeControl: .none,
            canMute: false,
            requiredNetworkEndpoints: [Self.linkEndpoint],
            txtRecords: [],
            supportsSimultaneousSessions: false
        )
    }

    private func cancelPendingActivation(reportFailure: Bool) {
        activationToken &+= 1
        activationTask?.cancel()
        activationTask = nil
        guard let pending = pendingActivation else { return }
        pendingActivation = nil
        if !isActivated {
            MDPLinkSender.shared.stop()
        }
        if reportFailure {
            routingManager.failedToActivateDevice(
                pending.device,
                session: pending.session,
                error: MediaDeviceError(.connectionFailed)
            )
        }
    }

    private func quit(_ why: String) {
        guard !isQuitting else { return }
        isQuitting = true
        stopDeviceDiscovery()
        selectedSession = 0
        cancelPendingActivation(reportFailure: false)
        isActivated = false
        log.notice("quit: \(why, privacy: .public)")
        MDPDriver.shared.stopCapture()
        MDPLinkSender.shared.stop()
        MDPDriver.shared.unpublish()
        let clock = ContinuousClock()
        let exitAt = clock.now.advanced(by: .seconds(Self.quitGrace))
        quitTask = Task {
            do {
                try await Task.sleep(until: exitAt, clock: clock)
            } catch {
                return
            }
            exit(0)
        }
    }

    /// Returns `true` when the activation attempt has completed (succeeded, failed, timed out, or cancelled).
    private func pollPendingActivation(
        token: UInt64,
        deadline: ContinuousClock.Instant,
        now: ContinuousClock.Instant
    ) -> Bool {
        guard !isQuitting, token == activationToken, let pending = pendingActivation else {
            return true
        }

        // Enforce the monotonic deadline before checking connection so a late wakeup can never publish after timeout.
        if now >= deadline {
            activationToken &+= 1
            activationTask = nil
            pendingActivation = nil
            MDPLinkSender.shared.stop()
            log.notice("activation timed out: receiver unavailable")
            routingManager.failedToActivateDevice(
                pending.device, session: pending.session,
                error: MediaDeviceError(.connectionFailed)
            )
            return true
        }

        if MDPLinkSender.shared.connected {
            activationToken &+= 1
            activationTask = nil
            pendingActivation = nil

            let st = MDPDriver.shared.publish(withDeviceUID: Self.deviceUUID.uuidString)
            if st != noErr {
                log.error("publish failed OSStatus=\(st)")
                MDPLinkSender.shared.stop()
                routingManager.failedToActivateDevice(
                    pending.device, session: pending.session,
                    error: MediaDeviceError(.connectionFailed)
                )
                quit("publish failed")
                return true
            }
            isActivated = true
            routingManager.activatedDevice(pending.device, session: pending.session)
            return true
        }

        return false
    }

    func startDeviceDiscovery() {
        guard !isQuitting else { return }
        guard let dev = localDevice else {
            routingManager.discoveryFailed(MediaDeviceError(.discoveryFailed))
            return
        }
        guard discoveryTask == nil else { return }
        discoveryToken &+= 1
        let token = discoveryToken
        discoveryTask = Task { [weak self] in
            while !Task.isCancelled {
                let current = await Task.detached(priority: .utility) {
                    MDPLinkSender.advertisedSessionID
                }.value
                guard !Task.isCancelled, let self, self.discoveryToken == token, !self.isQuitting else { return }
                if self.visible && current != self.offeredSession {
                    self.visible = false
                    self.routingManager.lostDevice(dev)
                }
                self.offeredSession = current
                if current != 0 && !self.visible {
                    self.visible = true
                    self.routingManager.foundDevice(dev)
                }
                try? await Task.sleep(for: .milliseconds(750))
            }
        }
    }

    func stopDeviceDiscovery() {
        discoveryToken &+= 1
        discoveryTask?.cancel()
        discoveryTask = nil
        if visible, let dev = localDevice {
            visible = false
            routingManager.lostDevice(dev)
        }
        // Keep the offered identity for a selection delivered just after discovery stops.
        // The sender verifies it again on each connection attempt.
    }

    func activateDevice(_ device: MediaOutputDevice,
                        session: MediaOutputSession,
                        for deviceFeatures: MediaOutputDevice.Capabilities) {
        // Only reached after explicit user selection; reject duplicates or unknown device ids.
        guard !isQuitting, !isActivated, offeredSession != 0, device.id == Self.deviceUUID else {
            routingManager.failedToActivateDevice(
                device, session: session, error: MediaDeviceError(.connectionFailed)
            )
            return
        }

        // Invalidate any prior in-flight attempt before starting a fresh handshake.
        cancelPendingActivation(reportFailure: true)
        guard !isQuitting, !isActivated else {
            routingManager.failedToActivateDevice(
                device, session: session, error: MediaDeviceError(.connectionFailed)
            )
            return
        }

        selectedSession = offeredSession
        let token = activationToken
        pendingActivation = (device, session)

        // Restart sender so connected becomes true only after a fresh mutual handshake.
        MDPLinkSender.shared.stop()
        MDPLinkSender.shared.start(sessionID: selectedSession)

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(Self.activationTimeoutMs))
        let pollInterval: Duration = .milliseconds(Self.activationPollMs)
        let pollTolerance: Duration = .milliseconds(Self.activationPollLeewayMs)

        activationTask = Task { [weak self] in
            while !Task.isCancelled {
                let now = clock.now
                let nextPoll = now.advanced(by: pollInterval)
                let wakeAt = nextPoll < deadline ? nextPoll : deadline
                do {
                    try await Task.sleep(until: wakeAt, tolerance: pollTolerance, clock: clock)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                if self.pollPendingActivation(token: token, deadline: deadline, now: clock.now) {
                    return
                }
            }
        }
    }

    func connectUsingPairingCode(_ pairingCode: String?,
                                 to device: MediaOutputDevice,
                                 session: MediaOutputSession) {
        // Pairing-code activation is unsupported; never report success without loopback auth.
        cancelPendingActivation(reportFailure: true)
        routingManager.failedToActivateDevice(
            device, session: session, error: MediaDeviceError(.connectionFailed)
        )
    }

    func deactivateDevice(_ device: MediaOutputDevice, session: MediaOutputSession) {
        guard !isQuitting else { return }
        let hadPublished = isActivated
        cancelPendingActivation(reportFailure: false)
        if hadPublished {
            quit("deactivated")
        } else {
            MDPDriver.shared.stopCapture()
            MDPLinkSender.shared.stop()
            MDPDriver.shared.unpublish()
        }
    }

    // Volume / mute are not exposed (volumeControl .none, canMute false); kept for the protocol.
    func setVolume(_ volume: Float, for device: MediaOutputDevice) {}
    func volume(for device: MediaOutputDevice) -> Float { 1.0 }
    func changeVolume(by increments: Int, for device: MediaOutputDevice) {}
    func muteDevice(_ device: MediaOutputDevice) {}
    func isDeviceMuted(_ device: MediaOutputDevice) -> Bool { false }

    // URL playback is unsupported: realtime streaming only.
    func startSession(_ session: MediaOutputSession, identifier: String?, url: URL) {
        routingManager.sessionFailed(session, error: MediaDeviceError(.sessionFailed))
    }

    func stopSession(_ session: MediaOutputSession) {}

    func sendData(_ data: Data, toApplication applicationIdentifier: String,
                  session: MediaOutputSession) {}

    // MARK: - RealtimeSampleHandling

    func startRealtimeSampleDelivery(session: MediaOutputSession) {
        guard isActivated, !isQuitting else { return }
        // Sender transmits only while authenticated; stale audio is dropped when disconnected.
        MDPLinkSender.shared.start(sessionID: selectedSession)
        Self.startRealtimeDriverCapture()
    }

    func stopRealtimeSampleDelivery(session: MediaOutputSession) {
        MDPDriver.shared.stopCapture()
        MDPLinkSender.shared.stop()
    }

    /// Registers the realtime driver callback from an explicitly `nonisolated` context so the ObjC
    /// block never inherits `@MainActor` isolation or triggers an actor precondition on HAL threads.
    /// Captures nothing; no allocation, waiting, or MainActor hop occurs during audio IO.
    private nonisolated static func startRealtimeDriverCapture() {
        MDPDriver.shared.startCapture { planes, channels, frames, _ in
            MDPLinkSender.shared.pushInterleaved(planes[0], frames: frames, channels: channels)
        }
    }
}
