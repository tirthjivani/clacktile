# Keyclack architecture

A native macOS menu-bar app that plays mechanical-keyboard switch sounds as you
type (similar in spirit to Klack). Two hard requirements drive every decision:

1. **Minimal reaction time.** Key event to sound must be as close to the
   hardware floor as possible.
2. **RAM must not grow.** After a sound pack loads, the resident footprint stays
   flat no matter how long or how fast the user types.

Toolchain: Command Line Tools only (Swift 6.4, `swift-tools-version:5.9`,
Swift 5 language mode, no Xcode, no XCTest/swift-testing). Minimum macOS 13.
The `.app` is assembled by `scripts/build-app.sh`.

## The hot path (one keystroke)

```
HID ──► CGEventTap (listen-only, kCGHIDEventTap, dedicated thread, QoS userInteractive)
          │  KeyboardMonitor callback: keyCode, down/up, isRepeat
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

## Memory model

* All sample data for the **active** pack only lives in one contiguous block
  owned by `AudioEngine` (`SoundBank`), mono Float32 at the device rate.
  A synthesised pack is ~0.9 MB at 48 kHz (1.8 MB at 96 kHz). The block is
  `mmap`ed (anonymous) and `munmap`ed when the bank is freed, so a pack swap
  returns that memory to the kernel immediately instead of leaving it in
  malloc's large-allocation cache (measured: footprint within 64 KB after 300
  swaps; with malloc it wandered by several MB).
* Mixer voices, queues, lookup tables: allocated once at creation.
* The render thread and the tap thread never allocate. The tap thread may take
  an uncontended `os_unfair_lock` (it is not the RT thread), but must not
  allocate, log, or create ObjC objects per event.
* Switching packs: build the new `SoundSet` on a background queue, copy into a
  new `SoundBank`, publish with `kc_mixer_set_bank`, then free the old bank
  once `kc_mixer_bank_retired` is true (polled from a main-queue timer, at most
  a few ms). Net footprint returns to the same value.
* AppKit only: `NSStatusItem` + `NSMenu`. No SwiftUI, no Combine, no WebKit.

## Modules and file ownership

### `Sources/KeyclackDSP` (C) — real-time core
`include/KeyclackDSP.h` is the contract (already written). Implementation in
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

### `Sources/KeyclackCore/Synth` — procedural switch sounds
`SwitchProfile.swift`, `BuiltInProfiles.swift`, `SwitchSynth.swift`, `DSPUtil.swift`.

```swift
public struct SwitchProfile: Sendable, Identifiable {
    public let id: String          // stable, e.g. "cream"
    public let name: String        // "Cream"
    public let kind: String        // "Linear" | "Tactile" | "Clicky" | "Topre" | "Vintage"
    public let blurb: String       // one line for the menu tooltip
    // ...synthesis parameters (free to design)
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

### `Sources/KeyclackCore/Packs` — user sound packs
`PackLibrary.swift`, `MechvibesPack.swift`, `AudioDecode.swift`, `UIOHookKeyMap.swift`.

```swift
public struct PackInfo: Sendable, Identifiable, Equatable {
    public enum Format: Sendable { case keyclack, mechvibes }
    public let id: String      // "pack:<folder name>"
    public let name: String
    public let url: URL        // the pack folder
    public let format: Format
}
public enum PackLibrary {
    public static var directory: URL { get }        // ~/Library/Application Support/Keyclack/Packs (created on access)
    public static func scan() -> [PackInfo]         // sorted by name; unreadable folders skipped
    public static func scan(in root: URL) -> [PackInfo]   // same, any folder (tools/tests)
    public static func load(_ pack: PackInfo, sampleRate: Double) throws -> SoundSet
}
public enum PackError: Error, LocalizedError { ... }   // human-readable messages
```

### `Sources/KeyclackCore/Input` — keyboard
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
`InputPermission.request()`.

### `Sources/KeyclackCore/Audio` — engine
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

    // Offline mode for keyclack-bench (the caller stands in for the I/O thread;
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
inside the lock means that once the engine marks itself stopped, or `load()`
publishes a new bank, no trigger from before can still reach the ring.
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
Resampling helper (`Resampler.resample(_:from:to:) -> [Float]`, windowed-sinc or
good cubic) lives in `Audio/Resampler.swift` and is also used by Packs.

### `Sources/KeyclackCore/Settings.swift`
`Settings` (final class, UserDefaults-backed, main thread): `enabled`,
`source: SoundSource`, `volume` (0...1, default 0.7), `voicing: Voicing`,
`playOnRepeat` (default false), `bufferFrames` (64/128/256/512, default 64).

### `Sources/Keyclack` — the app (AppKit)
`main.swift`, `AppDelegate.swift`, `StatusMenuController.swift`,
`VolumeSliderView.swift`, `LoginItem.swift`. Plus `Resources/Info.plist`,
`scripts/build-app.sh`, `scripts/make-icon.swift`.

### `Sources/keyclack-bench`
Self-test + benchmark executable (`--selftest`, `--bench`, `--memory`,
`--latency`, `--previews <dir>`, default = all but previews). Exit non-zero on
any failed check.

* `--selftest`: every built-in profile (finite, peak <= 0.9, 10 slots,
  lead-in <= 1 ms), SoundBank resolution (override -> class -> standard-down;
  empty up -> nothing; invalid indices dropped; resampling), KeyLayout, a C-API
  impulse through the mixer (exact pan gains, stale-queue flush across
  stop/start), a generated native pack through `PackLibrary.scan(in:)` /
  `load`, and the engine's offline path (trigger -> render -> bank retirement).
* `--bench`: `kc_mixer_render` per 64-frame cycle with 48 voices, synth time per
  profile at 48/96 kHz, `trigger()` cost.
* `--memory`: `phys_footprint` (TASK_VM_INFO) at baseline, after warm-up, after
  1M typing-only keystrokes (must not move by more than one 16 KB page), then
  every 25% of 2M keystrokes with 300 pack swaps; fails above 256 KB growth.
* `--latency`: real default device at 64 frames with master volume 0 (silent);
  prints the LatencyReport and measures trigger -> render pickup by spinning on
  `kc_mixer_stats.triggers_started` (counted when the render cycle drains the
  ring), then adds the device's output latency for an end-to-end estimate.
