//  LocalLink.m  (AutoEQ) -- see LocalLink.h for the security model and provenance (MIT-0).

#import "LocalLink.h"
#import <TargetConditionals.h>
#import <Security/Security.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/time.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <fcntl.h>
#import <poll.h>
#import <errno.h>
#import <math.h>
#import <string.h>
#import <stdlib.h>
#import <os/log.h>
#import <stdatomic.h>
#import <stdbool.h>
#import <time.h>

static os_log_t MDPLinkLog(void) {
    static os_log_t l;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ l = os_log_create("com.mxsawa.AutoEQMobile.mde", "link"); });
    return l;
}

// ---- wire format ----
#define MDP_LINK_MAGIC       0x31304c514541544full  // chunk marker
#define MDP_LINK_HDR_BYTES   12
#define MDP_LINK_MAX_SAMPLES 4096          // per chunk, always even (stereo)
#define MDP_LINK_CHUNK_BYTES (MDP_LINK_HDR_BYTES + MDP_LINK_MAX_SAMPLES * sizeof(float))
#define MDP_CRED_BYTES       32
#define MDP_CRED_FILE_BYTES  (MDP_CRED_BYTES * 2)
#define MDP_HANDSHAKE_NS     (450ull * NSEC_PER_MSEC)   // total budget per handshake
#define MDP_SOCK_TIMEO_MS    80                          // per recv/send step
#define MDP_RETRY_NS         (150ull * NSEC_PER_MSEC)    // sender back-off after a failure
#define MDP_SAMPLE_LIMIT     16.0f

static uint64_t NowNs(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static void SecureZero(void *p, size_t n) {
    volatile uint8_t *vp = (volatile uint8_t *)p;
    while (n--) *vp++ = 0;
}

static BOOL CtEqual(const uint8_t *a, const uint8_t *b, size_t n) {
    uint8_t d = 0;
    for (size_t i = 0; i < n; i++) d |= (uint8_t)(a[i] ^ b[i]);
    return d == 0;
}

static BOOL IsAllZero(const uint8_t *p, size_t n) {
    uint8_t acc = 0;
    for (size_t i = 0; i < n; i++) acc |= p[i];
    return acc == 0;
}

static BOOL CredsValid(const uint8_t *buf) {
    const uint8_t *c1 = buf;
    const uint8_t *c2 = buf + MDP_CRED_BYTES;
    return !IsAllZero(c1, MDP_CRED_BYTES) && !IsAllZero(c2, MDP_CRED_BYTES) && !CtEqual(c1, c2, MDP_CRED_BYTES);
}

static void ConfigureSocket(int fd) {
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));   // never raise SIGPIPE
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct timeval tv = { 0, MDP_SOCK_TIMEO_MS * 1000 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
}

static void SetNonBlocking(int fd, BOOL nb) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, nb ? (fl | O_NONBLOCK) : (fl & ~O_NONBLOCK));
}

/// Blocking (with per-step timeout) full read/write bounded by an absolute deadline and generation.
static BOOL IoFull(int fd, uint8_t *buf, size_t n, BOOL isWrite, uint64_t deadline,
                   const _Atomic uint64_t *genPtr, uint64_t expectedGen) {
    size_t off = 0;
    while (off < n) {
        if (genPtr && atomic_load_explicit(genPtr, memory_order_acquire) != expectedGen) return NO;
        if (NowNs() >= deadline) return NO;
        ssize_t r = isWrite ? send(fd, buf + off, n - off, 0) : recv(fd, buf + off, n - off, 0);
        if (r > 0) { off += (size_t)r; continue; }
        if (r == 0) return NO;
        if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
        return NO;
    }
    return YES;
}

static NSURL *_Nullable CredURL(void) {
#if TARGET_OS_OSX && defined(AUTOEQ_LINK_TEST)
    const char *envDir = getenv("AUTOEQ_LINK_TEST_DIR");
    if (envDir && envDir[0] == '/') {
        struct stat st;
        if (lstat(envDir, &st) == 0 && S_ISDIR(st.st_mode) && st.st_uid == getuid()) {
            NSString *dir = [[NSFileManager defaultManager]
                stringWithFileSystemRepresentation:envDir length:strlen(envDir)];
            if (dir.length > 0) {
                return [[NSURL fileURLWithPath:dir isDirectory:YES]
                    URLByAppendingPathComponent:@MDP_LINK_CRED_FILE];
            }
        }
        return nil;
    }
    static NSURL *fallbackURL = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *tpl = [NSTemporaryDirectory()
            stringByAppendingPathComponent:@"autoeq-link-test.XXXXXX"];
        char *buf = strdup(tpl.fileSystemRepresentation);
        if (buf) {
            char *made = mkdtemp(buf);
            if (made) {
                chmod(made, 0700);
                NSString *dir = [[NSFileManager defaultManager]
                    stringWithFileSystemRepresentation:made length:strlen(made)];
                if (dir.length > 0) {
                    fallbackURL = [[NSURL fileURLWithPath:dir isDirectory:YES]
                        URLByAppendingPathComponent:@MDP_LINK_CRED_FILE];
                }
            }
            free(buf);
        }
    });
    return fallbackURL;
