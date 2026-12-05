// Physical description of one switch/keyboard "sound character".
//
// A keystroke is modelled as a short score of timed events. Each event is
// either
//   * an IMPACT: a contact pulse (+ optional noise) exciting a bank of damped
//     modes - keycap, plate, case, stem, click jacket/bar, spring - or
//   * a NOISE BURST: band-limited noise with an attack/decay envelope -
//     finger/stem contact ticks, tactile-bump friction scrape, impact "crack".
//
// Why this model: a real key sound is a sequence of mechanical collisions
// (stem leaves the top housing, tactile leg rides the bump or the click
// mechanism snaps, stem bottoms out on the housing while the keycap and plate
// ring, the case answers). The *duration* of each contact sets how much high
// frequency gets in (Hertzian contact: a soft lubed POM-on-nylon bottom-out
// lasts ~1 ms, an ABS click jacket snap ~0.05 ms) and the struck structure's
// modes set the pitch and decay. That is exactly "thock" (long contact, low
// case/keycap modes 150-600 Hz, longer decay) vs "clack" (short contact,
// plate/keycap modes 1-4 kHz, short decay).
//
// Levels are relative within a profile: each event is rendered, normalised to
// its own peak, scaled by `level`, and summed. The finished pack is then
// loudness-matched across profiles by `SwitchSynth`.

import Foundation

public struct SwitchProfile: Sendable, Identifiable {

    /// One damped resonance.
    public struct Mode: Sendable, Equatable {
        public var freq: Double     // Hz
        public var t60Ms: Double    // time to decay 60 dB, in ms
        public var amp: Double      // relative amplitude within its impact
        public init(_ freq: Double, _ t60Ms: Double, _ amp: Double) {
            self.freq = freq
            self.t60Ms = t60Ms
            self.amp = amp
        }
    }

    /// An additional contact within one impact, e.g. the second half of a
    /// click jacket's two-part snap. Offset relative to the impact's time.
    public struct Strike: Sendable, Equatable {
        public var offsetMs: Double
        public var gain: Double
        public init(_ offsetMs: Double, _ gain: Double) {
            self.offsetMs = offsetMs
            self.gain = gain
        }
    }

    public struct Impact: Sendable, Equatable {
        public var modes: [Mode]
        /// Width of the raised-cosine contact pulse. Its spectrum rolls off
        /// above ~1/width, so wider = softer, darker, "thockier".
        public var pulseWidthMs: Double
        /// Exponentially decaying noise added to the excitation, relative to
        /// the pulse's spectral density (1 = equal at low frequency). Gives
        /// the irregular, gritty onset real collisions have; without it modal
        /// synthesis sounds like a marimba.
        public var noise: Double
        public var noiseDecayMs: Double
        /// Extra contacts; the primary contact at offset 0 is implicit.
        public var strikes: [Strike]
        /// true for keycap/plate/case bodies, which change with key size
        /// (spacebar is lower and longer); false for parts inside the switch
        /// (click jacket, spring), which are the same for every key.
        public var followsKeyClass: Bool

        public init(modes: [Mode], pulseWidthMs: Double, noise: Double = 0,
                    noiseDecayMs: Double = 1, strikes: [Strike] = [],
                    followsKeyClass: Bool = true) {
            self.modes = modes
            self.pulseWidthMs = pulseWidthMs
            self.noise = noise
            self.noiseDecayMs = noiseDecayMs
            self.strikes = strikes
            self.followsKeyClass = followsKeyClass
        }
    }

    public struct NoiseBurst: Sendable, Equatable {
        public var lowHz: Double        // band edges (12 dB/oct each side)
        public var highHz: Double
        public var attackMs: Double
        public var decayMs: Double      // exponential time constant
        /// 0 = smooth hiss; towards 1 = sparse crackle (dry stem friction,
        /// tactile leg scraping the bump).
        public var grain: Double
        public var followsKeyClass: Bool

