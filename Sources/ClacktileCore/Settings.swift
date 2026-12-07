// Persistent user preferences, backed by UserDefaults.
//
// The menu exposes only three choices: sounds on/off, volume and the sound
// (a built-in preset or a user pack). Everything else is tuned once and
// hard-coded here. The tuned values can still be overridden by power users
// with `defaults write dev.clacktile.Clacktile <key> <value>` (see the README,
// "Hidden settings"); they are read once at launch.
//
// Threading: main thread only. Nothing on the event-tap thread or the audio
// render thread may touch this class - UserDefaults takes locks, may hit the
// disk and allocates. The app mirrors the two values the tap thread needs
// (enabled / play-on-repeat) into a tiny lock-protected gate of its own, and
// pushes everything else into AudioEngine through its main-thread setters.

import Foundation

public final class Settings {
    // MARK: Tuned defaults (not in the menu)

    public static let defaultVolume: Float = 0.7
    /// ~1.3 ms at 48 kHz: the lowest-latency buffer the engine accepts.
    public static let defaultBufferFrames: UInt32 = 64
    /// Buffer sizes a hidden `bufferFrames` override may pick.
    public static let allowedBufferFrames: [UInt32] = [64, 128, 256, 512]
    public static let defaultStereoWidth: Float = 0.5
    public static let defaultPitchVariation: Float = 0.5
    public static let defaultVolumeVariation: Float = 0.5
    public static let defaultKeyUpSounds = true
    public static let defaultPlayOnRepeat = false
    /// Listen on 127.0.0.1 for the Clacktile website's "stay quiet" heartbeats
    /// (Web/WebBridgeServer.swift).
    public static let defaultWebBridge = true

    /// Bumped when stored values need a one-time migration (see `migrate()`).
    static let currentSchemaVersion = 2

