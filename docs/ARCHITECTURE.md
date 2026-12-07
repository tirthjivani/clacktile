# Clacktile architecture

A native macOS menu-bar app that plays mechanical-keyboard switch sounds as you
type (similar in spirit to Klack). Three hard requirements drive every decision:

1. **Minimal reaction time.** Key event to sound must be as close to the
   hardware floor as possible.
2. **RAM must not grow.** After a sound pack loads, the resident footprint stays
   flat no matter how long or how fast the user types.
3. **Few, simple options.** The menu holds only what a typist needs (on/off,
   volume, one of eight sounds, custom packs, login, updates). Everything else
   is tuned once and built in; power users reach it through `defaults write`.

Version 1.0.0 (`VERSION`; build number = `git rev-list --count HEAD`).

Toolchain: Command Line Tools only (Swift 6.4, `swift-tools-version:5.9`,
Swift 5 language mode, no Xcode, no XCTest/swift-testing). Minimum macOS 13.
The `.app` is assembled by `scripts/build-app.sh`.

## The hot path (one keystroke)

```
HID ──► CGEventTap (listen-only, kCGHIDEventTap, dedicated thread, QoS userInteractive)
          │  KeyboardMonitor callback: keyCode, down/up, isRepeat
          ▼
        TapGate.shouldPlay(isRepeat:)                   ← enabled · not quiet · repeat rule
          ▼
        AudioEngine.trigger(keyCode:direction:queue:)   ← on the tap thread
          │  table lookup → pick variant (xorshift) → gain/pan/rate jitter
          ▼
        kc_mixer_push(KC_QUEUE_INPUT, trigger)          ← wait-free SPSC ring
          ▼
        AUHAL render callback → kc_mixer_render()       ← CoreAudio RT thread
          │  drains queues, starts voices at frame 0 of this cycle, mixes
          ▼
        device (I/O buffer 64 frames ≈ 1.3 ms @ 48 kHz)
```

Latency budget: event tap delivery (<0.5 ms) + wait for next I/O cycle
(≤ 1 buffer) + 1 buffer + device latency + safety offset. On built-in
speakers that is a few ms. Bluetooth adds 100-200 ms we cannot remove; the
menu says so when a Bluetooth device is the output.

The audio unit runs **continuously** while sounds are enabled (starting an AU on
key press costs tens of ms). It is stopped when the user disables sounds.

`TapGate` (app target) is the only state the tap thread reads besides the
engine: one word holding three flags behind an uncontended `os_unfair_lock`
(one lock, one load, one mask compare per event). *enabled* and
*play-on-repeat* mirror the settings; *quiet* is set while the Clacktile
website asks for silence (see `Sources/ClacktileCore/Web` below). Quiet is a
separate bit so the user's switch and the website's few-second hold never
overwrite each other: `set(enabled:playOnRepeat:)` preserves it and
`setQuiet(_:)` touches only it. The main thread writes it only when a quiet
window starts or ends, never per heartbeat.

## Memory model

* All sample data for the **active** pack only lives in one contiguous block
  owned by `AudioEngine` (`SoundBank`), mono Float32 at the device rate.
  A synthesised pack is ~0.9 MB at 48 kHz (1.8 MB at 96 kHz). The block is
  `mmap`ed (anonymous) and `munmap`ed when the bank is freed, so a pack swap
  returns that memory to the kernel immediately instead of leaving it in
  malloc's large-allocation cache (measured: footprint within 64 KB after 300
  swaps; with malloc it wandered by several MB).
* Mixer voices, queues, lookup tables: allocated once at creation.
* Everything a keystroke reads is **wired** with `mlock`: the mixer struct,
  voices, fade pool and both trigger rings (in `kc_mixer_create`) and the
  bank's sample block, sample descriptors, `kc_bank`, index list and lookup
  table (in `SoundBank.init`; `munlock` before free/`munmap`). Touching a page
  once only avoids the first-touch fault; without wiring, macOS compresses or
  swaps idle pages while the user is not typing, and the first keystroke
  afterwards would fault on the I/O thread (tens of µs to ms against a 1.3 ms
  deadline). The pages are already resident, so `phys_footprint` does not
  change; an `mlock` failure is ignored (only the guarantee is lost). The
  code pages themselves are file-backed and not wired.