#else
    NSURL *base = [[NSFileManager defaultManager]
        containerURLForSecurityApplicationGroupIdentifier:@MDP_LINK_APP_GROUP];
    return base ? [base URLByAppendingPathComponent:@MDP_LINK_CRED_FILE] : nil;
#endif
}

// Identify an atomically replaced session file without exposing any credential bytes.
// An abandoned file expires after a crash. Discovery never opens a socket or touches audio.
static uint64_t FreshSession(int fd) {
    // File birth time can change when modification time moves backwards. Use
    // an independent public nonce. Discovery never reads the handshake bytes.
    struct stat st;
    time_t now = time(NULL);
    uint64_t sessionID = 0;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_nlink != 1 ||
        st.st_size != MDP_CRED_FILE_BYTES + sizeof(sessionID) ||
        now < st.st_mtime || now - st.st_mtime > 6) return 0;
    ssize_t count;
    do {
        count = pread(fd, &sessionID, sizeof(sessionID), MDP_CRED_FILE_BYTES);
    } while (count < 0 && errno == EINTR);
    return count == sizeof(sessionID) ? sessionID : 0;
}

/// Read and check the lease on the very same descriptor, including on retries.
static BOOL ReadCredFile(uint8_t out[MDP_CRED_FILE_BYTES], uint64_t sessionID) {
    NSURL *u = CredURL();
    if (!u) return NO;
    const char *path = u.fileSystemRepresentation;
    if (!path || !path[0]) return NO;
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return NO;
    BOOL ok = NO;
    if (sessionID && FreshSession(fd) == sessionID) {
        size_t off = 0;
        while (off < MDP_CRED_FILE_BYTES) {
            ssize_t r = read(fd, out + off, MDP_CRED_FILE_BYTES - off);
            if (r > 0) { off += (size_t)r; continue; }
            if (r < 0 && errno == EINTR) continue;
            break;
        }
        ok = (off == MDP_CRED_FILE_BYTES) && CredsValid(out);
    }
    close(fd);
    if (!ok) SecureZero(out, MDP_CRED_FILE_BYTES);
    return ok;
}

static BOOL FillLoopbackSockaddr(struct sockaddr_in *a) {
    memset(a, 0, sizeof(*a));
    a->sin_len = sizeof(*a);
    a->sin_family = AF_INET;
    a->sin_port = htons(MDP_LINK_PORT);
    if (inet_pton(AF_INET, MDP_LINK_HOST, &a->sin_addr) != 1) return NO;
    return a->sin_addr.s_addr == htonl(INADDR_LOOPBACK);
}

// ================= Sender =================

#define SEND_RING_SAMPLES (48000 * 2 * 2)   // 2 s (even)

@implementation MDPLinkSender {
    int _fd;                       // only touched on _q; >= 0 only after authentication
    dispatch_queue_t _q;
    dispatch_source_t _timer;
    float *_ring;
    _Atomic uint64_t _w;
    uint64_t _r;                   // _q only; always even
    BOOL _running;                 // _q only
    uint64_t _selectedSession;
    uint64_t _activeGen;           // _q only
    uint64_t _nextTry;             // _q only
    uint8_t *_txBuf;
    size_t _txLen, _txOff;
    uint32_t _txSamples;
    _Atomic uint64_t _runGen;      // bumped on every start/stop to cancel in-flight handshakes
    _Atomic bool _wantRun;
    _Atomic bool _connected;
    _Atomic uint64_t _sent;
}

+ (MDPLinkSender *)shared {
    static MDPLinkSender *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[MDPLinkSender alloc] init]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _fd = -1;
        _q = dispatch_queue_create("com.mxsawa.AutoEQMobile.link.send", DISPATCH_QUEUE_SERIAL);
        _ring = calloc(SEND_RING_SAMPLES, sizeof(float));
        _txBuf = calloc(1, MDP_LINK_CHUNK_BYTES);
    }
    return self;
}

- (BOOL)connected { return atomic_load_explicit(&_connected, memory_order_acquire); }
- (uint64_t)sentFrames { return atomic_load_explicit(&_sent, memory_order_acquire); }

