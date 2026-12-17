# Airo Mic

Original CoreAudio HAL AudioServerPlugIn for Airo, written against Apple's public SDK.
The driver publishes `Airo Mic` (`com.leeslab.skydiveRemote.mic`), with one input and
one output stream. Both use 48 kHz, stereo, native float32, interleaved PCM. The input can be
the default microphone; the output cannot be the default output or system sound device.

The bridge writes to the output using AUHAL. HAL supplies the combined output in `WriteMix`;
input clients receive delayed device sample times in `ReadInput`. No audio files, networking,
client HAL API calls, or third-party driver source are used by this bundle.

## Build

From the repository root, with an existing destination bundle directory:

```sh
xcrun clang++ -std=c++17 -O2 -arch arm64 -arch x86_64 -mmacosx-version-min=13.0 \
  -bundle -framework CoreAudio -framework CoreFoundation \
  Driver/SkydiveRemoteMic.cpp -o SkydiveRemoteMic.driver/Contents/MacOS/SkydiveRemoteMic
cp Driver/Info.plist SkydiveRemoteMic.driver/Contents/Info.plist
```

The exported factory is `SkydiveFactory`; the bundle ID is `com.leeslab.skydiveRemote.driver`.
The containing application handles signing, embedding, installation, and user-facing setup.

## Realtime behavior

Audio storage is fixed at 32768 stereo frames. The maximum callback size is 16384 frames.
Samples are indexed by the HAL sample timestamp, so missing frames and overwritten timestamps
are silence, never a repeated ring-buffer cycle. Independent readers can read the same time.
An atomic generation invalidates all previous samples on every observed client start/stop/removal and stream
activation change, including when other clients keep the device running. Duplicate
starts remain idempotent. Each observed transition invalidates previously published
samples, reducing residual audio when a consumer joins or a producer leaves. Atomic audio payloads and sequence checks prevent torn stereo pairs and C++
data races. Callbacks allocate nothing, acquire no mutex, and never spin or retry. An unexpected
overlapping output writer drops its buffer instead of blocking. Control-plane start/stop uses
a mutex and supports up to 256 simultaneously started clients.

The clock runs continuously from `mach_absolute_time`, including between sessions, and uses a
16384-frame zero timestamp period (the current SDK specifies a minimum of 10923). This is the
clock reporting period, not an additional audio delay. The input device reports a delay of 4096 frames (85.3 ms). The writer publishes each sample at that offset so a separate capture process can read a completed cycle. Epoch invalidation clears pending samples on client changes.

## Tests

```sh
bash Driver/Tests/run.sh
SANITIZE=address,undefined bash Driver/Tests/run.sh
SANITIZE=thread bash Driver/Tests/run.sh
```

The script builds a temporary `.driver`, loads its real exported factory in a standalone host,
checks the object/property contract and lifecycle, and exercises timestamp matching, missing
audio, wraparound, restart invalidation, and concurrent readers. Temporary artifacts are removed.
These tests do not install a system driver or establish live AUHAL/application behavior.

API reference: [Apple AudioServerPlugInDriverInterface](https://developer.apple.com/documentation/coreaudio/audioserverplugindriverinterface).
The installed SDK's `AudioServerPlugIn.h` and `AudioHardwareBase.h` define the ABI and properties.

## Supplemental client admission

The SDK gives `AddDeviceClient` a client ID, PID, and bundle ID; `StartIO` receives
that registered client ID. For nonzero IDs this driver permits starts only for
`com.leeslab.voiceRemote.bridge`, `com.openai.sky.dive`, and `com.apple.replayd`.
Unknown registrations, missing bundle IDs, invalid PIDs, and other applications
cannot start client-specific IO. Removal revokes the registration. For nonzero IDs, each audio callback checks the active client list with lock-free atomic reads. Inactive clients receive silence and their writes are discarded.

The SDK reserves client ID 0 for the host's own requests. Host-owned shared IO
remains supported, including `ReadInput` and mixed `WriteMix` callbacks. This
admission filter therefore does **not** establish exclusive microphone ownership,
and bundle metadata is not signature authentication. The bridge's continuous
process/signature checks remain required. Sandbox-sensitive Security calls and
client HAL API calls are deliberately absent from the driver. Host tests exercise
admission without installing a driver; actual HAL client-ID behavior and app
compatibility require separate device validation before deployment.

Changes within a host-owned shared IO session may not produce a per-client lifecycle
callback. In-flight callbacks and samples already delivered to HAL or an application
cannot be recalled. Generation invalidation reduces residual buffered audio; it does
not authenticate bundle metadata or eliminate the observation window.