    /// UserDefaults keys. The hidden ones are part of the documented
    /// `defaults write` interface, so do not rename them.
    public enum Key {
        public static let enabled = "enabled"
        public static let source = "source"
        public static let volume = "volume"
        public static let stereoWidth = "voicing.stereoWidth"
        public static let pitchVariation = "voicing.pitchVariation"
        public static let volumeVariation = "voicing.volumeVariation"
        public static let keyUpSounds = "voicing.keyUpSounds"
        public static let playOnRepeat = "playOnRepeat"
        public static let spatialAudio = "spatialAudio"
        public static let randomizePitch = "randomizePitch"
        public static let bufferFrames = "bufferFrames"
        public static let webBridge = "webBridge"
        static let requestedInputPermission = "inputPermission.requested"
        static let inputRepairBuild = "inputPermission.repairedBuild"
        static let schemaVersion = "settingsVersion"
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
            Key.keyUpSounds: Self.defaultKeyUpSounds,
            Key.playOnRepeat: Self.defaultPlayOnRepeat,
            Key.spatialAudio: true,
            Key.randomizePitch: true,
            Key.bufferFrames: Int(Self.defaultBufferFrames),
            Key.webBridge: Self.defaultWebBridge,
            Key.requestedInputPermission: false,
        ])
        migrate()
    }

    /// One-time fix-ups of stored values. Cheap; runs on every launch.
    func migrate() {
        // Schema 1 had Sound and Latency submenus that wrote these keys. The
        // menus are gone, so drop what they stored and let everyone get the
        // tuned defaults. Done once: a later `defaults write` by a power user
        // is kept.
        if defaults.integer(forKey: Key.schemaVersion) < Self.currentSchemaVersion {
            for key in [Key.stereoWidth, Key.pitchVariation, Key.volumeVariation,
                        Key.keyUpSounds, Key.playOnRepeat, Key.bufferFrames] {
                defaults.removeObject(forKey: key)
            }
            defaults.set(Self.currentSchemaVersion, forKey: Key.schemaVersion)
        }
        // A built-in preset that no longer exists (renamed or removed in a
        // newer build) becomes the default preset. User packs are checked
        // when they load, because their folder can come back.
        if let raw = defaults.string(forKey: Key.source),
           case .builtIn(let id)? = SoundSource(storageKey: raw),
           !isBuiltInPresetID(id) {
            defaults.set(SoundSource.builtIn(BuiltInProfiles.defaultID).storageKey, forKey: Key.source)
        }
    }

    // MARK: Menu-backed settings

    /// Master switch. When false the app stops the audio unit and the tap.
    public var enabled: Bool {
        get { defaults.bool(forKey: Key.enabled) }
        set { defaults.set(newValue, forKey: Key.enabled) }
    }

    /// The selected preset or user pack. An unparseable value, or a built-in
    /// id this build does not have, reads as the default preset.
    public var source: SoundSource {
        get {
            if let raw = defaults.string(forKey: Key.source),
               let parsed = SoundSource(storageKey: raw) {
                if case .builtIn(let id) = parsed, !isBuiltInPresetID(id) {
                    return .builtIn(BuiltInProfiles.defaultID)
                }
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

    // MARK: Feature toggles (menu)

    /// Keys placed in stereo by their position on the keyboard.
    public var spatialAudio: Bool {
        get { defaults.bool(forKey: Key.spatialAudio) }
        set { defaults.set(newValue, forKey: Key.spatialAudio) }
    }

    /// Small random pitch change on every press.
    public var randomizePitch: Bool {
        get { defaults.bool(forKey: Key.randomizePitch) }
        set { defaults.set(newValue, forKey: Key.randomizePitch) }
    }

    /// Separate release sound when a key comes back up.
    public var keyUpSounds: Bool {
        get { defaults.bool(forKey: Key.keyUpSounds) }
        set { defaults.set(newValue, forKey: Key.keyUpSounds) }
    }

    // MARK: Hidden settings (defaults write only, read at launch)

    /// Per-keystroke variation: the menu toggles switch each feature on/off;
    /// the amounts are tuned defaults with hidden per-field overrides.
    public var voicing: Voicing {
        var v = Voicing()
        v.stereoWidth = spatialAudio ? Self.clamp01(defaults.float(forKey: Key.stereoWidth)) : 0
        v.pitchVariation = randomizePitch ? Self.clamp01(defaults.float(forKey: Key.pitchVariation)) : 0
        v.volumeVariation = Self.clamp01(defaults.float(forKey: Key.volumeVariation))
        v.keyUpSounds = defaults.bool(forKey: Key.keyUpSounds)
        return v
    }

    /// Whether auto-repeat key-downs (holding a key) each make a sound.
    /// Off: a real keyboard is silent while a key is held.
    public var playOnRepeat: Bool {
        defaults.bool(forKey: Key.playOnRepeat)
    }

    /// Whether the app answers the Clacktile website on 127.0.0.1 (ports
    /// 41917-41919) so it can stay silent while the site's own keyboard is
    /// on screen. Never reachable from the network; on by default.
    /// `defaults write dev.clacktile.Clacktile webBridge -bool false` turns
    /// it off (read at launch and whenever sounds are switched on).
    public var webBridge: Bool {
        defaults.bool(forKey: Key.webBridge)
    }

    /// I/O buffer size in frames; always one of `allowedBufferFrames`.
    public var bufferFrames: UInt32 {
        let raw = defaults.integer(forKey: Key.bufferFrames)
        guard raw > 0, let value = UInt32(exactly: raw),
              Self.allowedBufferFrames.contains(value) else {
            return Self.defaultBufferFrames
        }
        return value
    }

    // MARK: App state

    /// Whether the system Input Monitoring prompt has been shown once. The
    /// app asks on the first launch only; afterwards the prompt is reached
    /// through "Grant Input Monitoring…" in the menu.
    public var hasRequestedInputPermission: Bool {
        get { defaults.bool(forKey: Key.requestedInputPermission) }
        set { defaults.set(newValue, forKey: Key.requestedInputPermission) }
    }

    /// The build that last cleared a stale Input Monitoring entry (see
    /// `InputPermission.resetStaleGrant`), so it happens at most once per build.
    public var inputRepairBuild: Int {
        get { defaults.integer(forKey: Key.inputRepairBuild) }
        set { defaults.set(newValue, forKey: Key.inputRepairBuild) }
    }

    private static func clamp01(_ x: Float) -> Float {
        guard x.isFinite else { return 0 }
        return min(max(x, 0), 1)
    }
}