+ (uint64_t)advertisedSessionID {
    NSURL *u = CredURL();
    const char *path = u.fileSystemRepresentation;
    if (!path) return 0;
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return 0;
    uint64_t value = FreshSession(fd);
    close(fd);
    return value;
}

- (void)startForSession:(uint64_t)sessionID {
    if (!sessionID) { [self stop]; return; }
    uint64_t myGen = atomic_fetch_add_explicit(&_runGen, 1, memory_order_acq_rel) + 1;
    atomic_store_explicit(&_wantRun, true, memory_order_release);
    dispatch_async(_q, ^{
        if (!atomic_load_explicit(&self->_wantRun, memory_order_acquire) ||
            atomic_load_explicit(&self->_runGen, memory_order_acquire) != myGen) {
            return;
        }
        if (self->_running && self->_selectedSession != sessionID) {
            [self dropConnection];
        }
        self->_selectedSession = sessionID;
        self->_activeGen = myGen;
        if (self->_running) {
            if (self->_fd < 0) self->_nextTry = 0;
            return;
        }
        self->_running = YES;
        self->_r = atomic_load_explicit(&self->_w, memory_order_acquire) & ~1ull;
        SecureZero(self->_txBuf, MDP_LINK_CHUNK_BYTES);
        self->_txLen = self->_txOff = 0;
        self->_txSamples = 0;
        self->_nextTry = 0;
        atomic_store_explicit(&self->_sent, 0, memory_order_release);
        self->_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_q);
        dispatch_source_set_timer(self->_timer, DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC, 2 * NSEC_PER_MSEC);
        __weak typeof(self) weak = self;
        dispatch_source_set_event_handler(self->_timer, ^{ [weak pump]; });
        dispatch_resume(self->_timer);
    });
}

- (void)stop {
    atomic_fetch_add_explicit(&_runGen, 1, memory_order_acq_rel);
    atomic_store_explicit(&_wantRun, false, memory_order_release);
    atomic_store_explicit(&_connected, false, memory_order_release);
    dispatch_async(_q, ^{
        self->_running = NO;
        if (self->_timer) { dispatch_source_cancel(self->_timer); self->_timer = nil; }
        [self dropConnection];
    });
}

- (void)dropConnection {
    atomic_store_explicit(&_connected, false, memory_order_release);
    if (_fd >= 0) { close(_fd); _fd = -1; }
    // Discard any unsent/buffered audio so stale media never leaks into a future session.
    SecureZero(_txBuf, MDP_LINK_CHUNK_BYTES);
    _txLen = _txOff = 0;
    _txSamples = 0;
    _r = atomic_load_explicit(&_w, memory_order_acquire) & ~1ull;
}

/// Realtime-safe: no locks, no allocation, no syscalls. Drops audio while unauthenticated.
- (void)pushInterleaved:(const float *)samples frames:(uint32_t)frames channels:(uint32_t)channels {
    if (!samples || frames == 0 || channels == 0) return;
    if (!atomic_load_explicit(&_connected, memory_order_acquire)) return;
    uint64_t w = atomic_load_explicit(&_w, memory_order_relaxed);
    for (uint32_t i = 0; i < frames; i++) {
        float l = samples[(size_t)i * channels];
        float r = (channels > 1) ? samples[(size_t)i * channels + 1] : l;
        _ring[(w + 0) % SEND_RING_SAMPLES] = l;
        _ring[(w + 1) % SEND_RING_SAMPLES] = r;
        w += 2;
    }
    atomic_store_explicit(&_w, w, memory_order_release);
}

