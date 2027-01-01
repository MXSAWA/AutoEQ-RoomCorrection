//  verify-transport.m  (AutoEQ)
//  Offline macOS CLI integration test for Shared/LocalLink.m.
//  Verifies authenticated loopback handshake, rejection of unauthorized clients, stereo
//  channel/amplitude/phase integrity, startup prebuffering, silence after disconnect, and
//  credential deletion on stop. Does NOT access any real audio hardware or iOS device code.
//
//  Structure: the test body is a static function that reports failure by returning a distinct
//  non-zero code (no goto, so no jump across ARC block lifetimes). main() owns the mkdtemp
//  directory and unconditionally stops sender/receiver and removes the credential/tmp dir.
//  C arrays are never captured by blocks; only pointers/objects/scalars are.

#import <TargetConditionals.h>
#if !TARGET_OS_OSX || !defined(AUTOEQ_LINK_TEST)
#error "verify-transport.m is for macOS offline CLI testing only (-DAUTOEQ_LINK_TEST)."
#endif

#import <Foundation/Foundation.h>
#import "Shared/LocalLink.h"
#import <arpa/inet.h>
#import <errno.h>
#import <limits.h>
#import <math.h>
#import <netinet/in.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/time.h>
#import <time.h>
#import <unistd.h>

#define BLOCK_FRAMES 512u

