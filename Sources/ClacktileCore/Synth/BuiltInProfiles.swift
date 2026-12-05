// The built-in sound characters. No recordings ship with the app: every pack
// below is synthesised at load time from these physical descriptions.
//
// The eight presets are the sound characters of a keyboard-sound comparison
// the user picked (same typist, same microphone, eight boards): Creamy,
// Thocky, Clacky, Clicky, Poppy, Marbly, Silent and Plastic-y. Each one was
// tuned against that reference audio by measuring, per keystroke, the
// spectral centroid, the energy in five bands (<300, 300-800, 0.8-2k, 2-5k,
// >5k Hz), the 10-90% attack, the -20 dB decay and the relative loudness, then
// rendering a typing run of the synth and measuring it the same way. The
// reference was a phone recording with room sound, so its noise floor and
// low-frequency background were subtracted before measuring and are not
// copied here. Nothing from the recording is embedded. Creamy was later
// retuned against clean per-key samples of a NovelKeys Cream switch (the
// sound the user preferred), measured the same way per key and direction;
// those samples are not embedded either.
//
// Reading guide for the numbers (see SwitchProfile.swift for the model):
//   Mode(freq Hz, T60 ms, relative amp)
//   * 120-450 Hz: case / thick-keycap body                  -> "thock"
//   * 700-2000 Hz: plate and keycap shell                    -> "clack"
//   * 2-5 kHz: thin keycap walls, housing, glassy ring       -> brightness
//   * click jacket: 4-12 kHz, T60 3-8 ms
//   * very short (T60 1-2 ms) 6-10 kHz modes: the contact "tick" itself
//   In every reference board except Silent most of the energy sits at
//   1.4-2.8 kHz, so that is where the strongest modes are.
//   pulseWidthMs: contact duration. A silent switch's rubber dampener ~2.5 ms,
//   lubed POM bottoming on nylon ~0.4-0.6 ms, dry ABS-on-ABS ~0.12-0.2 ms,
//   click jacket snap ~0.05 ms.
//   Event times: ms after the key event. The bottom-out sits 2.5-4.5 ms in; a
//   quiet contact tick starts at 0 so the sample's attack is immediate.
//   The measured reference strokes are short (-20 dB within 2-5 ms of the
//   peak, Silent ~11 ms), so body modes are well damped.

import Foundation

public enum BuiltInProfiles {

    public static let defaultID = "creamy"

    public static func profile(id: String) -> SwitchProfile? {
        all.first { $0.id == id }
    }

    /// Menu order.
    public static let all: [SwitchProfile] = [
        creamy, thocky, clacky, clicky, poppy, marbly, silent, plasticy,
    ]

    // MARK: - Helpers

    private typealias M = SwitchProfile.Mode
    private typealias E = SwitchProfile.Event

    private static func impact(_ modes: [M], pulse: Double, noise: Double = 0,
                               noiseDecay: Double = 1, strikes: [SwitchProfile.Strike] = [],
                               body: Bool = true) -> SwitchProfile.Sound {
        .impact(.init(modes: modes, pulseWidthMs: pulse, noise: noise, noiseDecayMs: noiseDecay,
                      strikes: strikes, followsKeyClass: body))
    }

    private static func noise(_ lo: Double, _ hi: Double, attack: Double, decay: Double,
                              grain: Double = 0, body: Bool = false) -> SwitchProfile.Sound {
        .noise(.init(lowHz: lo, highHz: hi, attackMs: attack, decayMs: decay, grain: grain,
                     followsKeyClass: body))
    }

    /// Scales every mode's frequency and T60: a top-out excites the same
    /// cap/housing as the bottom-out but from a lighter, stiffer contact with
    /// the top housing, so it is higher and shorter.
    private static func shifted(_ modes: [M], freq: Double, decay: Double) -> [M] {
        modes.map { M($0.freq * freq, $0.t60Ms * decay, $0.amp) }
    }

    // MARK: - Creamy

