// Shared value types. This file is the contract between the synth, the pack
// loader, the audio engine, the input monitor and the app. Keep it small.

import Foundation

/// Physical key families. Each one gets its own set of recorded/synthesised
/// variants, because a spacebar (stabilised, long) does not sound like an
/// alpha key.
public enum KeyClass: Int, CaseIterable, Sendable {
    case standard = 0   // letters, digits, punctuation, F-keys, arrows
    case modifier = 1   // shift, control, option, command, fn, caps lock, tab, escape
    case backspace = 2  // delete/backspace, forward delete
    case enter = 3      // return, keypad enter
    case space = 4      // spacebar

    public static let count = 5
}

public enum KeyDirection: Int, CaseIterable, Sendable {
    case down = 0
    case up = 1

    public static let count = 2
}

/// Index of a (class, direction) slot in `SoundSet.classSlots`.
@inline(__always)
public func slotIndex(_ keyClass: KeyClass, _ direction: KeyDirection) -> Int {
    keyClass.rawValue * KeyDirection.count + direction.rawValue
}

/// Index of a (keyCode, direction) entry in `SoundSet.keyOverrides`.
@inline(__always)
public func keyOverrideIndex(_ keyCode: UInt16, _ direction: KeyDirection) -> Int {
    Int(keyCode) * KeyDirection.count + direction.rawValue
}

/// A complete, decoded sound pack: plain Swift arrays, built off the main
/// thread by `SwitchSynth` or `PackLibrary`, then handed to
/// `AudioEngine.load(_:)`, which copies it into its own fixed memory.
/// A SoundSet is transient - nothing keeps it after `load` returns.
public struct SoundSet: Sendable {
    public var id: String               // "builtin:<profile id>" or "pack:<folder name>"
    public var name: String
    public var sampleRate: Double       // every sample below is at this rate
    /// Mono float samples, peak <= 1.0, starting at the attack (no leading silence > 1 ms).
    public var samples: [[Float]]
    /// classSlots[slotIndex(class, dir)] = indices into `samples` (the variants).
    /// Must have exactly KeyClass.count * KeyDirection.count entries.
    /// `.down` slots for `.standard` must be non-empty; other slots may be empty
    /// (the engine falls back to `.standard` for an empty down slot, and plays
    /// nothing for an empty up slot).
    public var classSlots: [[Int]]
    /// Per-key overrides used by imported packs: key = keyOverrideIndex(code, dir).
    /// Only keyCodes 0..<128 are honoured.
    public var keyOverrides: [Int: [Int]]

    public init(id: String, name: String, sampleRate: Double, samples: [[Float]],
                classSlots: [[Int]], keyOverrides: [Int: [Int]] = [:]) {
        self.id = id
        self.name = name
        self.sampleRate = sampleRate
        self.samples = samples
        self.classSlots = classSlots
        self.keyOverrides = keyOverrides
    }

    /// Total bytes of sample data (for diagnostics / memory budgeting).
    public var sampleBytes: Int { samples.reduce(0) { $0 + $1.count * MemoryLayout<Float>.size } }
}

/// How each keystroke is varied so repeated presses never sound like a
/// machine gun. Read on the event-tap thread; written on the main thread
/// through `AudioEngine.setVoicing(_:)`.
public struct Voicing: Equatable, Sendable {
    public var stereoWidth: Float = 0.6        // 0 = mono, 1 = keys hard-panned by position
    public var pitchVariation: Float = 0.5     // 0...1 -> 0...+/-4% playback rate jitter
    public var volumeVariation: Float = 0.5    // 0...1 -> 0...+/-2.5 dB gain jitter
    public var keyUpSounds: Bool = true
    public init() {}
}

/// Where the user's selection points.
public enum SoundSource: Equatable, Sendable {
    case builtIn(String)   // SwitchProfile.id
    case pack(String)      // PackInfo.id

    public var storageKey: String {
        switch self {
        case .builtIn(let id): return "builtin:" + id
        case .pack(let id): return id.hasPrefix("pack:") ? id : "pack:" + id
        }
    }

    public init?(storageKey: String) {
        if storageKey.hasPrefix("builtin:") {
            self = .builtIn(String(storageKey.dropFirst("builtin:".count)))
        } else if storageKey.hasPrefix("pack:") {
            self = .pack(storageKey)
        } else {
            return nil
        }
    }
}