/// Connect + mutual handshake. Runs on _q (non-realtime). _fd is published only on success.
- (void)ensureConnected {
    if (_fd >= 0) return;
    uint64_t gen = _activeGen;
    if (!atomic_load_explicit(&_wantRun, memory_order_acquire) ||
        atomic_load_explicit(&_runGen, memory_order_acquire) != gen) {
        return;
    }
    uint64_t now = NowNs();
    if (now < _nextTry) return;
    _nextTry = now + MDP_RETRY_NS;

    uint8_t file[MDP_CRED_FILE_BYTES];
    if (!ReadCredFile(file, _selectedSession)) return;       // no valid session credentials: fail closed & stay silent

    struct sockaddr_in a;
    if (!FillLoopbackSockaddr(&a)) { SecureZero(file, sizeof(file)); return; }

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { SecureZero(file, sizeof(file)); return; }
    ConfigureSocket(fd);
    SetNonBlocking(fd, YES);

    BOOL ok = NO;
    uint64_t deadline = NowNs() + MDP_HANDSHAKE_NS;
    int rc = connect(fd, (struct sockaddr *)&a, sizeof(a));
    if (rc != 0 && errno == EINPROGRESS) {
        while (NowNs() < deadline) {
            if (atomic_load_explicit(&_runGen, memory_order_acquire) != gen) break;
            uint64_t remNs = deadline - NowNs();
            int waitMs = (int)MIN(remNs / NSEC_PER_MSEC, (uint64_t)MDP_SOCK_TIMEO_MS);
            if (waitMs < 1) waitMs = 1;
            struct pollfd p = { fd, POLLOUT, 0 };
            int pr = poll(&p, 1, waitMs);
            if (pr == 1) {
                int soerr = 1; socklen_t sl = sizeof(soerr);
                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &sl) == 0 && soerr == 0) rc = 0;
                break;
            }
            if (pr < 0 && errno == EINTR) continue;
            if (pr < 0) break;
        }
    }
    if (rc == 0 && atomic_load_explicit(&_runGen, memory_order_acquire) == gen) {
        SetNonBlocking(fd, NO);
        uint8_t got[MDP_CRED_BYTES];
        ok = IoFull(fd, file, MDP_CRED_BYTES, YES, deadline, &_runGen, gen)        // cred1 out
          && IoFull(fd, got, MDP_CRED_BYTES, NO, deadline, &_runGen, gen)          // cred2 in
          && CtEqual(got, file + MDP_CRED_BYTES, MDP_CRED_BYTES);
        SecureZero(got, sizeof(got));
    }
    SecureZero(file, sizeof(file));

    if (!ok || !atomic_load_explicit(&_wantRun, memory_order_acquire) ||
        atomic_load_explicit(&_runGen, memory_order_acquire) != gen) {
        close(fd);
        os_log(MDPLinkLog(), "sender: handshake failed");
        return;
    }

    SetNonBlocking(fd, YES);
    _fd = fd;
    // Discard anything written prior to this authenticated session before publishing _connected.
    SecureZero(_txBuf, MDP_LINK_CHUNK_BYTES);
    _txLen = _txOff = 0;
    _txSamples = 0;
    _r = atomic_load_explicit(&_w, memory_order_acquire) & ~1ull;
    atomic_store_explicit(&_connected, true, memory_order_release);
    os_log(MDPLinkLog(), "sender: authenticated");
}

- (BOOL)flushPending {
    while (_txOff < _txLen) {
        ssize_t sent = send(_fd, _txBuf + _txOff, _txLen - _txOff, 0);
        if (sent > 0) { _txOff += (size_t)sent; continue; }
        if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return NO;
        if (sent < 0 && errno == EINTR) continue;
        [self dropConnection];
        _nextTry = NowNs() + MDP_RETRY_NS;
        return NO;
    }
    if (_txSamples) { atomic_fetch_add_explicit(&_sent, _txSamples / 2, memory_order_relaxed); _txSamples = 0; }
    return YES;
}