    /// NovelKeys Cream (self-lubricating POM linear), tuned against clean
    /// per-key studio samples of that switch rather than the phone comparison
    /// the other presets use. Measured per stroke: the energy peaks at
    /// 2-3 kHz with almost nothing below 700 Hz (centroid ~2.3 kHz), -20 dB
    /// ~6 ms after the peak, then a quiet, dense ring of the plate and case
    /// (-35..-45 dB, mostly 1.5 and 2.5 kHz) that is still above -40 dB ~40 ms
    /// in. The key-up is ~8.5 dB below the key-down, a little darker, rises
    /// over ~3 ms (the stem leaving the bottom housing) and rings longer.
    /// Space and Enter are ~25% lower in pitch at the same energy.
    ///
    /// Three parts per stroke: the keycap and plate (follow key size), the
    /// switch housing itself (the same 2.7 kHz knock on every key, so it stays
    /// put on Space while the keycap drops) and the low-level ring, made of
    /// band-limited noise plus wide modes so it is dense rather than a pitched
    /// ping.
    private static let creamCap: [M] = [
        M(1520, 13, 0.95), M(2040, 13, 0.60), M(2680, 12, 0.25),
    ]
    private static let creamSwitch: [M] = [
        M(1220, 24, 0.16), M(2680, 14, 1.00), M(4200, 5, 0.50), M(5130, 4, 0.70), M(6450, 3, 0.22),
        M(11500, 1.5, 0.05),
    ]
    private static let creamRing: [M] = [
        M(420, 110, 0.15), M(720, 110, 0.30), M(1530, 100, 1.00), M(2550, 90, 0.80),
    ]
    private static let creamUpCap: [M] = [
        M(690, 26, 0.07), M(1185, 30, 0.42), M(1550, 26, 0.45), M(2660, 22, 1.00),
    ]
    private static let creamUpSwitch: [M] = [
        M(2660, 12, 1.00), M(4300, 5, 0.25), M(5130, 4, 0.30), M(6600, 3, 0.15),
    ]
    private static let creamUpRing: [M] = [
        M(440, 110, 0.15), M(660, 110, 0.30), M(1140, 100, 0.70), M(2480, 90, 1.00),
    ]
    static let creamy = SwitchProfile(
        id: "creamy", name: "Creamy", kind: "Linear",
        blurb: "Smooth lubed linear - a soft, rounded clack with a short, airy ring.",
        down: [
            E(0.0, 0.85, impact(creamCap, pulse: 0.30, noise: 0.30, noiseDecay: 0.6), main: true),
            E(0.0, 1.00, impact(creamSwitch, pulse: 0.26, noise: 0.30, noiseDecay: 0.5, body: false)),
            E(0.0, 0.045, impact(creamRing, pulse: 0.30, body: false)),
            E(0.0, 0.065, noise(900, 3500, attack: 3, decay: 35)),
        ],
        up: [
            // the stem sliding off the bottom housing, then the top-out
            E(0.0, 0.06, noise(1200, 4000, attack: 1.5, decay: 1.2)),
            E(2.8, 1.00, impact(creamUpCap, pulse: 0.30, noise: 0.25, noiseDecay: 0.6), main: true),
            E(2.8, 0.45, impact(creamUpSwitch, pulse: 0.26, noise: 0.20, noiseDecay: 0.5, body: false)),
            E(2.8, 0.035, impact(creamUpRing, pulse: 0.30, body: false)),
            E(2.8, 0.050, noise(800, 3200, attack: 3, decay: 35)),
        ],
        upLevel: 0.34, stabRattle: 0.06, lowpassHz: 12000, reflectionGain: 0,
        downLengthMs: 120, upLengthMs: 90, seed: 0xC2EA_0101,
        // The low crest factor lets this preset reach its loudness target
        // where the peakier ones are held back by the limiter; -6.2 dB keeps
        // it at the same SynthLoudness as before the retune (0.078).
        loudnessDB: -6.2, highpassHz: 400)

    // MARK: - Thocky

