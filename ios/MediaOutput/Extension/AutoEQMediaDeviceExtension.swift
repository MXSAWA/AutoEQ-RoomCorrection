//  AutoEQ Media Device Extension (iOS 27+, Swift 5)
//
//  Shows one device named "AutoEQ" in the system route picker. When the user explicitly
//  selects it, the extension verifies an authenticated loopback handshake with the main
//  app (bounded async poll, never blocking main) before publishing the audio device.
//  If the main app is not receiving, activation fails cleanly instead of stealing output.
//
//  Structure derived from satomasahiro2005/ios27-media-device-passthrough @ 0ed6091
//  (MIT-0, Copyright (c) 2026 nemut.ai). See ios/MediaOutput/THIRD_PARTY.md.

import Foundation
import MediaDevice
import Network
import UniformTypeIdentifiers
import os

// Must be identical in: extension entitlement, Info.plist UTExportedTypeDeclarations, and here.
let kProtocolID = "media-device-protocol.com.mxsawa.autoeq"

let log = Logger(subsystem: "com.mxsawa.AutoEQMobile.mde", category: "extension")

@main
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

    private let stateQueue = DispatchQueue(label: "com.mxsawa.AutoEQMobile.mde.state")
    private var activationToken: UInt64 = 0
    private var activationTimer: DispatchSourceTimer?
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

    private func cancelPendingActivationLocked(reportFailure: Bool) {
        activationToken &+= 1
        activationTimer?.cancel()
        activationTimer = nil
        if let pending = pendingActivation {
            pendingActivation = nil
            if reportFailure {
                routingManager.failedToActivateDevice(
                    pending.device,
                    session: pending.session,
                    error: MediaDeviceError(.connectionFailed)
                )
            }
        }
    }

    private func quitLocked(_ why: String) {
        guard !isQuitting else { return }
        isQuitting = true
        cancelPendingActivationLocked(reportFailure: false)
        isActivated = false
        log.notice("quit: \(why, privacy: .public)")
        MDPDriver.shared.stopCapture()
        MDPLinkSender.shared.stop()
        MDPDriver.shared.unpublish()
        stateQueue.asyncAfter(deadline: .now() + Self.quitGrace) { exit(0) }
    }

    func startDeviceDiscovery() {
        stateQueue.async { [weak self] in
            guard let self, !self.isQuitting else { return }
            guard let dev = self.localDevice else {
                self.routingManager.discoveryFailed(MediaDeviceError(.discoveryFailed))
                return
            }
            self.routingManager.foundDevice(dev)
        }
    }

    func stopDeviceDiscovery() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            if let dev = self.localDevice { self.routingManager.lostDevice(dev) }
        }
    }

    func activateDevice(_ device: MediaOutputDevice,
                        session: MediaOutputSession,
                        for deviceFeatures: MediaOutputDevice.Capabilities) {
        stateQueue.async { [weak self] in
            guard let self else { return }
            // Only reached after explicit user selection; reject duplicates or unknown device ids.
            guard !self.isQuitting, !self.isActivated, device.id == Self.deviceUUID else {
                self.routingManager.failedToActivateDevice(
                    device, session: session, error: MediaDeviceError(.connectionFailed)
                )
                return
            }

            // Invalidate any prior in-flight attempt before starting a fresh handshake.
            self.cancelPendingActivationLocked(reportFailure: true)
            let token = self.activationToken
            self.pendingActivation = (device, session)

            // Restart sender so connected becomes true only after a fresh mutual handshake.
            MDPLinkSender.shared.stop()
            MDPLinkSender.shared.start()

            let deadline = DispatchTime.now() + .milliseconds(Self.activationTimeoutMs)
            let timer = DispatchSource.makeTimerSource(queue: self.stateQueue)
            timer.schedule(
                deadline: .now() + .milliseconds(Self.activationPollMs),
                repeating: .milliseconds(Self.activationPollMs),
                leeway: .milliseconds(10)
            )
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                guard !self.isQuitting, token == self.activationToken,
                      let pending = self.pendingActivation else {
                    timer.cancel()
                    return
                }

                if MDPLinkSender.shared.connected {
                    self.activationToken &+= 1
                    self.activationTimer?.cancel()
                    self.activationTimer = nil
                    self.pendingActivation = nil

                    let st = MDPDriver.shared.publish(withDeviceUID: Self.deviceUUID.uuidString)
                    if st != noErr {
                        log.error("publish failed OSStatus=\(st)")
                        MDPLinkSender.shared.stop()
                        self.routingManager.failedToActivateDevice(
                            pending.device, session: pending.session,
                            error: MediaDeviceError(.connectionFailed)
                        )
                        self.quitLocked("publish failed")
                        return
                    }
                    self.isActivated = true
                    self.routingManager.activatedDevice(pending.device, session: pending.session)
                    return
                }

                if DispatchTime.now() >= deadline {
                    self.activationToken &+= 1
                    self.activationTimer?.cancel()
                    self.activationTimer = nil
                    self.pendingActivation = nil
                    MDPLinkSender.shared.stop()
                    log.notice("activation timed out: receiver unavailable")
                    self.routingManager.failedToActivateDevice(
                        pending.device, session: pending.session,
                        error: MediaDeviceError(.connectionFailed)
                    )
                }
            }
            self.activationTimer = timer
            timer.resume()
        }
    }

    func connectUsingPairingCode(_ pairingCode: String?,
                                 to device: MediaOutputDevice,
                                 session: MediaOutputSession) {
        // Pairing-code activation is unsupported; never report success without loopback auth.
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.cancelPendingActivationLocked(reportFailure: true)
            self.routingManager.failedToActivateDevice(
                device, session: session, error: MediaDeviceError(.connectionFailed)
            )
        }
    }

    func deactivateDevice(_ device: MediaOutputDevice, session: MediaOutputSession) {
        stateQueue.async { [weak self] in
            guard let self else { return }
            let hadPublished = self.isActivated
            self.cancelPendingActivationLocked(reportFailure: false)
            if hadPublished {
                self.quitLocked("deactivated")
            } else {
                MDPDriver.shared.stopCapture()
                MDPLinkSender.shared.stop()
                MDPDriver.shared.unpublish()
            }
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
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.routingManager.sessionFailed(session, error: MediaDeviceError(.sessionFailed))
        }
    }

    func stopSession(_ session: MediaOutputSession) {}

    func sendData(_ data: Data, toApplication applicationIdentifier: String,
                  session: MediaOutputSession) {}

    // MARK: - RealtimeSampleHandling

    func startRealtimeSampleDelivery(session: MediaOutputSession) {
        stateQueue.async { [weak self] in
            guard let self, self.isActivated, !self.isQuitting else { return }
            // Sender transmits only while authenticated; stale audio is dropped when disconnected.
            MDPLinkSender.shared.start()
            MDPDriver.shared.startCapture { planes, channels, frames, _ in
                MDPLinkSender.shared.pushInterleaved(planes[0], frames: frames, channels: channels)
            }
        }
    }

    func stopRealtimeSampleDelivery(session: MediaOutputSession) {
        stateQueue.async { [weak self] in
            guard let self else { return }
            _ = self
            MDPDriver.shared.stopCapture()
            MDPLinkSender.shared.stop()
        }
    }
}
