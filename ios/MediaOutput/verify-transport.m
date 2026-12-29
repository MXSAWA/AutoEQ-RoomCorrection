//  verify-transport.m  (AutoEQ)
//  Offline macOS CLI integration test for Shared/LocalLink.m.
//  Verifies authenticated loopback handshake, stereo channel & amplitude integrity,
//  startup prebuffering, silence after disconnect, and credential deletion on stop.
//  Does NOT access any real audio hardware or execute iOS device code.

#import <TargetConditionals.h>
#if !TARGET_OS_OSX || !defined(AUTOEQ_LINK_TEST)
#error "verify-transport.m is for macOS offline CLI testing only (-DAUTOEQ_LINK_TEST)."
#endif

#import <Foundation/Foundation.h>
#import "Shared/LocalLink.h"
#import <arpa/inet.h>
#import <errno.h>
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
    for (uint32_t i = 0; i < sampleCount; i++) {
        buf[i] = value;
    }
}

/// Deterministic non-musical stereo sequence:
///   L: +0.25f baseline, +0.30f pulse when (frameIndex % 8 == 0)
///   R: -0.50f baseline, -0.55f pulse when (frameIndex % 8 == 4)
static void FillTestSequence(float *interleaved, uint32_t startFrame, uint32_t frames) {
    for (uint32_t i = 0; i < frames; i++) {
        uint32_t idx = startFrame + i;
        interleaved[(size_t)i * 2 + 0] = ((idx % 8u) == 0u) ? 0.30f : 0.25f;
        interleaved[(size_t)i * 2 + 1] = ((idx % 8u) == 4u) ? -0.55f : -0.50f;
    }
}

static BOOL CheckUnauthorizedClientRejected(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;

    struct timeval tv = { 1, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_len = sizeof(addr);
    addr.sin_family = AF_INET;
    addr.sin_port = htons(MDP_LINK_PORT);
    inet_pton(AF_INET, MDP_LINK_HOST, &addr.sin_addr);

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return NO;
    }

    uint8_t bogus[32];
    memset(bogus, 0xA5, sizeof(bogus));
    ssize_t sent = send(fd, bogus, sizeof(bogus), 0);
    if (sent != (ssize_t)sizeof(bogus)) {
        close(fd);
        return NO;
    }

    uint8_t reply[32];
    ssize_t got = recv(fd, reply, sizeof(reply), 0);
    close(fd);
    // Receiver must close the socket without returning server credential bytes.
    return (got <= 0);
}