    /// Deep lubed linear (Capybara / Moon V2 style), PBT caps, foamed case:
    /// a strong low case thump (140-215 Hz) under a darker cap knock. The
    /// body below 450 Hz is deliberately stronger than in the reference
    /// recording, whose phone mic and desk under-represent it; above that
    /// the band balance follows the recording (a dip at 300-800 Hz, the knock
    /// at 1.5-2.5 kHz).
    private static let thockyBody: [M] = [
        M(140, 9, 0.60), M(215, 8, 0.40),
        M(1100, 5, 0.15), M(1500, 4.5, 0.58), M(1900, 4, 1.00), M(2400, 3.6, 0.65),
        M(3100, 3, 0.20), M(4000, 2.5, 0.08), M(6000, 2, 0.40), M(7500, 1.5, 0.80),
    ]
    static let thocky = SwitchProfile(
        id: "thocky", name: "Thocky", kind: "Linear",
        blurb: "Deep, low thock - lubed linears, PBT caps and a foamed case.",
        down: [
            E(0.0, 0.05, noise(1000, 4500, attack: 0.08, decay: 0.3)),
            E(4.0, 1.00, impact(thockyBody, pulse: 0.26, noise: 0.35, noiseDecay: 0.7), main: true),
            E(4.0, 0.15, noise(900, 3500, attack: 0.15, decay: 0.9, body: true)),
        ],
        up: [
            E(0.0, 0.06, noise(1000, 4500, attack: 0.05, decay: 0.3)),
            E(0.5, 1.00, impact(shifted(thockyBody, freq: 1.15, decay: 0.6), pulse: 0.22,
                                noise: 0.25, noiseDecay: 0.6), main: true),
        ],
        upLevel: 0.35, stabRattle: 0.20, lowpassHz: 11000, reflectionGain: 0.10,
        downLengthMs: 150, upLengthMs: 110, seed: 0x7AC0_0102,
        loudnessDB: -3.4)

    // MARK: - Clacky

    /// Unlubed linear, thin ABS caps, aluminium case: a hard, short,
    /// high-pitched plastic-on-plastic hit.
    private static let clackyBody: [M] = [
        M(180, 10, 0.35), M(420, 8, 0.03), M(1150, 9, 0.08), M(1750, 12, 1.00), M(2500, 10, 0.60),
        M(3300, 7, 0.10), M(4400, 5, 0.05), M(5900, 3, 0.15), M(7800, 2.5, 0.45),
        M(10000, 2, 0.35),
    ]
    static let clacky = SwitchProfile(
        id: "clacky", name: "Clacky", kind: "Linear",
        blurb: "Bright, sharp clack - ABS caps on an unlubed linear in a metal case.",
        down: [
            E(0.0, 0.10, noise(2000, 9000, attack: 0.04, decay: 0.25)),
            E(3.0, 1.00, impact(clackyBody, pulse: 0.10, noise: 0.65, noiseDecay: 0.5), main: true),
            E(3.0, 0.30, noise(1800, 10000, attack: 0.04, decay: 0.6, body: true)),
        ],
        up: [
            E(0.0, 0.12, noise(2200, 9000, attack: 0.04, decay: 0.25)),
            E(0.5, 1.00, impact(shifted(clackyBody, freq: 1.12, decay: 0.6), pulse: 0.12,
                                noise: 0.5, noiseDecay: 0.4), main: true),
        ],
        upLevel: 0.40, stabRattle: 0.70, lowpassHz: 15000, reflectionGain: 0.12,
        downLengthMs: 120, upLengthMs: 100, seed: 0xC1AC_0103,
        loudnessDB: -1.5)

    // MARK: - Clicky