static uint64_t MonoNs(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static BOOL WaitUntil(uint64_t timeoutMs, BOOL (^condition)(void)) {
    uint64_t deadline = MonoNs() + timeoutMs * NSEC_PER_MSEC;
    while (MonoNs() < deadline) {
        if (condition()) return YES;
        usleep(10000);
    }
    return condition();
}

static BOOL BufferIsExactSilence(const float *buf, uint32_t sampleCount) {
    for (uint32_t i = 0; i < sampleCount; i++) {
        if (buf[i] != 0.0f) return NO;
    }
    return YES;
}

static void FillSentinel(float *buf, uint32_t sampleCount, float value) {
    for (uint32_t i = 0; i < sampleCount; i++) buf[i] = value;
}

static float ExpectedL(uint32_t idx) { return ((idx % 8u) == 0u) ? 0.30f : 0.25f; }
static float ExpectedR(uint32_t idx) { return ((idx % 8u) == 4u) ? -0.55f : -0.50f; }

/// Deterministic non-musical stereo sequence (frame index -> L/R):
///   L: +0.25 baseline, +0.30 pulse when idx%8==0;  R: -0.50 baseline, -0.55 pulse when idx%8==4.
static void FillTestSequence(float *interleaved, uint32_t startFrame, uint32_t frames) {
    for (uint32_t i = 0; i < frames; i++) {
        interleaved[(size_t)i * 2 + 0] = ExpectedL(startFrame + i);
        interleaved[(size_t)i * 2 + 1] = ExpectedR(startFrame + i);
    }
}

/// Connects with a bogus credential. The receiver must close without sending its credential.
static BOOL UnauthorizedClientRejected(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;

    struct timeval tv = { 2, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_len = sizeof(addr);
    addr.sin_family = AF_INET;
    addr.sin_port = htons(MDP_LINK_PORT);
    if (inet_pton(AF_INET, MDP_LINK_HOST, &addr.sin_addr) != 1 ||
        connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return NO;
    }

    uint8_t bogus[32];
    memset(bogus, 0xA5, sizeof(bogus));
    if (send(fd, bogus, sizeof(bogus), 0) != (ssize_t)sizeof(bogus)) {
        close(fd);
        return NO;
    }

    uint8_t reply[32];
    ssize_t got = recv(fd, reply, sizeof(reply), 0);
    close(fd);
    return got <= 0;   // closed (0) or reset; never 32 bytes of server credential
}

#define FAIL(code, fmt, ...)                                                  \
    do {                                                                      \
        fprintf(stderr, "FAIL[%d]: " fmt "\n", (code), ##__VA_ARGS__);        \
        return (code);                                                        \
    } while (0)

/// Returns 0 on success, otherwise a distinct failure code. credPath is a caller-owned C string
/// that outlives this call; it is only ever passed to blocks as a plain pointer value.
static int RunTransportTest(const char *credPath) {
    struct stat st;
    MDPLinkReceiver *receiver = [MDPLinkReceiver shared];
    MDPLinkSender *sender = [MDPLinkSender shared];
    const char *credPathPtr = credPath;

    if (MDPLinkSender.advertisedSessionID || lstat(credPathPtr, &st) == 0) {
        FAIL(10, "credential file existed before receiver start");
    }

    // 1. Publish two 32-byte credentials followed by an independent session identifier.
    if (![receiver start]) {
        FAIL(11, "receiver failed to start on %s:%d", MDP_LINK_HOST, MDP_LINK_PORT);
    }
    if (!receiver.listening) {
        FAIL(12, "receiver.listening is NO after start");
    }
    if (lstat(credPathPtr, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size != 64 + sizeof(uint64_t)) {
        FAIL(13, "credential file missing or wrong size after receiver start");
    }
    if ((st.st_mode & 0077) != 0) {
        FAIL(14, "credential file permissions too open: %o", (unsigned)(st.st_mode & 0777));
    }

    const uint64_t firstSession = MDPLinkSender.advertisedSessionID;
    if (!firstSession) FAIL(16, "live receiver was not discoverable");
    struct timeval old[2] = {{.tv_sec = time(NULL) - 30}, {.tv_sec = time(NULL) - 30}};
    if (utimes(credPathPtr, old) || MDPLinkSender.advertisedSessionID != 0) {
        FAIL(17, "abandoned lease still discoverable");
    }
    [receiver renewAdvertisement];
    if (!WaitUntil(2000, ^BOOL { return MDPLinkSender.advertisedSessionID == firstSession; })) {
        FAIL(18, "renewal changed or failed to refresh the active lease");
    }

    float outBuf[BLOCK_FRAMES * 2];
    FillSentinel(outBuf, BLOCK_FRAMES * 2, 0.77f);
    uint32_t preAuth = [receiver readInterleaved:outBuf frames:BLOCK_FRAMES];
    if (preAuth != 0 || !BufferIsExactSilence(outBuf, BLOCK_FRAMES * 2)) {
        FAIL(15, "expected silence before peer authentication (got %u frames)", preAuth);
    }

    // 2. Permission isolation: wrong credential must be rejected and never authenticate.
    if (!UnauthorizedClientRejected()) {
        FAIL(20, "unauthorized client was not rejected by receiver handshake");
    }
    if (receiver.hasPeer) {
        FAIL(21, "receiver.hasPeer became YES after rejected client");
    }

    // 3. Real sender performs the mutual handshake (async on both sides).
    [sender startForSession:firstSession];
    BOOL authed = WaitUntil(4000, ^BOOL {
        return sender.connected && receiver.hasPeer;
    });
    if (!authed) {
        FAIL(30, "timeout waiting for authenticated handshake (sender=%d receiver=%d)",
             (int)sender.connected, (int)receiver.hasPeer);
    }

    // 4. Startup prebuffer: audio below targetFrames must stay silent.
    const uint32_t targetFrames = [MDPLinkReceiver targetFrames];
    if (targetFrames < 1024 || targetFrames > 8192) {
        FAIL(31, "unexpected targetFrames=%u", targetFrames);
    }

    // Push in BLOCK_FRAMES batches. Total is target + 256, i.e. below the receiver's
    // "maxLead" (target + one read block), so no leading frames are discarded and every
    // sample read back can be compared against the known sequence from frame 0.
    const uint32_t totalPushFrames = targetFrames + 256u;
    float txChunk[BLOCK_FRAMES * 2];

    FillTestSequence(txChunk, 0, BLOCK_FRAMES);
    [sender pushInterleaved:txChunk frames:BLOCK_FRAMES channels:2];
    BOOL gotFirst = WaitUntil(3000, ^BOOL {
        return receiver.receivedFrames >= BLOCK_FRAMES;
    });
    if (!gotFirst) {
        FAIL(32, "timeout waiting for first %u frames (received=%llu)",
             BLOCK_FRAMES, (unsigned long long)receiver.receivedFrames);
    }
    FillSentinel(outBuf, BLOCK_FRAMES * 2, 0.91f);
    uint32_t priming = [receiver readInterleaved:outBuf frames:256];
    if (priming != 0 || !BufferIsExactSilence(outBuf, 256 * 2)) {
        FAIL(33, "expected priming silence at %u buffered (< target %u), got %u frames",
             receiver.bufferedFrames, targetFrames, priming);
    }

    for (uint32_t offset = BLOCK_FRAMES; offset < totalPushFrames; offset += BLOCK_FRAMES) {
        uint32_t batch = totalPushFrames - offset;
        if (batch > BLOCK_FRAMES) batch = BLOCK_FRAMES;
        FillTestSequence(txChunk, offset, batch);
        [sender pushInterleaved:txChunk frames:batch channels:2];
    }

    BOOL primed = WaitUntil(4000, ^BOOL {
        return receiver.receivedFrames >= totalPushFrames && receiver.bufferedFrames >= targetFrames;
    });
    if (!primed) {
        FAIL(34, "timeout waiting for prebuffer (received=%llu buffered=%u target=%u)",
             (unsigned long long)receiver.receivedFrames, receiver.bufferedFrames, targetFrames);
    }
    if (receiver.receivedFrames != totalPushFrames) {
        FAIL(35, "receivedFrames=%llu != pushed=%u (unexpected loss/duplication)",
             (unsigned long long)receiver.receivedFrames, totalPushFrames);
    }

    if (receiver.consumedFrames != 0) FAIL(35, "prebuffer counted as playback");
    // 5. Read targetFrames frames in blocks; compare every sample, phase, and amplitude.
    const uint32_t readBlocks = targetFrames / BLOCK_FRAMES;
    const uint32_t totalReadFrames = readBlocks * BLOCK_FRAMES;
    if (readBlocks == 0 || totalReadFrames > totalPushFrames) {
        FAIL(36, "bad read plan (blocks=%u)", readBlocks);
    }
    double sumL2 = 0.0, sumR2 = 0.0;
    float maxAbsL = 0.0f, maxAbsR = 0.0f;
    uint32_t lPulses = 0, rPulses = 0;

    for (uint32_t b = 0; b < readBlocks; b++) {
        FillSentinel(outBuf, BLOCK_FRAMES * 2, 0.0f);
        uint32_t got = [receiver readInterleaved:outBuf frames:BLOCK_FRAMES];
        if (got != BLOCK_FRAMES) {
            FAIL(40, "block %u returned %u frames (expected %u)", b, got, BLOCK_FRAMES);
        }
        for (uint32_t i = 0; i < BLOCK_FRAMES; i++) {
            uint32_t g = b * BLOCK_FRAMES + i;
            float l = outBuf[(size_t)i * 2 + 0];
            float r = outBuf[(size_t)i * 2 + 1];
            if (!isfinite(l) || !isfinite(r)) {
                FAIL(41, "non-finite sample at frame %u", g);
            }
            if (fabsf(l - ExpectedL(g)) > 1e-6f) {
                FAIL(42, "L mismatch at frame %u: got %f expected %f", g, l, ExpectedL(g));
            }
            if (fabsf(r - ExpectedR(g)) > 1e-6f) {
                FAIL(43, "R mismatch at frame %u: got %f expected %f", g, r, ExpectedR(g));
            }
            if (l - r < 0.74f) {
                FAIL(44, "stereo separation violated at frame %u (L=%f R=%f)", g, l, r);
            }
            if ((g % 8u) == 0u && fabsf(l - 0.30f) < 1e-6f) lPulses++;
            if ((g % 8u) == 4u && fabsf(r + 0.55f) < 1e-6f) rPulses++;
            sumL2 += (double)l * (double)l;
            sumR2 += (double)r * (double)r;
            if (fabsf(l) > maxAbsL) maxAbsL = fabsf(l);
            if (fabsf(r) > maxAbsR) maxAbsR = fabsf(r);
        }
    }

    if (receiver.consumedFrames != totalReadFrames) FAIL(47, "consumed frame count mismatch");
    const uint32_t expectedPulses = totalReadFrames / 8u;
    if (lPulses != expectedPulses || rPulses != expectedPulses) {
        FAIL(45, "pulse count mismatch (L=%u R=%u expected=%u)", lPulses, rPulses, expectedPulses);
    }
    double rmsL = sqrt(sumL2 / (double)totalReadFrames);
    double rmsR = sqrt(sumR2 / (double)totalReadFrames);
    double expRmsL = sqrt((7.0 * 0.25 * 0.25 + 0.30 * 0.30) / 8.0);
    double expRmsR = sqrt((7.0 * 0.50 * 0.50 + 0.55 * 0.55) / 8.0);
    if (fabs(rmsL - expRmsL) > 1e-3 || fabs(rmsR - expRmsR) > 1e-3) {
        FAIL(46, "RMS mismatch (L=%.5f exp=%.5f, R=%.5f exp=%.5f)", rmsL, expRmsL, rmsR, expRmsR);
    }
    if (fabsf(maxAbsL - 0.30f) > 1e-5f || fabsf(maxAbsR - 0.55f) > 1e-5f) {
        FAIL(47, "peak mismatch (L=%.5f R=%.5f)", maxAbsL, maxAbsR);
    }
    if (sender.sentFrames < totalPushFrames) {
        FAIL(48, "sender.sentFrames=%llu < pushed=%u",
             (unsigned long long)sender.sentFrames, totalPushFrames);
    }

    // 6. Business disconnect: receiver must go silent and drop stale audio.
    [sender stop];
    BOOL disconnected = WaitUntil(3000, ^BOOL {
        return !sender.connected && !receiver.hasPeer;
    });
    if (!disconnected) {
        FAIL(50, "timeout waiting for disconnect (sender=%d receiver=%d)",
             (int)sender.connected, (int)receiver.hasPeer);
    }
    if (receiver.bufferedFrames != 0) {
        FAIL(51, "bufferedFrames=%u after disconnect", receiver.bufferedFrames);
    }
    FillSentinel(outBuf, BLOCK_FRAMES * 2, 0.88f);
    uint32_t postDisc = [receiver readInterleaved:outBuf frames:BLOCK_FRAMES];
    if (postDisc != 0 || !BufferIsExactSilence(outBuf, BLOCK_FRAMES * 2)) {
        FAIL(52, "expected silence after disconnect (got %u frames)", postDisc);
    }

    FillTestSequence(txChunk, 0, BLOCK_FRAMES);
    [sender pushInterleaved:txChunk frames:BLOCK_FRAMES channels:2];   // must be dropped
    usleep(100000);
    FillSentinel(outBuf, BLOCK_FRAMES * 2, 0.66f);
    uint32_t afterDrop = [receiver readInterleaved:outBuf frames:BLOCK_FRAMES];
    if (receiver.hasPeer || afterDrop != 0 || !BufferIsExactSilence(outBuf, BLOCK_FRAMES * 2)) {
        FAIL(53, "stopped sender unexpectedly delivered audio");
    }

    // 7. Receiver stop: immediate silence, listener closed, credential file deleted.
    if (lstat(credPathPtr, &st) != 0) {
        FAIL(60, "credential file vanished before receiver stop");
    }
    [receiver stop];
    FillSentinel(outBuf, BLOCK_FRAMES * 2, 0.55f);
    uint32_t postStop = [receiver readInterleaved:outBuf frames:BLOCK_FRAMES];
    if (postStop != 0 || !BufferIsExactSilence(outBuf, BLOCK_FRAMES * 2)) {
        FAIL(61, "expected immediate silence after receiver stop (got %u frames)", postStop);
    }
    BOOL cleaned = WaitUntil(3000, ^BOOL {
        struct stat s2;
        return !receiver.listening && lstat(credPathPtr, &s2) != 0 && errno == ENOENT;
    });
    if (!cleaned) {
        FAIL(62, "receiver did not stop or delete the temporary credential file");
    }

    if (MDPLinkSender.advertisedSessionID) FAIL(63, "stopped receiver still discoverable");
    if (![receiver start]) FAIL(64, "could not restart receiver");
    uint64_t nextSession = MDPLinkSender.advertisedSessionID;
    if (!nextSession || nextSession == firstSession || receiver.consumedFrames) {
        FAIL(65, "restart did not create an independent session");
    }
    [sender startForSession:firstSession];
    if (WaitUntil(450, ^BOOL { return sender.connected || receiver.hasPeer; })) {
        FAIL(66, "stale route selection connected to a new receiver");
    }
    [sender stop];
    [sender startForSession:nextSession];
    if (!WaitUntil(4000, ^BOOL { return sender.connected && receiver.hasPeer; })) {
        FAIL(67, "new selection could not connect to restarted receiver");
    }
    [sender stop];
    [receiver stop];
    if (!WaitUntil(3000, ^BOOL { return !receiver.listening && !MDPLinkSender.advertisedSessionID; })) {
        FAIL(68, "restarted lease was not cleaned up");
    }
    printf("PASS: LocalLink offline transport verified (2ch, prebuffer=%u, frames=%u, "
           "rmsL=%.4f, rmsR=%.4f, unauthorized-rejected=ok, disconnect-silence=ok, cred-cleanup=ok, lease-expiry=ok, stale-selection=blocked, render-count=ok)\n",
           targetFrames, totalReadFrames, rmsL, rmsR);
    return 0;
}

int main(void) {
    int code = 0;
    @autoreleasepool {
        char tmpDir[PATH_MAX];
        char credPath[PATH_MAX];
        tmpDir[0] = '\0';
        credPath[0] = '\0';

        NSString *tpl = [NSTemporaryDirectory()
            stringByAppendingPathComponent:@"autoeq-link-verify.XXXXXX"];
        const char *tplC = tpl.fileSystemRepresentation;
        if (!tplC || strlen(tplC) >= sizeof(tmpDir)) {
            fprintf(stderr, "FAIL[1]: temporary directory template invalid\n");
            return 1;
        }
        strlcpy(tmpDir, tplC, sizeof(tmpDir));
        if (!mkdtemp(tmpDir)) {
            fprintf(stderr, "FAIL[2]: mkdtemp failed errno=%d\n", errno);
            return 2;
        }
        chmod(tmpDir, 0700);

        int n = snprintf(credPath, sizeof(credPath), "%s/%s", tmpDir, MDP_LINK_CRED_FILE);
        if (n <= 0 || (size_t)n >= sizeof(credPath)) {
            fprintf(stderr, "FAIL[3]: credential path overflow\n");
            code = 3;
        } else if (setenv("AUTOEQ_LINK_TEST_DIR", tmpDir, 1) != 0) {
            fprintf(stderr, "FAIL[4]: setenv failed errno=%d\n", errno);
            code = 4;
        } else {
            code = RunTransportTest(credPath);
        }

        // Unconditional cleanup of everything created above.
        MDPLinkSender *sender = [MDPLinkSender shared];
        MDPLinkReceiver *receiver = [MDPLinkReceiver shared];
        [sender stop];
        [receiver stop];
        (void)WaitUntil(1000, ^BOOL { return !receiver.listening && !sender.connected; });
        unlink(credPath);
        rmdir(tmpDir);
    }
    return code;
}
