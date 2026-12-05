// Persistent user preferences, backed by UserDefaults.
//
// Threading: main thread only. Nothing on the event-tap thread or the audio
// render thread may touch this class - UserDefaults takes locks, may hit the
// disk and allocates. The app mirrors the two values the tap thread needs
// (enabled / play-on-repeat) into a tiny lock-protected gate of its own, and
// pushes everything else into AudioEngine through its main-thread setters.

import Foundation

public final class Settings {
    /// Buffer sizes offered in the menu. 64 frames is ~1.3 ms at 48 kHz, the
    /// lowest-latency setting; 512 trades latency for fewer wake-ups.
    public static let allowedBufferFrames: [UInt32] = [64, 128, 256, 512]

    public static let defaultVolume: Float = 0.7
    public static let defaultBufferFrames: UInt32 = 64

    /// Voicing defaults sit exactly on the menu presets ("Wide" / "Natural" /
    /// "Natural") so a fresh install shows a checkmark in every Sound group.
    public static let defaultStereoWidth: Float = 0.65
    public static let defaultPitchVariation: Float = 0.6
    public static let defaultVolumeVariation: Float = 0.6

    private enum Key {
        static let enabled = "enabled"
        static let source = "source"
        static let volume = "volume"
        static let stereoWidth = "voicing.stereoWidth"
        static let pitchVariation = "voicing.pitchVariation"
        static let volumeVariation = "voicing.volumeVariation"
        static let keyUpSounds = "voicing.keyUpSounds"
        static let playOnRepeat = "playOnRepeat"
        static let bufferFrames = "bufferFrames"
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // register(defaults:) only fills the volatile registration domain; it
        // never writes to disk, so it is safe (and cheap) on every launch.
        defaults.register(defaults: [
            Key.enabled: true,
            Key.source: SoundSource.builtIn(BuiltInProfiles.defaultID).storageKey,
            Key.volume: Self.defaultVolume,
            Key.stereoWidth: Self.defaultStereoWidth,
            Key.pitchVariation: Self.defaultPitchVariation,
            Key.volumeVariation: Self.defaultVolumeVariation,
            Key.keyUpSounds: true,
            Key.playOnRepeat: false,
            Key.bufferFrames: Int(Self.defaultBufferFrames),
        ])
    }

    /// Master switch. When false the app stops the audio unit and the tap.
    public var enabled: Bool {
        get { defaults.bool(forKey: Key.enabled) }
        set { defaults.set(newValue, forKey: Key.enabled) }
    }

    /// The selected switch profile or user pack. An unparseable stored value
    /// (hand-edited defaults, older format) falls back to the default profile.
    public var source: SoundSource {
        get {
            if let raw = defaults.string(forKey: Key.source),
               let parsed = SoundSource(storageKey: raw) {
                return parsed
            }
            return .builtIn(BuiltInProfiles.defaultID)
        }
        set { defaults.set(newValue.storageKey, forKey: Key.source) }
    }

    /// Master volume, 0...1 (the engine applies the perceptual curve).
    public var volume: Float {
        get { Self.clamp01(defaults.float(forKey: Key.volume)) }
        set { defaults.set(Self.clamp01(newValue), forKey: Key.volume) }
    }

    /// Per-keystroke variation. Stored field by field so a future Voicing
    /// field does not invalidate what is already saved.
    public var voicing: Voicing {
        get {
            var v = Voicing()
            v.stereoWidth = Self.clamp01(defaults.float(forKey: Key.stereoWidth))
            v.pitchVariation = Self.clamp01(defaults.float(forKey: Key.pitchVariation))
            v.volumeVariation = Self.clamp01(defaults.float(forKey: Key.volumeVariation))
            v.keyUpSounds = defaults.bool(forKey: Key.keyUpSounds)
            return v
        }
        set {
            defaults.set(Self.clamp01(newValue.stereoWidth), forKey: Key.stereoWidth)
            defaults.set(Self.clamp01(newValue.pitchVariation), forKey: Key.pitchVariation)
            defaults.set(Self.clamp01(newValue.volumeVariation), forKey: Key.volumeVariation)
            defaults.set(newValue.keyUpSounds, forKey: Key.keyUpSounds)
        }
    }

    /// Whether auto-repeat key-downs (holding a key) each make a sound.
    /// Off by default: a real keyboard is silent while a key is held.
    public var playOnRepeat: Bool {
        get { defaults.bool(forKey: Key.playOnRepeat) }
        set { defaults.set(newValue, forKey: Key.playOnRepeat) }
    }

    /// Preferred I/O buffer size in frames; always one of `allowedBufferFrames`.
    public var bufferFrames: UInt32 {
        get {
            let raw = defaults.integer(forKey: Key.bufferFrames)
            guard raw > 0, let value = UInt32(exactly: raw),
                  Self.allowedBufferFrames.contains(value) else {
                return Self.defaultBufferFrames
            }
            return value
        }
        set {
            let value = Self.allowedBufferFrames.contains(newValue) ? newValue : Self.defaultBufferFrames
            defaults.set(Int(value), forKey: Key.bufferFrames)
        }
    }

    private static func clamp01(_ x: Float) -> Float {
        guard x.isFinite else { return 0 }
        return min(max(x, 0), 1)
    }
}