    /// Click jacket (Blue style): the jacket snaps down in two parts at
    /// actuation, the stem bottoms out a few ms later, and the jacket snaps
    /// back with a softer click on release.
    private static let jacketClick: [M] = [
        M(3800, 8, 0.08), M(5200, 7, 0.24), M(6600, 6, 0.63), M(8200, 5, 1.00),
        M(10000, 4, 0.67), M(12500, 3, 0.33),
    ]
    private static let clickyBody: [M] = [
        M(180, 10, 1.00), M(1100, 6, 0.02), M(1700, 6, 1.00), M(2400, 5, 0.55),
        M(3300, 4.5, 0.04), M(4500, 3.5, 0.03), M(6500, 2.5, 0.03),
    ]
    static let clicky = SwitchProfile(
        id: "clicky", name: "Clicky", kind: "Clicky",
        blurb: "Click-jacket switch - crisp click on the way down, a softer one on release.",
        down: [
            E(0.0, 0.08, noise(2500, 9000, attack: 0.04, decay: 0.25)),
            E(0.4, 1.00, impact(jacketClick, pulse: 0.05, noise: 0.45, noiseDecay: 0.25,
                                strikes: [.init(1.2, 0.6)], body: false)),
            E(5.5, 0.35, impact(clickyBody, pulse: 0.16, noise: 0.5, noiseDecay: 0.5), main: true),
            E(5.5, 0.15, noise(1800, 9000, attack: 0.05, decay: 0.6, body: true)),
        ],
        up: [
            E(0.0, 0.70, impact(shifted(jacketClick, freq: 0.94, decay: 0.8), pulse: 0.06,
                                noise: 0.3, noiseDecay: 0.2, strikes: [.init(0.9, 0.35)],
                                body: false)),
            E(2.5, 0.35, impact(shifted(clickyBody, freq: 1.12, decay: 0.6), pulse: 0.13,
                                noise: 0.4, noiseDecay: 0.4), main: true),
        ],
        upLevel: 0.50, stabRattle: 0.40, lowpassHz: 18000, reflectionGain: 0.10,
        downLengthMs: 120, upLengthMs: 100, seed: 0xC11C_0104,
        loudnessDB: -0.5)

    // MARK: - Poppy

    /// Long-pole tactile/linear (Tangerine / Holy Panda ish): a punchy,
    /// pitched bottom-out with a defined mid tone and a pronounced, snappy
    /// top-out "pop" on release.
    private static let poppyBody: [M] = [
        M(160, 7, 0.45), M(260, 7, 0.30), M(620, 12.5, 0.25), M(980, 7.2, 0.36), M(1500, 5.4, 0.62),
        M(2300, 4, 1.00), M(3100, 2.9, 0.50), M(4100, 2.2, 0.20), M(5400, 1.8, 0.05),
        M(7500, 1.1, 0.02),
    ]
    static let poppy = SwitchProfile(
        id: "poppy", name: "Poppy", kind: "Tactile",
        blurb: "Punchy, pitched pop - long-pole switch with a snappy top-out on release.",
        down: [
            E(0.0, 0.06, noise(1200, 5000, attack: 0.06, decay: 0.3)),
            E(0.4, 0.06, noise(800, 3500, attack: 0.8, decay: 1.0, grain: 0.4)),
            E(3.5, 1.00, impact(poppyBody, pulse: 0.20, noise: 0.35, noiseDecay: 0.5), main: true),
        ],
        up: [
            E(0.0, 0.05, noise(1200, 5000, attack: 0.05, decay: 0.3)),
            // the stem snaps into the top housing: the same pitched shell, a
            // touch higher, struck harder and shorter
            E(0.6, 1.00, impact(shifted(poppyBody, freq: 1.10, decay: 0.75), pulse: 0.17,
                                noise: 0.3, noiseDecay: 0.4), main: true),
        ],
        upLevel: 0.60, stabRattle: 0.30, lowpassHz: 7000, reflectionGain: 0.10,
        downLengthMs: 120, upLengthMs: 110, seed: 0x9099_0105,
        loudnessDB: -3.9)

    // MARK: - Marbly

    /// Polished, glassy hit, like marbles clacking: a sharp but clean
    /// contact (little noise), a clear high-mid ring and a soft deep
    /// underlayer, no rattle.
    private static let marblyBody: [M] = [
        M(170, 10, 0.32), M(290, 9, 0.07), M(600, 6, 0.05),
        M(1250, 4, 0.58), M(1800, 4, 0.73), M(2600, 6, 1.00), M(3300, 5, 0.31), M(4200, 4, 0.12),
        M(5400, 3, 0.10), M(7200, 2, 0.07),
    ]
    static let marbly = SwitchProfile(
        id: "marbly", name: "Marbly", kind: "Linear",
        blurb: "Clean and glassy, like marbles clacking - a clear ring over a deep base.",
        down: [
            E(0.0, 0.04, noise(2000, 7000, attack: 0.05, decay: 0.2)),
            E(3.0, 1.00, impact(marblyBody, pulse: 0.09, noise: 0.10, noiseDecay: 0.3), main: true),
        ],
        up: [
            E(0.4, 1.00, impact(shifted(marblyBody, freq: 1.08, decay: 0.6), pulse: 0.08,
                                noise: 0.08, noiseDecay: 0.3), main: true),
        ],
        upLevel: 0.35, stabRattle: 0.05, lowpassHz: 13000, reflectionGain: 0.08,
        downLengthMs: 120, upLengthMs: 100, seed: 0x3A2B_0106,
        loudnessDB: -2.0)