* The render thread and the tap thread never allocate. The tap thread may take
  an uncontended `os_unfair_lock` (it is not the RT thread), but must not
  allocate, log, or create ObjC objects per event.
* Switching packs: build the new `SoundSet` on a background queue, copy into a
  new `SoundBank`, publish with `kc_mixer_set_bank`, then free the old bank
  once `kc_mixer_bank_retired` is true (polled from a main-queue timer, at most
  a few ms). Net footprint returns to the same value.
* AppKit only: `NSStatusItem` + `NSMenu`. No SwiftUI, no Combine, no WebKit.

## Modules and file ownership

### `Sources/ClacktileDSP` (C) — real-time core
`include/ClacktileDSP.h` is the contract (already written). Implementation in
`mixer.c`. Requirements beyond the header comments:
* Voice: sample pointer, frame count, 32.32 fixed-point position and step
  (rate), per-voice left/right gains (equal-power pan computed at trigger:
  `gL = gain*cos((pan+1)*π/4)`, `gR = gain*sin((pan+1)*π/4)`), generation, fade
  state. Linear interpolation; fast path when rate == 1.0 exactly.
* Voice stealing when full: steal the voice with the least remaining energy
  (remaining frames × gain), but never hard-cut: stolen voices go to a small
  reserve pool and fade over ~1 ms. **No discontinuities ever.**
* Bank adoption: on each render, acquire-load the published `kc_bank*`; if its
  generation differs, fade out (~2 ms) every voice of an older generation and
  adopt the new bank. `retired_upto` = (minimum generation of any live voice,
  or the current generation if none) − 1, release-stored. `bank_retired(g)` =
  `g <= retired_upto`.
* Master gain smoothed (one-pole or per-buffer linear ramp) — no zipper noise.
* Output soft limiter: transparent below ~-6 dBFS, smooth saturation above
  (e.g. `x / (1 + |x|)` blended, or a cubic soft-knee). Never NaN/Inf: denormal
  flush (`fesetenv`/`FZ` not available portably → add 1e-20 or clamp).
* Atomics: C11 `<stdatomic.h>`. Queue = classic Lamport SPSC ring with
  acquire/release on head/tail, separate cache lines.
* Stats counters: relaxed atomics.

### `Sources/ClacktileCore/Synth` — procedural switch sounds
`SwitchProfile.swift`, `BuiltInProfiles.swift`, `SwitchSynth.swift`, `DSPUtil.swift`.

