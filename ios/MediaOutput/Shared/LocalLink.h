//  LocalLink.h  (AutoEQ)
//  Authenticated loopback-only PCM link: Media Device Extension (sender) -> main app (receiver).
//
//  Derived in structure from satomasahiro2005/ios27-media-device-passthrough @ 0ed6091
//  (MIT-0, Copyright (c) 2026 nemut.ai). Rewritten for AutoEQ: fixed different port,
//  App Group one-time session credentials, mutual handshake, strict framing, startup/underrun
//  prebuffering, and stale-sample discard on disconnect.
//  See ios/MediaOutput/THIRD_PARTY.md.
//
//  Security model:
//    - Binds / connects to 127.0.0.1 only. Nothing is ever sent to the LAN.
//    - The receiver binds first; only then does it create two random 32-byte one-time
//      credentials (SecRandomCopyBytes) and atomically store them in an App Group file
//      (credentials plus a public session identifier, never PCM). Removed on stop, read-only to extension.
//    - Handshake (off the realtime thread, bounded timeouts, independent of PCM):
//        sender -> cred1 ; receiver verifies, -> cred2 ; sender verifies; only then PCM flows.
//      Any failure closes the socket, discards stale samples, and keeps output silent.
//      No anonymous or non-loopback fallback exists.
//    - PCM: float32 interleaved stereo 48 kHz, 12-byte header (magic + sample count) per chunk.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#define MDP_LINK_PORT 47931
#define MDP_LINK_HOST "127.0.0.1"
#define MDP_LINK_APP_GROUP "group.com.mxsawa.AutoEQMobile"
#define MDP_LINK_CRED_FILE "AutoEQLinkSession.v2"

/// Sender (extension side). Performs loopback handshake on a private non-realtime queue;
/// discards buffered samples on disconnect and drops pushes while unauthenticated.
@interface MDPLinkSender : NSObject
@property (class, readonly) MDPLinkSender *shared;
/// YES only after the mutual handshake succeeded and while the peer connection is alive.
@property (nonatomic, readonly) BOOL connected;
@property (nonatomic, readonly) uint64_t sentFrames;
/// A short-lived file identity for discovery only. Never a substitute for authentication.
@property (class, nonatomic, readonly) uint64_t advertisedSessionID;
- (void)startForSession:(uint64_t)sessionID NS_SWIFT_NAME(start(sessionID:));
- (void)stop;
/// Realtime-safe: lock-free ring write only (dropped immediately if not authenticated).
- (void)pushInterleaved:(const float *)samples frames:(uint32_t)frames channels:(uint32_t)channels;
@end

/// Receiver (main app side).
@interface MDPLinkReceiver : NSObject
@property (class, readonly) MDPLinkReceiver *shared;
@property (nonatomic, readonly) BOOL listening;
/// YES only for an authenticated peer. UI can use this to detect connect/auth failure.
@property (nonatomic, readonly) BOOL hasPeer;
@property (nonatomic, readonly) uint64_t receivedFrames;
/// Frames actually consumed by the render source, excluding prebuffer waits and zero fill.
@property (nonatomic, readonly) uint64_t consumedFrames;
/// Call from the validated route monitor, never from the audio callback.
- (void)renewAdvertisement;
@property (nonatomic, readonly) uint32_t bufferedFrames;
@property (class, nonatomic, readonly) uint32_t targetFrames;
/// Binds first, then publishes fresh credentials. Returns NO (and stays closed) on any failure.
- (BOOL)start;
/// Mutes immediately, closes sockets, invalidates and deletes the credentials.
- (void)stop;
/// Realtime-safe (lock-free, no allocation). Prebuffers to targetFrames on startup/reconnect/
/// underrun, preserves L/R channel pairing, and outputs silence whenever disconnected or priming.
- (uint32_t)readInterleaved:(float *)out frames:(uint32_t)frames;
@end

NS_ASSUME_NONNULL_END