    // MARK: - Silent

    /// Dampened silent switch (Gateron Gecko Silent): rubber pads on the
    /// stem soften both ends of travel into a muffled thud with almost no
    /// transient. Shipped ~10 dB below the others on purpose.
    private static let silentBody: [M] = [
        M(130, 40, 1.00), M(210, 36, 0.15), M(330, 30, 0.10), M(520, 22, 0.15), M(800, 18, 0.70),
        M(1150, 14, 0.90), M(1700, 10, 0.55), M(2400, 6, 0.18), M(3400, 4, 0.06), M(5000, 2.5, 0.05),
    ]
    static let silent = SwitchProfile(
        id: "silent", name: "Silent", kind: "Silent",
        blurb: "Dampened silent switch - a soft, muffled thud, much quieter than the rest.",
        down: [
            E(0.0, 0.05, noise(300, 1800, attack: 1.0, decay: 1.5)),
            E(3.0, 1.00, impact(silentBody, pulse: 1.6, noise: 0.3, noiseDecay: 1.2), main: true),
            // the dampened stem's muffled knock: mid-band, with a soft onset
            E(3.0, 0.50, noise(600, 3000, attack: 1.5, decay: 4.5, body: true)),
        ],
        up: [
            E(0.0, 1.00, impact(shifted(silentBody, freq: 1.15, decay: 0.7), pulse: 1.4,
                                noise: 0.5, noiseDecay: 1.0), main: true),
        ],
        upLevel: 0.30, stabRattle: 0.05, lowpassHz: 4500, reflectionGain: 0.05,
        downLengthMs: 120, upLengthMs: 100, seed: 0x5113_0107,
        loudnessDB: -12.6)

    // MARK: - Plastic-y

    /// Cheap hollow plastic case, thin ABS caps: a tinny hit that rings in
    /// the shell's 700-1300 Hz cavity, with a little rattle.
    private static let plasticBody: [M] = [
        M(180, 10, 0.60), M(480, 9, 0.03), M(1100, 10, 0.20), M(1900, 10, 1.00), M(2900, 8, 0.80),
        M(4200, 6, 0.46), M(6000, 4, 0.80), M(8200, 3, 0.80), M(10500, 2, 0.50),
    ]
    static let plasticy = SwitchProfile(
        id: "plasticy", name: "Plastic-y", kind: "Linear",
        blurb: "Hollow plastic case with ABS caps - tinny, ringy and a little rattly.",
        down: [
            E(0.0, 0.10, noise(2000, 10000, attack: 0.04, decay: 0.25)),
            E(3.0, 1.00, impact(plasticBody, pulse: 0.11, noise: 0.6, noiseDecay: 0.5), main: true),
            E(3.0, 0.40, noise(2500, 11000, attack: 0.04, decay: 0.7, body: true)),
            // loose parts in the shell chatter a few ms after the hit
            E(6.5, 0.10, noise(900, 6000, attack: 0.3, decay: 2.0, grain: 0.8)),
        ],
        up: [
            E(0.0, 0.12, noise(2200, 10000, attack: 0.04, decay: 0.25)),
            E(0.5, 1.00, impact(shifted(plasticBody, freq: 1.12, decay: 0.6), pulse: 0.13,
                                noise: 0.5, noiseDecay: 0.4), main: true),
        ],
        upLevel: 0.40, stabRattle: 1.0, lowpassHz: 16000, reflectionGain: 0.12,
        downLengthMs: 130, upLengthMs: 110, seed: 0x9145_0108,
        caseModes: [M(850, 35, 0.9), M(1080, 30, 0.7), M(1300, 25, 0.5)],
        loudnessDB: -2.7)
}