- (void)pump {
    if (!_running) return;
    [self ensureConnected];
    if (_fd < 0) return;

    // Detect receiver stop/disconnect (or unexpected reverse data) even during silence.
    uint8_t probe = 0;
    ssize_t pr = recv(_fd, &probe, 1, 0);
    if (pr == 0 || pr > 0 || (pr < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
        [self dropConnection];
        _nextTry = NowNs() + MDP_RETRY_NS;
        return;
    }

    if (![self flushPending]) return;

    uint64_t w = atomic_load_explicit(&_w, memory_order_acquire) & ~1ull;
    uint64_t r = _r & ~1ull;
    if (w <= r) return;
    uint64_t avail = w - r;
    if (avail > SEND_RING_SAMPLES) { r = (w - SEND_RING_SAMPLES) & ~1ull; avail = w - r; }

    while (avail >= 2) {
        uint32_t n = (uint32_t)MIN(avail, (uint64_t)MDP_LINK_MAX_SAMPLES);
        n &= ~1u;
        if (n == 0) break;
        uint64_t magic = MDP_LINK_MAGIC;
        uint32_t count = n;
        memcpy(_txBuf, &magic, sizeof(magic));
        memcpy(_txBuf + 8, &count, sizeof(count));
        for (uint32_t i = 0; i < n; i++) {
            float v = _ring[(r + i) % SEND_RING_SAMPLES];
            if (!isfinite(v)) v = 0.0f;
            memcpy(_txBuf + MDP_LINK_HDR_BYTES + (size_t)i * sizeof(float), &v, sizeof(v));
        }
        _txLen = MDP_LINK_HDR_BYTES + (size_t)n * sizeof(float);
        _txOff = 0;
        _txSamples = n;
        r += n; avail -= n; _r = r;
        if (![self flushPending]) return;
    }
    _r = r;
}

@end

// ================= Receiver =================

#define RECV_RING_SAMPLES (48000 * 2 * 2)   // 2 s (even)
#define RX_BUF_BYTES      65536

@implementation MDPLinkReceiver {
    int _advertisementFd;          // _q only, tied to this exact session file
    int _listenFd;                 // _q only
    int _peerFd;                   // _q only; >= 0 only for an authenticated peer
    dispatch_queue_t _q;           // pump queue, never blocks
    dispatch_queue_t _hq;          // handshake queue (bounded blocking)
    dispatch_source_t _timer;
    float *_ring;
    _Atomic uint64_t _w;           // written on _q only; always even
    _Atomic uint64_t _r;           // written on reader thread only; always even
    uint64_t _readerGen;           // reader thread only
    BOOL _priming;                 // reader thread only: wait for targetFrames before emitting
    _Atomic uint64_t _readerGenAtomic;
    _Atomic uint64_t _sessionGen;  // incremented on auth & drop
    _Atomic uint64_t _sessionStartW;
    uint8_t *_rxBuf;
    size_t _rxLen;
    uint8_t _cred[MDP_CRED_FILE_BYTES];
    BOOL _handshaking;
    _Atomic uint64_t _gen;         // listener lifecycle generation
    _Atomic bool _authed;
    _Atomic bool _listening;
    _Atomic uint64_t _rxFrames;
    _Atomic uint64_t _consumedFrames;
    uint64_t _badSamples;
}

+ (MDPLinkReceiver *)shared {
    static MDPLinkReceiver *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[MDPLinkReceiver alloc] init]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _advertisementFd = -1;
        _listenFd = -1; _peerFd = -1;
        _priming = YES;
        _q = dispatch_queue_create("com.mxsawa.AutoEQMobile.link.recv", DISPATCH_QUEUE_SERIAL);
        _hq = dispatch_queue_create("com.mxsawa.AutoEQMobile.link.hs", DISPATCH_QUEUE_SERIAL);
        _ring = calloc(RECV_RING_SAMPLES, sizeof(float));
        _rxBuf = calloc(1, RX_BUF_BYTES);
    }
    return self;
}

- (BOOL)listening { return atomic_load_explicit(&_listening, memory_order_acquire); }
- (BOOL)hasPeer { return atomic_load_explicit(&_authed, memory_order_acquire); }
- (uint64_t)receivedFrames { return atomic_load_explicit(&_rxFrames, memory_order_acquire); }
- (uint64_t)consumedFrames { return atomic_load_explicit(&_consumedFrames, memory_order_acquire); }
+ (uint32_t)targetFrames { return 2048; }

- (void)renewAdvertisement {
    uint64_t gen = atomic_load_explicit(&_gen, memory_order_acquire);
    dispatch_async(_q, ^{
        if (self->_advertisementFd >= 0 && atomic_load_explicit(&self->_gen, memory_order_acquire) == gen
            && futimes(self->_advertisementFd, NULL) != 0) {
            [self stop];
        }
    });
}

- (uint32_t)bufferedFrames {
    if (!atomic_load_explicit(&_authed, memory_order_acquire)) return 0;
    uint64_t gen = atomic_load_explicit(&_sessionGen, memory_order_acquire);
    uint64_t rGen = atomic_load_explicit(&_readerGenAtomic, memory_order_acquire);
    uint64_t r = (gen == rGen)
        ? (atomic_load_explicit(&_r, memory_order_acquire) & ~1ull)
        : (atomic_load_explicit(&_sessionStartW, memory_order_acquire) & ~1ull);
    uint64_t w = atomic_load_explicit(&_w, memory_order_acquire) & ~1ull;
    if (w <= r) return 0;
    uint64_t s = w - r;
    if (s > RECV_RING_SAMPLES) s = RECV_RING_SAMPLES;
    return (uint32_t)(s / 2);
}

- (BOOL)start {
    __block BOOL ok = NO;
    dispatch_sync(_q, ^{ ok = [self startOnQueue]; });
    return ok;
}