#define FAIL(fmt, ...)                                                        \
    do {                                                                      \
        fprintf(stderr, "FAIL: " fmt "\n", ##__VA_ARGS__);                    \
        exitCode = 1;                                                         \
        goto cleanup;                                                         \
    } while (0)

int main(void) {
    int exitCode = 0;
    char tmpDirBuf[PATH_MAX];
    char credPath[PATH_MAX];
    BOOL tmpDirCreated = NO;

    @autoreleasepool {
        NSString *baseTmp = NSTemporaryDirectory();
        NSString *tpl = [baseTmp stringByAppendingPathComponent:@"autoeq-link-verify.XXXXXX"];
        const char *tplCStr = tpl.fileSystemRepresentation;
        if (!tplCStr || strlen(tplCStr) >= sizeof(tmpDirBuf)) {
            fprintf(stderr, "FAIL: temporary directory template path too long\n");
            return 1;
        }
        strlcpy(tmpDirBuf, tplCStr, sizeof(tmpDirBuf));
        if (!mkdtemp(tmpDirBuf)) {
            fprintf(stderr, "FAIL: mkdtemp failed errno=%d\n", errno);
            return 1;
        }
        chmod(tmpDirBuf, 0700);
        tmpDirCreated = YES;

        if (setenv("AUTOEQ_LINK_TEST_DIR", tmpDirBuf, 1) != 0) {
            FAIL("setenv AUTOEQ_LINK_TEST_DIR failed errno=%d", errno);
        }

        int pathLen = snprintf(credPath, sizeof(credPath), "%s/%s", tmpDirBuf, MDP_LINK_CRED_FILE);
        if (pathLen <= 0 || (size_t)pathLen >= sizeof(credPath)) {
            FAIL("credential path overflow");
        }

        struct stat st;
        if (lstat(credPath, &st) == 0) {
            FAIL("credential file unexpectedly existed before receiver start");
        }

        MDPLinkReceiver *receiver = [MDPLinkReceiver shared];
        MDPLinkSender *sender = [MDPLinkSender shared];

        // 1. Start receiver and verify loopback listen + private 64-byte credential file.
        if (![receiver start]) {
            FAIL("receiver failed to start on %s:%d", MDP_LINK_HOST, MDP_LINK_PORT);
        }
        if (!receiver.listening) {
            FAIL("receiver.listening is NO after start");
        }
        if (lstat(credPath, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size != 64) {
            FAIL("credential file missing or wrong size after receiver start");
        }

        // Unauthenticated state must output exact silence.
        float outBuf[512 * 2];
        FillSentinel(outBuf, 512 * 2, 0.77f);
        uint32_t preAuthFrames = [receiver readInterleaved:outBuf frames:512];
        if (preAuthFrames != 0 || !BufferIsExactSilence(outBuf, 512 * 2)) {
            FAIL("expected silence before peer authentication (got %u frames)", preAuthFrames);
        }

        // 2. Verify unauthorized client with invalid credential is rejected.
        if (!CheckUnauthorizedClientRejected()) {
            FAIL("unauthorized client was not rejected by receiver handshake");
        }
        if (receiver.hasPeer) {
            FAIL("receiver.hasPeer became YES after rejected client");
        }

        // 3. Start sender and wait for mutual authenticated loopback handshake.
        [sender start];
        BOOL authed = WaitUntil(3000, ^BOOL {
            return sender.connected && receiver.hasPeer;
        });
        if (!authed) {
            FAIL("timeout waiting for authenticated loopback handshake (sender=%d receiver=%d)",
                 (int)sender.connected, (int)receiver.hasPeer);
        }

        // 4. Verify startup prebuffering: below targetFrames must remain priming & silent.
        uint32_t targetFrames = [MDPLinkReceiver targetFrames];
        if (targetFrames < 1024) {
            FAIL("unexpected targetFrames=%u", targetFrames);
        }

        const uint32_t initialFrames = 512;
        float txChunk[512 * 2];
        FillTestSequence(txChunk, 0, initialFrames);
        [sender pushInterleaved:txChunk frames:initialFrames channels:2];

        BOOL gotInitial = WaitUntil(2000, ^BOOL {
            return receiver.receivedFrames >= initialFrames;
        });
        if (!gotInitial) {
            FAIL("timeout waiting for initial %u frames (received=%llu)",
                 initialFrames, (unsigned long long)receiver.receivedFrames);
        }

        FillSentinel(outBuf, 512 * 2, 0.91f);
        uint32_t primingFrames = [receiver readInterleaved:outBuf frames:256];
        if (primingFrames != 0 || !BufferIsExactSilence(outBuf, 256 * 2)) {
            FAIL("expected priming silence while buffered (%u) < targetFrames (%u), got %u frames",
                 receiver.bufferedFrames, targetFrames, primingFrames);
        }

        // 5. Push enough known stereo frames to exceed targetFrames (2048 + 512 = 2560).
        const uint32_t totalPushFrames = targetFrames + 512;
        for (uint32_t offset = initialFrames; offset < totalPushFrames; offset += 512) {
            uint32_t batch = totalPushFrames - offset;
            if (batch > 512) batch = 512;
            FillTestSequence(txChunk, offset, batch);
            [sender pushInterleaved:txChunk frames:batch channels:2];
        }

        BOOL primed = WaitUntil(3000, ^BOOL {
            return receiver.receivedFrames >= totalPushFrames &&
                   receiver.bufferedFrames >= targetFrames;
        });
        if (!primed) {
            FAIL("timeout waiting for prebuffer threshold (received=%llu buffered=%u target=%u)",
                 (unsigned long long)receiver.receivedFrames, receiver.bufferedFrames, targetFrames);
        }

        // 6. Read 2048 stereo frames (4 x 512) and validate channel pairing, pulses, and amplitude.
        const uint32_t readBlocks = 4;
        const uint32_t blockFrames = 512;
        const uint32_t totalReadFrames = readBlocks * blockFrames;
        uint32_t lPulseCount = 0;
        uint32_t rPulseCount = 0;
        int lPhase = -1;
        double sumL2 = 0.0;
        double sumR2 = 0.0;
        float maxAbsL = 0.0f;
        float maxAbsR = 0.0f;

        for (uint32_t b = 0; b < readBlocks; b++) {
            FillSentinel(outBuf, blockFrames * 2, 0.0f);
            uint32_t got = [receiver readInterleaved:outBuf frames:blockFrames];
            if (got != blockFrames) {
                FAIL("block %u returned %u frames (expected %u)", b, got, blockFrames);
            }
            for (uint32_t i = 0; i < blockFrames; i++) {
                uint32_t globalFrame = b * blockFrames + i;
                float l = outBuf[(size_t)i * 2 + 0];
                float r = outBuf[(size_t)i * 2 + 1];
                if (!isfinite(l) || !isfinite(r)) {
                    FAIL("non-finite sample at frame %u (L=%f R=%f)", globalFrame, l, r);
                }

                BOOL isLPulse = (fabsf(l - 0.30f) < 1e-4f);
                BOOL isLBase  = (fabsf(l - 0.25f) < 1e-4f);
                BOOL isRPulse = (fabsf(r - (-0.55f)) < 1e-4f);
                BOOL isRBase  = (fabsf(r - (-0.50f)) < 1e-4f);

                if (!isLPulse && !isLBase) {
                    FAIL("unexpected L amplitude at frame %u: %f", globalFrame, l);
                }
                if (!isRPulse && !isRBase) {
                    FAIL("unexpected R amplitude at frame %u: %f", globalFrame, r);
                }
                if ((l - r) < 0.74f) {
                    FAIL("stereo channel separation violated at frame %u (L=%f R=%f)", globalFrame, l, r);
                }

                if (isLPulse) {
                    lPulseCount++;
                    int phase = (int)(globalFrame % 8u);
                    if (lPhase < 0) lPhase = phase;
                    else if (phase != lPhase) {
                        FAIL("L pulse phase drift at frame %u (got %d expected %d)", globalFrame, phase, lPhase);
                    }
                }
                if (isRPulse) {
                    rPulseCount++;
                    if (lPhase >= 0) {
                        int expectedRPhase = (lPhase + 4) % 8;
                        int actualRPhase = (int)(globalFrame % 8u);
                        if (actualRPhase != expectedRPhase) {
                            FAIL("R pulse phase mismatch at frame %u (got %d expected %d)",
                                 globalFrame, actualRPhase, expectedRPhase);
                        }
                    }
                }

                sumL2 += (double)l * (double)l;
                sumR2 += (double)r * (double)r;
                if (fabsf(l) > maxAbsL) maxAbsL = fabsf(l);
                if (fabsf(r) > maxAbsR) maxAbsR = fabsf(r);
            }
        }

        uint32_t expectedPulses = totalReadFrames / 8u;
        if (lPulseCount != expectedPulses || rPulseCount != expectedPulses) {
            FAIL("pulse count mismatch (L=%u R=%u expected=%u)",
                 lPulseCount, rPulseCount, expectedPulses);
        }

        double rmsL = sqrt(sumL2 / (double)totalReadFrames);
        double rmsR = sqrt(sumR2 / (double)totalReadFrames);
        double expRmsL = sqrt((7.0 * 0.25 * 0.25 + 1.0 * 0.30 * 0.30) / 8.0);
        double expRmsR = sqrt((7.0 * 0.50 * 0.50 + 1.0 * 0.55 * 0.55) / 8.0);
        if (fabs(rmsL - expRmsL) > 1e-3 || fabs(rmsR - expRmsR) > 1e-3) {
            FAIL("RMS amplitude mismatch (L=%.5f exp=%.5f, R=%.5f exp=%.5f)",
                 rmsL, expRmsL, rmsR, expRmsR);
        }
        if (fabsf(maxAbsL - 0.30f) > 1e-4f || fabsf(maxAbsR - 0.55f) > 1e-4f) {
            FAIL("peak amplitude mismatch (L=%.5f R=%.5f)", maxAbsL, maxAbsR);
        }
        if (sender.sentFrames < totalPushFrames) {
            FAIL("sender.sentFrames=%llu < pushed=%u",
                 (unsigned long long)sender.sentFrames, totalPushFrames);
        }

        // 7. Disconnect sender and verify receiver immediately mutes and discards stale audio.
        [sender stop];
        BOOL disconnected = WaitUntil(2000, ^BOOL {
            return !sender.connected && !receiver.hasPeer;
        });
        if (!disconnected) {
            FAIL("timeout waiting for disconnect (sender=%d receiver=%d)",
                 (int)sender.connected, (int)receiver.hasPeer);
        }
        if (receiver.bufferedFrames != 0) {
            FAIL("bufferedFrames=%u non-zero after disconnect", receiver.bufferedFrames);
        }

        FillSentinel(outBuf, 512 * 2, 0.88f);
        uint32_t postDiscFrames = [receiver readInterleaved:outBuf frames:512];
        if (postDiscFrames != 0 || !BufferIsExactSilence(outBuf, 512 * 2)) {
            FAIL("expected silence after sender disconnect (got %u frames)", postDiscFrames);
        }

        // Pushing while stopped must be ignored and keep receiver silent.
        FillTestSequence(txChunk, 0, 512);
        [sender pushInterleaved:txChunk frames:512 channels:2];
        usleep(50000);
        FillSentinel(outBuf, 512 * 2, 0.66f);
        uint32_t afterDroppedPush = [receiver readInterleaved:outBuf frames:512];
        if (receiver.hasPeer || afterDroppedPush != 0 || !BufferIsExactSilence(outBuf, 512 * 2)) {
            FAIL("stopped sender unexpectedly delivered audio");
        }

        // 8. Stop receiver and verify immediate silence + temporary credential deletion.
        if (lstat(credPath, &st) != 0) {
            FAIL("credential file vanished before receiver stop");
        }
        [receiver stop];

        FillSentinel(outBuf, 512 * 2, 0.55f);
        uint32_t postStopFrames = [receiver readInterleaved:outBuf frames:512];
        if (postStopFrames != 0 || !BufferIsExactSilence(outBuf, 512 * 2)) {
            FAIL("expected immediate silence after receiver stop (got %u frames)", postStopFrames);
        }

        BOOL cleaned = WaitUntil(2000, ^BOOL {
            struct stat checkSt;
            return !receiver.listening && (lstat(credPath, &checkSt) != 0 && errno == ENOENT);
        });
        if (!cleaned) {
            FAIL("receiver did not stop or delete temporary credential file");
        }

        printf("PASS: LocalLink offline transport verified (2ch stereo, prebuffer=%u, "
               "frames=%u, rmsL=%.4f, rmsR=%.4f, disconnect-silence=ok, cred-cleanup=ok)\n",
               targetFrames, totalReadFrames, rmsL, rmsR);

    cleanup:
        [sender stop];
        [receiver stop];
        (void)WaitUntil(500, ^BOOL { return !receiver.listening && !sender.connected; });
        if (tmpDirCreated) {
            unlink(credPath);
            rmdir(tmpDirBuf);
        }
    }

    return exitCode;
}