Eight presets, in menu order: `creamy` (default), `thocky`, `clacky`,
`clicky`, `poppy`, `marbly`, `silent`, `plasticy` (shown as "Plastic-y").
Each was tuned by measurement against a reference recording (one typist, one
microphone): spectral centroid within 15 %, -20 dB decay within 25 %, band
order and loudness order matched. The resonator has zeros at DC and Nyquist,
so short high modes no longer leak low end. `caseModes` are case resonances
driven by the whole keystroke (Plastic-y's hollow shell); `loudnessDB` is a
per-preset trim applied in `normalise` against a 0.080 loudness target
(Silent ships at -12.6 dB, about 10 dB below the others; the rest sit within
about 3.5 dB of each other). A saved id that no longer exists falls back to
`BuiltInProfiles.defaultID`.

```swift
public struct SwitchProfile: Sendable, Identifiable {
    public let id: String          // stable, lowercase, e.g. "creamy"
    public let name: String        // "Creamy"
    public let kind: String        // "Linear" | "Tactile" | "Clicky" | "Silent"
    public let blurb: String       // one line for the menu tooltip
    public var caseModes: [Mode]   // whole-keystroke case resonances
    public var loudnessDB: Double  // per-preset loudness trim
    // ...synthesis parameters (down/up events, modes, noise, ...)
}
public enum BuiltInProfiles {
    public static let all: [SwitchProfile]          // menu order
    public static func profile(id: String) -> SwitchProfile?
    public static let defaultID: String
}
public enum SwitchSynth {
    /// Deterministic (seeded) render of every slot. Must finish in < 300 ms
    /// for any profile at 96 kHz on Apple Silicon. Never called on the RT/tap thread.
    public static func render(_ profile: SwitchProfile, sampleRate: Double,
                              variantsPerSlot: Int = 6) -> SoundSet
    /// Typing preview (16-bit stereo WAV) for a profile or any SoundSet.
    public static func renderPreviewWAV(_ profile: SwitchProfile, text: String,
                                        sampleRate: Double, to url: URL) throws
    public static func renderPreviewWAV(_ set: SoundSet, text: String, to url: URL) throws
}
```
The profile's synthesis types (`Mode`, `Strike`, `Impact`, `NoiseBurst`, ...)
are public with a memberwise init. Every rendered sample peaks at <= 0.89.
Render time is 5-8 ms per preset at 48 kHz (10-15 ms at 96 kHz).

### `Sources/ClacktileCore/Packs` — user sound packs
`PackLibrary.swift`, `MechvibesPack.swift`, `AudioDecode.swift`, `UIOHookKeyMap.swift`.

```swift
public struct PackInfo: Sendable, Identifiable, Equatable {
    public enum Format: Sendable { case clacktile, mechvibes }
    public let id: String      // "pack:<folder name>"
    public let name: String
    public let url: URL        // the pack folder
    public let format: Format
}
public enum PackLibrary {
    public static var directory: URL { get }        // ~/Library/Application Support/Clacktile/Packs (created on access)
    public static func scan() -> [PackInfo]         // sorted by name; unreadable folders skipped
    public static func scan(in root: URL) -> [PackInfo]   // same, any folder (tools/tests)
    public static func load(_ pack: PackInfo, sampleRate: Double) throws -> SoundSet
}
public enum PackError: Error, LocalizedError { ... }   // human-readable messages
```
Pack files are untrusted input, so decoding is defensive:
* A source rate outside 1 kHz-1 MHz (`AudioDecode.sourceRateRange`) is a
  corrupt header and is rejected in `openAndProbe`; `Resampler.resample` also
  takes `maxOutput`, so clip() never allocates or computes frames it would cut
  off.
* Decoded samples beyond +24 dBFS (`maxSampleMagnitude`) are zeroed like
  NaN/Inf, and `SoundSetBuilder.finish` takes the pack-wide peak over finite
  samples only, so one garbage file cannot mute every other clip.
* Slice times from JSON are range-checked in `Double` before any `Int64`
  conversion; a huge duration means "to the end of the file".
* `MechvibesPack.resolve` resolves symlinks on the joined path before its
  containment check and accepts only regular files; the native loader uses
  the same rule.
* In a Mechvibes "multi" pack a file that fails (`missingFile`,
  `decodeFailed`, or `conversionFailed` from ffmpeg) only silences its own
  keys; `needsFFmpeg` and a broken "single" file still fail the pack.
* The ffmpeg WAV cache (`~/Library/Caches/Clacktile`) is pruned after every
  conversion, on the load queue: older versions of the same source, `.tmp-*`
  leftovers older than two conversion timeouts, and entries unused for 30
  days (a cache hit refreshes the date). `PackLibrary.pruneConversionCache`
  runs the age-based part on any folder (used by the bench).

### `Sources/ClacktileCore/Input` — keyboard
`KeyLayout.swift`, `KeyboardMonitor.swift`, `InputPermission.swift`.

```swift
public struct KeyInfo: Sendable { public let keyClass: KeyClass; public let x: Float }  // x: 0 = left edge, 1 = right edge
public enum KeyLayout {
    /// Static 128-entry table (ANSI MacBook layout). Unknown codes → (.standard, 0.5).
    public static func info(forKeyCode keyCode: UInt16) -> KeyInfo
}
public enum InputPermission {
    public static var isGranted: Bool { get }       // CGPreflightListenEventAccess()
    public static func request()                     // CGRequestListenEventAccess()
    public static func openSystemSettings()          // Privacy & Security → Input Monitoring
}
public final class KeyboardMonitor: @unchecked Sendable {
    /// handler runs on the monitor's own thread. It must not block.
    public typealias Handler = (_ keyCode: UInt16, _ direction: KeyDirection, _ isRepeat: Bool) -> Void
    public init(handler: @escaping Handler)
    public private(set) var isRunning: Bool { get }   // main thread
    @discardableResult public func start() -> Bool    // main thread; false if the tap cannot be created
    public func stop()                                // main thread; joins the thread
    /// Called on the main queue when the system invalidates the tap (e.g.
    /// permission revoked); the monitor has already stopped itself.
    public var onInvalidated: (() -> Void)?
}
```
`start()` checks `InputPermission.isGranted` first and returns false without
creating a tap, so the system prompt only appears when the app calls
`InputPermission.request()` (first launch only, or the menu's *Grant Input
Monitoring…*).

Modifiers arrive as `flagsChanged`. `KeyboardMonitor.modifierTransition(code:
flags:wasPressed:)` (pure, tested by the bench) decides down/up. A
flagsChanged always names the key that changed, so a second "down" for a key
already marked pressed is never dropped: with left/right device bits present
the release was missed (session switch) and the press plays, as for keyDown;
without them it is this key's release while the other side is still held.

### `Sources/ClacktileCore/Audio` — engine
`AudioEngine.swift`, `SoundBank.swift`, `OutputDevice.swift`.

```swift
public struct LatencyReport: Sendable {
    public let deviceName: String
    public let isBluetooth: Bool
    public let sampleRate: Double
    public let bufferFrames: UInt32
    public let deviceLatencyFrames: UInt32
    public let safetyOffsetFrames: UInt32
    public let streamLatencyFrames: UInt32
    public var totalMilliseconds: Double { get }    // (2*buffer + device + safety + stream) / rate * 1000
}
public enum AudioEngineError: Error, LocalizedError { case noOutputDevice, coreAudio(operation: String, status: OSStatus) }
public final class AudioEngine: @unchecked Sendable {
    public init()                                   // creates the mixer, does not start audio
    public var sampleRate: Double { get }           // current device nominal rate (48000 if unknown)
    public var onFormatChange: ((Double) -> Void)?  // main thread; device or rate changed → app reloads the SoundSet at the new rate
    public var preferredBufferFrames: UInt32        // default 64; clamped to the device's range; applies live
    public var masterVolume: Float                  // 0...1 (mapped to a perceptual curve internally)
    public func setVoicing(_ v: Voicing)
    public func start() throws                      // main thread
    public func stop()                              // main thread
    public var isRunning: Bool { get }
    public func load(_ set: SoundSet)               // main thread; set.sampleRate must equal sampleRate (resample otherwise)
    public var loadedSetID: String? { get }
    /// HOT PATH. Called from the event-tap thread (queue = KC_QUEUE_INPUT) or
    /// the main thread (KC_QUEUE_UI). No allocation.
    public func trigger(keyCode: UInt16, direction: KeyDirection, queue: kc_queue_id)
    public func latencyReport() -> LatencyReport
    public func stats() -> kc_mixer_stats

    // Offline mode for clacktile-bench (the caller stands in for the I/O thread;
    // never used by the app). Real trigger(), load() and bank retirement.
    @discardableResult public func beginOfflineRendering() -> Bool   // false while the AU runs
    public func renderOffline(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: UInt32)
    public func endOfflineRendering()
    @discardableResult public func collectRetiredBanks() -> Int     // frees retired banks; returns how many still wait
}
public final class SoundBank {                      // fixed-memory copy of a SoundSet (engine-internal use + diagnostics)
    public init(set: SoundSet, targetRate: Double)
    public let bank: UnsafeMutablePointer<kc_bank>
    public var byteCount: Int { get }
    public func resolve(keyCode: UInt16, direction: KeyDirection) -> [Int]   // diagnostics, allocates
    public func position(keyCode: UInt16) -> Float
}
```
trigger() does the lookup, variant pick, jitter math **and the push** inside
one short `os_unfair_lock` section (measured ~8 ns per call). Keeping the push
inside the lock means that once the engine marks itself stopped, no trigger
from before can still reach the ring. Against `load()` the lock only orders a
push before or after the publish; it cannot stop the render thread, which
adopts a newly published bank before draining the queues, from pairing an
older push with the newer bank. So every `kc_trigger` carries the low 32 bits
of the bank generation its `sample_index` was resolved against (stored in the
engine's hot state under the same lock as the table swap). `kc_start_trigger`
drops a trigger tagged with an older generation (counted in
`triggers_dropped_bad_index`) and defers one tagged with a newer, not yet
adopted generation to the next cycle. Generation 0 means unchecked (bench
callers that drive the C API directly).
Stopping relies on `kc_mixer_set_rendering`: `false` after
`AudioOutputUnitStop` drops cut-off voices on the next start, and `true`
before `AudioOutputUnitStart` discards triggers still queued from before the
stop (no `kc_mixer_panic`, whose flag would also eat the first keystrokes after
a restart).
Engine responsibilities: AUHAL (`kAudioUnitSubType_HALOutput`) bound to the
current default output device; non-interleaved Float32 stereo at the device's
nominal rate (no AUHAL sample-rate conversion); set
`kAudioDevicePropertyBufferFrameSize`; property listeners for default-device
change, nominal-rate change, device-alive, and `kAudioDevicePropertyBufferFrameSize`
(re-read for the report); rebuild on the main queue. Restart after system wake.
Resampling helper (`Resampler.resample(_:from:to:maxOutput:) -> [Float]`,
Kaiser-windowed sinc) lives in `Audio/Resampler.swift` and is also used by Packs.

### `Sources/ClacktileCore/Settings.swift`
`Settings` (final class, UserDefaults-backed, main thread). In the menu:
`enabled`, `source: SoundSource`, `volume` (0...1, default 0.7). Hidden
(read at launch, `defaults write dev.clacktile.Clacktile <key>`): `voicing.*`
(stereo width, pitch and volume variation 0.5 each, key-up sounds on),
`playOnRepeat` (false), `bufferFrames` (64/128/256/512, default 64),
`webBridge` (true; false = never listen for the website). A
one-time migration (`settingsVersion` 2) deletes the values the old Sound and
Latency submenus saved and maps a removed built-in id to the default.

### `Sources/ClacktileCore/Web` — website quiet bridge
`WebBridge.swift` (pure protocol), `WebBridgeServer.swift` (NWListener).

The website (https://clacktile.tirthjivani.in) has a playable keyboard with
the same sounds. With the app running, each keystroke on that page would
sound twice, so while the page is visible and focused it sends heartbeats to
the app over loopback HTTP and the app stays silent while they arrive. The
other side is `site/assets/js/bridge.js`.

Protocol (HTTP/1.1, one request per connection, `Connection: close`):
* Ports 41917, 41918, 41919, tried in order by both sides.
* `GET /v1/hello` -> 200 `{"app":"clacktile","api":1,"version":"<v>","quiet":<bool>}`.
* `POST /v1/quiet?ms=N` -> N must be ASCII digits (missing, empty, signed,
  fractional or repeated -> 400), clamped to 0...5000; 200
  `{"app":"clacktile","quiet":<N>0>,"ms":N}` and the action `.quiet(N)`.
  The page sends `ms=2500` every 1000 ms while visible and focused, and
  `ms=0` when it is hidden, blurred or unloaded.
* `OPTIONS` on either path -> 204 with `Access-Control-Allow-Methods: GET,
  POST, OPTIONS`, `-Allow-Headers: Content-Type`, `-Max-Age: 600` (the
  site's requests are CORS-simple; this answers Private Network Access
  preflights).
* Unknown path -> 404; known path, wrong method -> 405 with `Allow`.
* Every response: `Cache-Control: no-store`, `Connection: close`,
  `X-Content-Type-Options: nosniff`, JSON with `Content-Length` (204: no body,
  no Content-Type, no Content-Length, per RFC 9110). Every response to an
  allowed origin also carries `Access-Control-Allow-Origin: <origin>`,
  `Vary: Origin`, `Access-Control-Allow-Private-Network: true`.

Security model (any local process, and any web page through the browser,
can try to connect):
* **Loopback bind.** `requiredLocalEndpoint` 127.0.0.1 plus
  `requiredInterfaceType .loopback`; `lsof` shows `127.0.0.1:41917`, never
  `*:41917`. `allowLocalEndpointReuse = false`, so a port someone else holds
  fails and the next one is tried; all three taken -> the bridge is off
  (logged), the app is unaffected.
* **Host check vs DNS rebinding.** Host must be exactly
  `127.0.0.1:<bound port>` or `localhost:<bound port>` (case-insensitive),
  else 403. A rebinding page (evil.example resolving to 127.0.0.1) sends
  `Host: evil.example:41917`.
* **Origin allowlist.** Origin is required and must be exactly
  `https://clacktile.tirthjivani.in`, or `http://localhost` /
  `http://127.0.0.1` with an optional 1-5 digit port (local preview). No
  wildcards (`*.vercel.app` is refused), no `null`. A refused origin gets 403
  with no `Access-Control-*` header at all, so the browser hides even the
  status from the page, and no action is taken.
* **Clamp and expiry.** One request can ask for at most 5 s of silence, and
  quiet ends by itself when heartbeats stop (crashed tab, closed lid), so the
  worst a forged request can do is mute key clicks for 5 s.
* **Small strict parser.** Request line `METHOD SP /target SP HTTP/1.x`
  (origin-form only); CRLF only; token header names, no obs-fold, no control
  characters; header block <= 8192 bytes (431 above); `Content-Length` <= 1024
  (413 above), body read and ignored; any `Transfer-Encoding` -> 400 (no
  framing ambiguity, no smuggling); duplicate Host/Origin/Content-Length -> 400.
  JSON is built by hand with full string escaping.
* **Connection limits.** At most 8 open connections (extra ones are cancelled
  on arrival), 2 s per connection from accept to close, at most
  8192 + 1024 bytes read, one response, then close.
* **Accept rate.** At most 5 new connections a second after a burst of 8: a
  token bucket kept in `NWListener.newConnectionLimit`, topped up by a
  one-shot refill on the server queue that runs only while the budget is not
  full. At 0 Network.framework stops calling accept(), so further
  connections wait in the kernel's listen backlog (128) or are dropped there
  and never become NWConnections. The open-connection cap alone does not
  bound memory (see Memory below). Under a flood the bridge stops answering
  until the backlog of dead connections drains (about half a minute after
  the flood ends); the app's memory stays bounded.

Threading: `WebBridge` is pure (no sockets, clocks or threads), so the
bench drives every rule and every partial-input cut point. The server owns a
private serial queue (utility QoS, autorelease pool per work item): the
listener, every connection, receive buffers, timeouts and its own
`quietUntil` (for hello's `quiet`) live there. `start()`, `stop()`
(idempotent), `boundPort` and both callbacks (`onReady(port?)`,
`onQuiet(ms)`) are main-thread; every hop to main carries a session number
so nothing queued before `stop()` is delivered after it.

App side (`AppDelegate`): a server exists while sounds are enabled and
`webBridge` is on; disabling sounds or quitting stops it. `onQuiet(ms > 0)`
moves a monotonic deadline (`ProcessInfo.systemUptime + ms`), sets the gate's
quiet bit on the first one, and arms one one-shot main-run-loop timer
(`.common` mode) that, when it fires, re-arms if heartbeats moved the
deadline or ends quiet otherwise. `ms == 0`, disabling sounds and stopping
the server end quiet at once. The menu header reads "On · Quiet while the
website plays"; the status item is refreshed when quiet starts and ends only.

Memory: our per-connection state (one object, a <= 9 KB buffer, a timeout
work item) is freed on close; the bench checks none is left open.
Network.framework keeps a record of each closed connection (an
`nw_association` with its path evaluator, ~7-9 KB) for about 30-45 s before
freeing it (heap(1): ~2,500 after a burst, 0 a minute later). At one
heartbeat a second that is a bounded ~0.3 MB while the page is open, gone
shortly after it closes. The cache grows with the rate of accepted
connections, refused ones included (403s, connections cancelled at the
8-connection cap), not with how many are open: without the accept throttle a
local flood of ~1,000 connections a second, refused origin on every one,
took a test harness from 2 MB to ~100 MB, and ~45 MB stayed dirty minutes
later (malloc keeps the freed small regions). With the throttle the cache is
at most 5/s x ~45 s x ~7.5 KB, about 1.7 MB: the same harness flooded by 30
client threads for 60 s went from 2.2 MB to 4.3 MB and stayed flat. The
bench floods a default-rate server for 1.5 s and fails if it accepts more
than its budget or grows by 1 MB or more.

### `Sources/ClacktileCore/Update` — self-updater
`UpdateConfig.swift`, `UpdateFeed.swift`, `Updater.swift`, `BundleInstaller.swift`.
* Feed: a JSON appcast (`appcast.json`) at the GitHub latest-release URL,
  overridable with the `UpdateFeedURL` default (the only way `file://` and
  `http://127.0.0.1` are allowed; HTTPS otherwise).
* Downloads run in a short-lived `/usr/bin/curl` (`-q`, empty environment,
  `--proto =https`, size cap), not URLSession: the first URLSession request
  measured a permanent +0.8 MB and each new session ~25 KB more; with curl 40
  checks move the footprint by 0 KB (bench-checked).
* Verification before anything is replaced: Ed25519 signature of the zip
  against `UpdateConfig.publicKeyBase64`, length, SHA-256, newer build only;
  after `ditto -x`: bundle id, version and build match the feed,
  `codesign --verify --deep --strict` passes, and when the running app has a
  real certificate the new bundle satisfies its designated requirement.
* Install: the new bundle is staged next to the installed one while the app
  still runs; a detached `/bin/sh` helper (all values as positional args)
  waits for the process to exit, swaps the bundles, rolls back on failure,
  removes quarantine and relaunches with `/usr/bin/open`. Translocated,
  disk-image and read-only locations are refused up front.
* Timing: one-shot timers, 20 s after launch then every 24 h, silent unless an
  update exists (the icon gets a dot). Installs only on a click.

### `Sources/Clacktile` — the app (AppKit)
`main.swift`, `AppDelegate.swift`, `StatusMenuController.swift`,
`StatusIcon.swift`, `TapGate.swift`, `UpdateController.swift`,
`VolumeSliderView.swift`, `LoginItem.swift`. Plus `Resources/Info.plist`.

The menu (built once; opening it only updates titles, states and visibility):

```
Clacktile   On · Creamy                         header (state + active sound,
                                                or "On · Quiet while the website plays")
Grant Input Monitoring… / Relaunch Clacktile    only while permission is missing
(load / audio error line)                      only when something failed
✓ Sounds On                              ⌘E
🔈 ───────●──── 🔊                              volume slider
Bluetooth output adds ~150 ms delay            only on Bluetooth output
──────────
✓ Creamy · Thocky · Clacky · Clicky · Poppy · Marbly · Silent · Plastic-y
Custom Sounds ▸   packs · Open Sounds Folder… · "Drop Mechvibes or WAV packs here"
──────────
Launch at Login
Check for Updates…   (→ bold "Install Update X & Relaunch" when one exists)
(update status line)                           only while checking/installing
──────────
About Clacktile
Quit Clacktile                            ⌘Q
```
The pack list rescans when the submenu opens; picking the active pack again
reloads it. The keyboard tap is re-checked when the menu opens and on
`didBecomeActive`.

### Signing and release (`scripts/`)
* `build-app.sh`: builds release, assembles `build/Clacktile.app`, writes
  `VERSION` and the commit count into Info.plist, signs with the first of
  `$CLACKTILE_SIGN_IDENTITY`, Developer ID Application, Apple Development,
  else ad-hoc (loud warning); a forbidden identity is refused by name or hash.
  Real identities get the hardened runtime. Verifies the signature at the end.
* `release.sh <version> [--notes …] [--dry-run]`: clean-tree preflight, bump
  and tag, build, `ditto` zip, Ed25519-sign with the keychain key
  (`sign-update.swift` refuses a key that does not match the compiled-in public
  key), write `build/appcast.json`, push and `gh release create`. `--dry-run`
  never commits, tags, pushes or uploads.
* Key management: `generate-update-key.sh`, `export-update-key.sh`
  (`--check` compares the keychain key with `UpdateConfig`). Details in
  `docs/RELEASING.md`.

### `Sources/clacktile-bench`
Self-test + benchmark executable (`--selftest`, `--bench`, `--memory`,
`--latency`, `--previews <dir>`, `--update-test`; default = selftest, bench,
memory and latency). Exit non-zero on any failed check.

* `--selftest`: every built-in preset (8 ids in menu order, default creamy;
  finite, peak <= 0.9, 10 slots, lead-in <= 1 ms), SoundBank resolution
  (override -> class -> standard-down; empty up -> nothing; invalid indices
  dropped; resampling; sample memory wired), KeyLayout, a C-API impulse
  through the mixer (exact pan gains, stale-queue flush across stop/start,
  bank-generation tags: stale dropped, future deferred), a generated native
  pack through `PackLibrary.scan(in:)` / `load`, hostile packs (absurd CAF
  rates, garbage float samples, escaping symlinks, 1e300 ms slices, a corrupt
  .ogg when ffmpeg is installed, cache sweep), the modifier state machine,
  the engine's offline path (trigger -> render -> bank retirement), and the
  website quiet bridge: every `WebBridge` rule (allowed and refused origins,
  Host mismatches, preflight, hello JSON, the quiet clamp and its 400s,
  404/405, size limits, framing, malformed lines, every partial-input cut
  point, no `Access-Control-*` on refusals) plus a live `WebBridgeServer` on
  an ephemeral 127.0.0.1 port spoken to over POSIX sockets (responses,
  `onQuiet` on main with the clamped value, nothing on a LAN address, port
  fallback and give-up, the 8-connection limit, the timeout, stop() and an
  immediate rebind of the same port), then a server at the default accept
  rate: a burst of 8 answered at once and 3 more paced at 5/s, and a 1.5 s
  flood from 8 threads that must stay within the accept budget and grow the
  footprint by less than 1 MB.
* `--update-test`: the updater end to end on throwaway bundles and keys
  (feed parsing, URL policy, every rejection path, staging over `file://` and
  a local `python3 -m http.server`, the install helper's swap and rollback,
  settings migration, flat footprint over 40 checks). Not in the default run
  because it starts subprocesses.
* `--bench`: `kc_mixer_render` per 64-frame cycle with 48 voices, synth time per
  profile at 48/96 kHz, `trigger()` cost.
* `--memory`: `phys_footprint` (TASK_VM_INFO) at baseline, after warm-up, after
  1M typing-only keystrokes (must not move by more than one 16 KB page), then
  every 25% of 2M keystrokes with 300 pack swaps; fails above 256 KB growth.
* `--latency`: real default device at 64 frames with master volume 0 (silent);
  prints the LatencyReport and measures trigger -> render pickup by spinning on
  `kc_mixer_stats.triggers_started` (counted when the render cycle drains the
  ring), then adds the device's output latency for an end-to-end estimate.