- (BOOL)startOnQueue {
    if (_listenFd >= 0) return YES;
    struct sockaddr_in a;
    if (!FillLoopbackSockaddr(&a)) return NO;

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    // 1) bind + listen first (127.0.0.1 only). 2) only then create and publish credentials.
    if (bind(fd, (struct sockaddr *)&a, sizeof(a)) != 0 || listen(fd, 4) != 0) {
        os_log_error(MDPLinkLog(), "receiver: bind/listen failed errno=%d", errno);
        close(fd);
        return NO;
    }
    SetNonBlocking(fd, YES);

    uint8_t cred[MDP_CRED_FILE_BYTES];
    NSURL *u = CredURL();
    uint64_t sessionID = 0;
    if (!u || SecRandomCopyBytes(kSecRandomDefault, sizeof(sessionID), (uint8_t *)&sessionID) != errSecSuccess ||
        !sessionID || SecRandomCopyBytes(kSecRandomDefault, sizeof(cred), cred) != errSecSuccess || !CredsValid(cred)) {
        SecureZero(cred, sizeof(cred));
        close(fd);
        return NO;
    }
    NSMutableData *data = [NSMutableData dataWithCapacity:sizeof(cred) + sizeof(sessionID)];
    [data appendBytes:cred length:sizeof(cred)];
    [data appendBytes:&sessionID length:sizeof(sessionID)];
    NSError *err = nil;
#if TARGET_OS_OSX && defined(AUTOEQ_LINK_TEST)
    NSDataWritingOptions writeOpts = NSDataWritingAtomic;
#else
    NSDataWritingOptions writeOpts = NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication;
#endif
    BOOL wrote = [data writeToURL:u
                          options:writeOpts
                            error:&err];
    SecureZero(data.mutableBytes, data.length);
    if (!wrote) {
        os_log_error(MDPLinkLog(), "receiver: credential write failed");
        SecureZero(cred, sizeof(cred));
        [[NSFileManager defaultManager] removeItemAtURL:u error:nil];
        close(fd);
        return NO;
    }
#if TARGET_OS_OSX && defined(AUTOEQ_LINK_TEST)
    chmod(u.fileSystemRepresentation, 0600);
#endif
    [u setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    _advertisementFd = open(u.fileSystemRepresentation, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    if (_advertisementFd < 0) {
        SecureZero(cred, sizeof(cred));
        [[NSFileManager defaultManager] removeItemAtURL:u error:nil];
        close(fd);
        return NO;
    }
    memcpy(_cred, cred, sizeof(cred));
    SecureZero(cred, sizeof(cred));

    atomic_fetch_add_explicit(&_gen, 1, memory_order_acq_rel);
    _listenFd = fd;
    _rxLen = 0;
    SecureZero(_rxBuf, RX_BUF_BYTES);
    _handshaking = NO;
    _badSamples = 0;
    atomic_store_explicit(&_rxFrames, 0, memory_order_release);
    atomic_store_explicit(&_consumedFrames, 0, memory_order_release);
    atomic_store_explicit(&_listening, true, memory_order_release);

    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _q);
    dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, 5 * NSEC_PER_MSEC, 1 * NSEC_PER_MSEC);
    __weak typeof(self) weak = self;
    dispatch_source_set_event_handler(_timer, ^{ [weak pump]; });
    dispatch_resume(_timer);
    os_log(MDPLinkLog(), "receiver: listening");
    return YES;
}

- (void)stop {
    // Immediately mute audio output and cancel any in-flight handshake.
    atomic_store_explicit(&_authed, false, memory_order_release);
    atomic_fetch_add_explicit(&_sessionGen, 1, memory_order_acq_rel);
    atomic_fetch_add_explicit(&_gen, 1, memory_order_acq_rel);
    dispatch_async(_q, ^{
        if (self->_timer) { dispatch_source_cancel(self->_timer); self->_timer = nil; }
        [self dropPeer];
        if (self->_advertisementFd >= 0) {
            // Remove only our own lease, before releasing the listening address.
            NSURL *u = CredURL();
            struct stat mine, current;
            if (u && fstat(self->_advertisementFd, &mine) == 0 &&
                lstat(u.fileSystemRepresentation, &current) == 0 &&
                mine.st_ino == current.st_ino && mine.st_dev == current.st_dev) {
                [[NSFileManager defaultManager] removeItemAtURL:u error:nil];
            }
            close(self->_advertisementFd);
            self->_advertisementFd = -1;
        }
        if (self->_listenFd >= 0) { close(self->_listenFd); self->_listenFd = -1; }
        atomic_store_explicit(&self->_listening, false, memory_order_release);
        SecureZero(self->_cred, sizeof(self->_cred));          // invalidate in memory
    });
}

- (void)dropPeer {
    atomic_store_explicit(&_authed, false, memory_order_release);       // mute first
    atomic_fetch_add_explicit(&_sessionGen, 1, memory_order_acq_rel);   // invalidate session for reader
    if (_peerFd >= 0) { close(_peerFd); _peerFd = -1; }
    SecureZero(_rxBuf, RX_BUF_BYTES);
    _rxLen = 0;
}

