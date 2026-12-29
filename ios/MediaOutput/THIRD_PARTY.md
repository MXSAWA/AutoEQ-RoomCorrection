# Third-party notices — ios/MediaOutput

## ios27-media-device-passthrough (MIT-0)

- Source: https://github.com/satomasahiro2005/ios27-media-device-passthrough
- Commit: `0ed6091ec6e82d5aa9fb4320bef7a083260f6a0f` (read-only copy at `ios/DerivedData/AGReference-0ed6091`)
- Used: `Sources/Extension` (`MDPDriver.h/.m` copied as files; extension structure) and `Sources/Shared` (link concept). The sample app was not used.
- License: MIT No Attribution (MIT-0)

```
MIT No Attribution

Copyright (c) 2026 nemut.ai

Permission is hereby granted, free of charge, to any person obtaining a copy of this
software and associated documentation files (the "Software"), to deal in the Software
without restriction, including without limitation the rights to use, copy, modify,
merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

## Changes made for AutoEQ

- `Extension/MDPDriver.h/.m`: copied; device/manufacturer/model names and os_log subsystem changed to AutoEQ; client pid/bundle and uid log fields removed.
- `Extension/AutoEQMediaDeviceExtension.swift`: new; own device name "AutoEQ", fixed UUID, protocol `media-device-protocol.com.mxsawa.autoeq`, no debug timers/session/URL logs; gates `publish`/`activatedDevice` behind a bounded (~1.2 s) non-blocking loopback handshake check with token-based cancellation and rejects pairing-code bypasses.
- `Shared/LocalLink.h/.m`: rewritten. Loopback-only port 47931 (sample: 47101), App Group one-time credentials (read-only in extension, fail-closed if unreadable), mutual handshake before PCM, strict framing, NaN/oversize checks, SO_NOSIGPIPE, EOF detection & stale-sample discard on disconnect, lock-free startup/underrun prebuffering to `targetFrames`, and silence on any failure.

## Device / platform assumptions (unverified here — no Xcode/device on this machine)

- iOS 27 / Xcode 27 public SDK with the `MediaDevice` module and `com.apple.developer.media-device-extension` entitlement granted by Apple to the team.
- Extension may connect (not bind) to 127.0.0.1 and read the App Group container; the sample logged denials for extension file-write/shm/bind, so credentials are written by the app only. If the App Group container is unreadable, both ends fail closed without fallback.
- `AudioServerPlugInRegisterMediaDeviceExtension` and transport-type behaviour are as observed by the sample author on device.
- Requires App Group `group.com.mxsawa.AutoEQMobile` on both targets; team/account are not hard-coded.