        public init(lowHz: Double, highHz: Double, attackMs: Double, decayMs: Double,
                    grain: Double = 0, followsKeyClass: Bool = false) {
            self.lowHz = lowHz
            self.highHz = highHz
            self.attackMs = attackMs
            self.decayMs = decayMs
            self.grain = grain
            self.followsKeyClass = followsKeyClass
        }
    }

    public enum Sound: Sendable, Equatable {
        case impact(Impact)
        case noise(NoiseBurst)
    }

    public struct Event: Sendable, Equatable {
        public var timeMs: Double   // from key event (start of the sample)
        public var level: Double    // peak of this event, relative
        public var sound: Sound
        /// Marks the main structural impact (bottom-out on down, top-out on
        /// up). Stabiliser flam and rattle are placed relative to it.
        public var isMain: Bool

        public init(_ timeMs: Double, _ level: Double, _ sound: Sound, main: Bool = false) {
            self.timeMs = timeMs
            self.level = level
            self.sound = sound
            self.isMain = main
        }
    }

    // Identity / menu
    public let id: String          // stable, lowercase, e.g. "creamy"
    public let name: String        // "Creamy"
    public let kind: String        // switch type shown in the menu: "Linear" | "Tactile" | "Clicky" | "Silent"
    public let blurb: String       // one line for the menu tooltip

    // Synthesis
    public var down: [Event]
    public var up: [Event]
    /// Peak of a standard key-up relative to a standard key-down.
    public var upLevel: Double
    /// Stabiliser noise on wide keys: 0 = tuned/lubed, 1 = stock rattly wire.
    public var stabRattle: Double
    /// Overall material/keycap damping: final 2-pole low-pass, Hz.
    public var lowpassHz: Double
    /// Gain of the short desk/case early reflections (0 = dry).
    public var reflectionGain: Double
    /// Maximum rendered lengths for a standard key (longer keys scale up;
    /// everything is capped at 260 ms and trimmed to the audible tail).
    public var downLengthMs: Double
    public var upLengthMs: Double
    /// Root of all variant seeds. Changing it re-rolls every variant.
    public var seed: UInt64
    /// Resonances of the keyboard case / cavity, driven by the whole
    /// keystroke (every event passes through them, like the sound of a key
    /// radiating through a hollow plastic shell). Each mode's `amp` is its
    /// gain at resonance relative to the dry sound, so values stay
    /// meaningful at any sample rate. Empty = a dense, damped (foamed) case.
    public var caseModes: [Mode]
    /// Loudness relative to the shared target, in dB. 0 for most profiles
    /// (switching sounds should not jump in volume); small trims keep the
    /// loudness ordering of the reference recordings, and Silent sits well
    /// below the rest on purpose.
    public var loudnessDB: Double
    /// Low cut of the finished sound: 2-pole high-pass, Hz. 40 only removes
    /// DC and rumble; a higher value gives the close, desk-free balance of a
    /// studio recording of the switch, where the low end comes only from the
    /// modes' own skirts and is cut steeply below the keycap's lowest ring.
    public var highpassHz: Double

    public init(id: String, name: String, kind: String, blurb: String,
                down: [Event], up: [Event], upLevel: Double, stabRattle: Double,
                lowpassHz: Double, reflectionGain: Double,
                downLengthMs: Double, upLengthMs: Double, seed: UInt64,
                caseModes: [Mode] = [], loudnessDB: Double = 0, highpassHz: Double = 40) {
        self.id = id
        self.name = name
        self.kind = kind
        self.blurb = blurb
        self.down = down
        self.up = up
        self.upLevel = upLevel
        self.stabRattle = stabRattle
        self.lowpassHz = lowpassHz
        self.reflectionGain = reflectionGain
        self.downLengthMs = downLengthMs
        self.upLengthMs = upLengthMs
        self.seed = seed
        self.caseModes = caseModes
        self.loudnessDB = loudnessDB
        self.highpassHz = highpassHz
    }
}