- (void)acceptCandidate {
    for (int i = 0; i < 4; i++) {
        int c = accept(_listenFd, NULL, NULL);
        if (c < 0) return;
        struct sockaddr_in pa; socklen_t pl = sizeof(pa);
        BOOL loop = (getpeername(c, (struct sockaddr *)&pa, &pl) == 0 && pa.sin_family == AF_INET &&
                     pa.sin_addr.s_addr == htonl(INADDR_LOOPBACK));
        if (!loop || _peerFd >= 0 || _handshaking) { close(c); continue; }

        uint8_t *credCopy = malloc(MDP_CRED_FILE_BYTES);
        if (!credCopy) { close(c); return; }
        memcpy(credCopy, _cred, MDP_CRED_FILE_BYTES);

        SetNonBlocking(c, NO);
        ConfigureSocket(c);
        _handshaking = YES;
        uint64_t gen = atomic_load_explicit(&_gen, memory_order_acquire);
        dispatch_async(_hq, ^{
            uint64_t deadline = NowNs() + MDP_HANDSHAKE_NS;
            uint8_t got[MDP_CRED_BYTES];
            BOOL ok = IoFull(c, got, MDP_CRED_BYTES, NO, deadline, &self->_gen, gen)                 // cred1 in
                   && CtEqual(got, credCopy, MDP_CRED_BYTES)                                         // verify first
                   && IoFull(c, credCopy + MDP_CRED_BYTES, MDP_CRED_BYTES, YES, deadline, &self->_gen, gen); // cred2
            SecureZero(got, sizeof(got));
            SecureZero(credCopy, MDP_CRED_FILE_BYTES);
            free(credCopy);
            dispatch_async(self->_q, ^{
                self->_handshaking = NO;
                if (ok && gen == atomic_load_explicit(&self->_gen, memory_order_acquire) &&
                    self->_listenFd >= 0 && self->_peerFd < 0) {
                    SetNonBlocking(c, YES);
                    self->_peerFd = c;
                    SecureZero(self->_rxBuf, RX_BUF_BYTES);
                    self->_rxLen = 0;
                    uint64_t startW = atomic_load_explicit(&self->_w, memory_order_relaxed) & ~1ull;
                    atomic_store_explicit(&self->_sessionStartW, startW, memory_order_release);
                    atomic_fetch_add_explicit(&self->_sessionGen, 1, memory_order_acq_rel);
                    atomic_store_explicit(&self->_authed, true, memory_order_release);
                    os_log(MDPLinkLog(), "receiver: peer authenticated");
                } else {
                    close(c);
                    os_log(MDPLinkLog(), "receiver: handshake rejected");
                }
            });
        });
        return;
    }
}

- (void)writeSamples:(const uint8_t *)bytes count:(uint32_t)count {
    uint64_t w = atomic_load_explicit(&_w, memory_order_relaxed);
    uint32_t bad = 0;
    for (uint32_t i = 0; i < count; i++) {
        float v;
        memcpy(&v, bytes + (size_t)i * sizeof(float), sizeof(v));
        if (!isfinite(v)) { v = 0.0f; bad++; }
        else if (v > MDP_SAMPLE_LIMIT) v = MDP_SAMPLE_LIMIT;
        else if (v < -MDP_SAMPLE_LIMIT) v = -MDP_SAMPLE_LIMIT;
        _ring[(w + i) % RECV_RING_SAMPLES] = v;
    }
    _badSamples += bad;
    atomic_store_explicit(&_w, w + count, memory_order_release);
    atomic_fetch_add_explicit(&_rxFrames, count / 2, memory_order_relaxed);
}

/// Strict framing: any malformed header or implausible content disconnects (no resync scan).
/// Returns NO if the peer must be dropped.
- (BOOL)consume {
    size_t off = 0;
    while (_rxLen - off >= MDP_LINK_HDR_BYTES) {
        uint64_t magic = 0; uint32_t count = 0;
        memcpy(&magic, _rxBuf + off, sizeof(magic));
        memcpy(&count, _rxBuf + off + 8, sizeof(count));
        if (magic != MDP_LINK_MAGIC || count == 0 || (count & 1u) || count > MDP_LINK_MAX_SAMPLES) return NO;
        size_t need = MDP_LINK_HDR_BYTES + (size_t)count * sizeof(float);
        if (_rxLen - off < need) break;
        uint64_t before = _badSamples;
        [self writeSamples:_rxBuf + off + MDP_LINK_HDR_BYTES count:count];
        if (_badSamples - before > count / 2) return NO;       // mostly non-finite: corrupt stream
        off += need;
    }
    if (off > 0) { memmove(_rxBuf, _rxBuf + off, _rxLen - off); _rxLen -= off; }
    return YES;
}

- (void)pump {
    if (_listenFd < 0) return;
    [self acceptCandidate];
    if (_peerFd < 0) return;
    for (int pass = 0; pass < 8; pass++) {
        if (_rxLen >= RX_BUF_BYTES) { [self dropPeer]; return; }
        ssize_t n = recv(_peerFd, _rxBuf + _rxLen, RX_BUF_BYTES - _rxLen, 0);
        if (n == 0) { [self dropPeer]; return; }
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) return;
            if (errno == EINTR) continue;
            [self dropPeer]; return;
        }
        _rxLen += (size_t)n;
        if (![self consume]) { [self dropPeer]; os_log(MDPLinkLog(), "receiver: bad stream, dropped"); return; }
    }
}

/// Realtime-safe: lock-free atomics and array access only.
/// Prebuffers to targetFrames on startup, reconnect, or underrun; preserves stereo L/R pairing.
- (uint32_t)readInterleaved:(float *)out frames:(uint32_t)frames {
    if (!out || frames == 0 || frames > (UINT32_MAX / 2u)) return 0;
    uint32_t want = frames * 2;
    if (!atomic_load_explicit(&_authed, memory_order_acquire)) {
        _priming = YES;
        for (uint32_t i = 0; i < want; i++) out[i] = 0.0f;
        return 0;
    }

    uint64_t gen = atomic_load_explicit(&_sessionGen, memory_order_acquire);
    uint64_t startW = atomic_load_explicit(&_sessionStartW, memory_order_acquire) & ~1ull;
    uint64_t r = atomic_load_explicit(&_r, memory_order_relaxed) & ~1ull;
    if (gen != _readerGen) {
        _readerGen = gen;
        atomic_store_explicit(&_readerGenAtomic, gen, memory_order_release);
        r = startW;
        atomic_store_explicit(&_r, r, memory_order_release);
        _priming = YES;
    }

    uint64_t w = atomic_load_explicit(&_w, memory_order_acquire) & ~1ull;
    uint64_t targetSamples = (uint64_t)[MDPLinkReceiver targetFrames] * 2ull;
    if (r < startW) {
        r = startW;
        _priming = YES;
    }
    if (w < r) {
        r = w;
        _priming = YES;
    }
    if (w - r > RECV_RING_SAMPLES) {
        uint64_t snap = (w > targetSamples) ? ((w - targetSamples) & ~1ull) : startW;
        r = (snap < startW) ? startW : snap;
        _priming = YES;
    }

    uint64_t avail = (w > r) ? (w - r) : 0;
    if (_priming) {
        if (avail < targetSamples) {
            atomic_store_explicit(&_r, r, memory_order_release);
            for (uint32_t i = 0; i < want; i++) out[i] = 0.0f;
            return 0;
        }
        uint64_t maxLead = targetSamples + (uint64_t)want;
        if (avail > maxLead) {
            uint64_t snap = (w > targetSamples) ? ((w - targetSamples) & ~1ull) : startW;
            r = (snap < startW) ? startW : snap;
            avail = (w > r) ? (w - r) : 0;
        }
        _priming = NO;
    }

    if (avail < (uint64_t)want) {
        uint32_t got = (uint32_t)(avail & ~1ull);
        for (uint32_t i = 0; i < got; i++) out[i] = _ring[(r + i) % RECV_RING_SAMPLES];
        for (uint32_t i = got; i < want; i++) out[i] = 0.0f;
        r += got;
        atomic_store_explicit(&_r, r, memory_order_release);
        _priming = YES;
        if (!atomic_load_explicit(&_authed, memory_order_acquire) ||
            atomic_load_explicit(&_sessionGen, memory_order_acquire) != gen) {
            for (uint32_t i = 0; i < want; i++) out[i] = 0.0f;
            return 0;
        }
        atomic_fetch_add_explicit(&_consumedFrames, got / 2, memory_order_relaxed);
        return got / 2;
    }

    for (uint32_t i = 0; i < want; i++) out[i] = _ring[(r + i) % RECV_RING_SAMPLES];
    r += want;
    atomic_store_explicit(&_r, r, memory_order_release);
    if (!atomic_load_explicit(&_authed, memory_order_acquire) ||
        atomic_load_explicit(&_sessionGen, memory_order_acquire) != gen) {
        _priming = YES;
        for (uint32_t i = 0; i < want; i++) out[i] = 0.0f;
        return 0;
    }
    atomic_fetch_add_explicit(&_consumedFrames, frames, memory_order_relaxed);
    return frames;
}

@end
