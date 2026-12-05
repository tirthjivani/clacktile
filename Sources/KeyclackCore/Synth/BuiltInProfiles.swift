// The built-in switch characters. No recordings ship with the app: every pack
// below is synthesised at load time from these physical descriptions.
//
// Reading guide for the numbers (see SwitchProfile.swift for the model):
//   Mode(freq Hz, T60 ms, relative amp)
//   * 150-500 Hz, T60 40-70 ms: case / thick-keycap body  -> "thock"
//   * 700-2000 Hz: plate and keycap shell                   -> "clack"
//   * 2-5 kHz: thin keycap walls, housing                   -> brightness
//   * click jacket/bar: 2.5-8 kHz, high Q, T60 3-9 ms
//   pulseWidthMs: contact duration. Lubed POM bottoming on nylon ~0.8-1 ms,
//   dry ABS-on-nylon ~0.35-0.45 ms, click bar snap ~0.05 ms, Topre rubber dome
//   cushioned ~1.4 ms, typewriter slug on platen ~0.12 ms.
//   Event times: ms after the key event. A real press reaches actuation a few
//   ms before bottom-out, so the bottom-out is placed 3.5-6.5 ms in; the contact
//   tick (stem leaving its rest / finger meeting the cap) starts at 0 so the
//   sample's attack is immediate.

import Foundation

public enum BuiltInProfiles {

    public static let defaultID = "cream"

    public static func profile(id: String) -> SwitchProfile? {
        all.first { $0.id == id }
    }

    /// Menu order.
    public static let all: [SwitchProfile] = [
        cream, red, black, brown, holyPanda, blue, boxJade, topre, typewriter,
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

    // MARK: - Linear

    /// Lubed POM linear on a PBT set: deep, round, marbly.
    private static let creamBody: [M] = [
        // case / thick PBT body
        M(180, 45, 0.25), M(300, 40, 0.45), M(450, 34, 0.42),
        // plate and keycap shell, well damped
        M(720, 24, 0.65), M(1050, 19, 0.80), M(1500, 15, 0.90), M(2100, 12, 0.70),
        M(2900, 9, 0.45), M(3900, 7, 0.25),
    ]
    static let cream = SwitchProfile(
        id: "cream", name: "Cream", kind: "Linear",
        blurb: "Self-lubricating POM linear - deep, smooth, marbly thock.",
        down: [
            E(0.0, 0.10, noise(1500, 7000, attack: 0.05, decay: 0.35)),
            E(4.0, 1.00, impact(creamBody, pulse: 0.38, noise: 0.5, noiseDecay: 0.9), main: true),
            E(4.0, 0.25, noise(800, 5000, attack: 0.1, decay: 1.0, body: true)),
        ],
        up: [
            E(0.0, 0.12, noise(1200, 6000, attack: 0.05, decay: 0.3)),
            E(0.6, 1.00, impact(shifted(creamBody, freq: 1.20, decay: 0.5), pulse: 0.28,
                                noise: 0.3, noiseDecay: 0.8), main: true),
        ],
        upLevel: 0.50, stabRattle: 0.25, lowpassHz: 7000, reflectionGain: 0.14,
        downLengthMs: 170, upLengthMs: 120, seed: 0xC2EA_0001)

    /// Cherry-style light linear, thin ABS caps: lighter, brighter, some clack
    /// and a faint spring ping.
    private static let redBody: [M] = [
        M(350, 30, 0.20), M(600, 25, 0.30),
        M(1100, 22, 0.60), M(1650, 18, 0.85), M(2300, 16, 1.00), M(3100, 13, 0.85),
        M(4100, 10, 0.60), M(5400, 7, 0.35), M(7000, 5, 0.15),
    ]
    private static let cherrySpring: SwitchProfile.Sound =
        impact([M(5300, 70, 1.0), M(7900, 45, 0.4)], pulse: 0.08, body: false)
    static let red = SwitchProfile(
        id: "red", name: "Red", kind: "Linear",
        blurb: "Light linear with ABS caps - quick, bright, a little clacky.",
        down: [
            E(0.0, 0.16, noise(2000, 8000, attack: 0.05, decay: 0.3)),
            E(3.5, 1.00, impact(redBody, pulse: 0.17, noise: 0.6, noiseDecay: 0.6), main: true),
            E(3.5, 0.35, noise(1500, 9000, attack: 0.05, decay: 0.8, body: true)),
            E(3.8, 0.02, cherrySpring),
        ],
        up: [
            E(0.0, 0.20, noise(2500, 9000, attack: 0.05, decay: 0.3)),
            E(0.5, 1.00, impact(shifted(redBody, freq: 1.15, decay: 0.55), pulse: 0.14,
                                noise: 0.5, noiseDecay: 0.5), main: true),
            E(0.8, 0.01, cherrySpring),
        ],
        upLevel: 0.60, stabRattle: 0.80, lowpassHz: 10500, reflectionGain: 0.16,
        downLengthMs: 150, upLengthMs: 110, seed: 0x2ED0_0002)

    /// Heavy linear: the stiff spring softens the bottom-out but slams the
    /// stem back up, so the upstroke is loud; unlubed spring rings.
    private static let blackBody: [M] = [
        M(230, 44, 0.30), M(380, 38, 0.45), M(600, 30, 0.50),
        M(950, 24, 0.65), M(1400, 19, 0.75), M(2000, 15, 0.70), M(2800, 11, 0.50),
        M(3800, 8, 0.30), M(5000, 6, 0.15),
    ]
    private static let heavySpring: SwitchProfile.Sound =
        impact([M(4700, 85, 1.0), M(6900, 55, 0.35)], pulse: 0.08, body: false)
    static let black = SwitchProfile(
        id: "black", name: "Black", kind: "Linear",
        blurb: "Heavy linear - deeper bottom-out, firm upstroke, a hint of spring.",
        down: [
            E(0.0, 0.12, noise(1800, 7000, attack: 0.06, decay: 0.35)),
            E(5.0, 1.00, impact(blackBody, pulse: 0.28, noise: 0.5, noiseDecay: 0.8), main: true),
            E(5.0, 0.25, noise(1000, 6000, attack: 0.08, decay: 1.0, body: true)),
            E(5.2, 0.028, heavySpring),
        ],
        up: [
            E(0.0, 0.15, noise(2000, 8000, attack: 0.05, decay: 0.3)),
            E(0.5, 1.00, impact(shifted(blackBody, freq: 1.15, decay: 0.55), pulse: 0.20,
                                noise: 0.4, noiseDecay: 0.7), main: true),
            E(0.7, 0.014, heavySpring),
        ],
        upLevel: 0.70, stabRattle: 0.80, lowpassHz: 8500, reflectionGain: 0.15,
        downLengthMs: 180, upLengthMs: 130, seed: 0xB1AC_0003)

    // MARK: - Tactile

    /// Soft, rounded bump: a light friction scrape before a mid-bright
    /// bottom-out.
    private static let brownBody: [M] = [
        M(330, 34, 0.20), M(560, 28, 0.35),
        M(900, 24, 0.60), M(1350, 20, 0.80), M(1950, 16, 0.90), M(2700, 13, 0.70),
        M(3600, 10, 0.45), M(4800, 7, 0.25),
    ]
    static let brown = SwitchProfile(
        id: "brown", name: "Brown", kind: "Tactile",
        blurb: "Gentle tactile bump - soft scratch, then a mid-toned bottom-out.",
        down: [
            E(0.0, 0.12, noise(1800, 7000, attack: 0.05, decay: 0.3)),
            E(0.5, 0.10, noise(900, 4500, attack: 1.5, decay: 1.8, grain: 0.5)),
            E(5.5, 1.00, impact(brownBody, pulse: 0.22, noise: 0.55, noiseDecay: 0.7), main: true),
            E(5.5, 0.30, noise(1200, 7000, attack: 0.06, decay: 0.9, body: true)),
            E(5.8, 0.02, cherrySpring),
        ],
        up: [
            E(0.0, 0.07, noise(900, 4500, attack: 1.0, decay: 1.2, grain: 0.5)),
            E(3.0, 1.00, impact(shifted(brownBody, freq: 1.15, decay: 0.55), pulse: 0.17,
                                noise: 0.4, noiseDecay: 0.6), main: true),
            E(3.0, 0.15, noise(2000, 8000, attack: 0.05, decay: 0.3)),
        ],
        upLevel: 0.55, stabRattle: 0.70, lowpassHz: 9500, reflectionGain: 0.15,
        downLengthMs: 160, upLengthMs: 120, seed: 0xB20F_0004)

    /// Strong, sharp bump and a bassy, forceful bottom-out; pronounced top-out.
    private static let pandaBody: [M] = [
        M(170, 50, 0.35), M(280, 44, 0.60), M(420, 36, 0.55), M(640, 28, 0.50),
        M(950, 21, 0.85), M(1350, 16, 0.95), M(1900, 13, 0.80), M(2700, 9, 0.55),
        M(3700, 7, 0.30),
    ]
    static let holyPanda = SwitchProfile(
        id: "holypanda", name: "Holy Panda", kind: "Tactile",
        blurb: "Big, sharp tactile bump with a bassy, punchy bottom-out.",
        down: [
            E(0.0, 0.12, noise(1800, 7000, attack: 0.05, decay: 0.3)),
            E(0.3, 0.16, noise(700, 3500, attack: 0.8, decay: 1.4, grain: 0.6)),
            E(1.8, 0.12, impact([M(1800, 8, 1.0), M(2700, 6, 0.7), M(3900, 5, 0.4)],
                                pulse: 0.2, noise: 0.3, noiseDecay: 0.3, body: false)),
            E(6.0, 1.00, impact(pandaBody, pulse: 0.34, noise: 0.55, noiseDecay: 0.9), main: true),
            E(6.0, 0.25, noise(800, 5000, attack: 0.1, decay: 1.0, body: true)),
        ],
        up: [
            E(0.0, 0.10, noise(700, 3500, attack: 0.8, decay: 1.0, grain: 0.6)),
            E(3.0, 1.00, impact(shifted(pandaBody, freq: 1.20, decay: 0.55), pulse: 0.28,
                                noise: 0.35, noiseDecay: 0.7), main: true),
            E(3.0, 0.12, noise(1800, 7000, attack: 0.05, decay: 0.3)),
        ],
        upLevel: 0.68, stabRattle: 0.30, lowpassHz: 7500, reflectionGain: 0.15,
        downLengthMs: 190, upLengthMs: 140, seed: 0x9A2D_0005)

    // MARK: - Clicky

    /// Click jacket: the jacket snaps down in two parts ("cli-ck") at
    /// actuation, the stem bottoms out a few ms later, and the jacket snaps
    /// back up with a softer click on release.
    private static let jacketClick: [M] = [
        M(3000, 14, 0.40), M(3900, 12, 0.80), M(4900, 11, 1.00), M(6300, 8, 0.65), M(7800, 6, 0.35),
    ]
    static let blue = SwitchProfile(
        id: "blue", name: "Blue", kind: "Clicky",
        blurb: "Click-jacket clicky - two-part click down, softer click on release.",
        down: [
            E(0.0, 0.10, noise(2000, 8000, attack: 0.05, decay: 0.3)),
            E(0.4, 1.00, impact(jacketClick, pulse: 0.07, noise: 0.45, noiseDecay: 0.3,
                                strikes: [.init(1.3, 0.65)], body: false)),
            E(6.5, 0.40, impact(redBody, pulse: 0.20, noise: 0.6, noiseDecay: 0.6), main: true),
            E(6.5, 0.22, noise(1500, 9000, attack: 0.05, decay: 0.8, body: true)),
            E(6.8, 0.02, cherrySpring),
        ],
        up: [
            E(0.0, 0.55, impact(shifted(jacketClick, freq: 0.93, decay: 0.8), pulse: 0.08,
                                noise: 0.3, noiseDecay: 0.25, strikes: [.init(0.9, 0.4)],
                                body: false)),
            E(3.0, 0.40, impact(shifted(redBody, freq: 1.15, decay: 0.55), pulse: 0.15,
                                noise: 0.5, noiseDecay: 0.5), main: true),
            E(3.2, 0.01, cherrySpring),
        ],
        upLevel: 0.60, stabRattle: 0.80, lowpassHz: 11000, reflectionGain: 0.15,
        downLengthMs: 160, upLengthMs: 120, seed: 0xB10E_0006)

    /// Click bar: one crisp, loud, sharp click (no jacket travel, so a single
    /// contact), with a lightly ringing bar; clicks on release too.
    private static let barClick: [M] = [
        M(1900, 18, 0.35), M(2500, 11, 0.60), M(3300, 10, 0.95), M(4300, 9, 1.00),
        M(5600, 7, 0.60), M(7100, 5, 0.30),
    ]
    private static let boxBody: [M] = [
        M(380, 34, 0.25), M(680, 28, 0.40),
        M(1150, 21, 0.65), M(1700, 17, 0.85), M(2400, 14, 0.90), M(3300, 11, 0.65),
        M(4400, 8, 0.40), M(5800, 6, 0.20),
    ]
    static let boxJade = SwitchProfile(
        id: "boxjade", name: "Box Jade", kind: "Clicky",
        blurb: "Click-bar clicky - one crisp, loud snap down and up.",
        down: [
            E(0.0, 0.08, noise(2000, 8000, attack: 0.05, decay: 0.3)),
            E(0.3, 1.00, impact(barClick, pulse: 0.05, noise: 0.15, noiseDecay: 0.2, body: false)),
            E(5.5, 0.30, impact(boxBody, pulse: 0.20, noise: 0.6, noiseDecay: 0.6), main: true),
            E(5.5, 0.20, noise(1500, 9000, attack: 0.05, decay: 0.8, body: true)),
            E(5.7, 0.015, cherrySpring),
        ],
        up: [
            E(0.0, 0.80, impact(shifted(barClick, freq: 1.05, decay: 0.9), pulse: 0.05,
                                noise: 0.2, noiseDecay: 0.2, body: false)),
            E(2.5, 0.30, impact(shifted(boxBody, freq: 1.15, decay: 0.55), pulse: 0.15,
                                noise: 0.5, noiseDecay: 0.5), main: true),
        ],
        upLevel: 0.62, stabRattle: 0.70, lowpassHz: 12000, reflectionGain: 0.15,
        downLengthMs: 150, upLengthMs: 120, seed: 0xB0C5_0007)

    // MARK: - Electro-capacitive

    /// Rubber dome + conical spring + slider: the dome buckles (soft pop),
    /// the slider bottoms out cushioned (wide pulse, low modes), and the
    /// slider's return to the housing top gives Topre its audible "thock up".
    private static let topreBody: [M] = [
        // rubber-cushioned: low modes heavily damped
        M(170, 24, 0.40), M(270, 22, 0.65), M(400, 19, 0.60), M(600, 15, 0.60),
        // thick PBT cap + housing
        M(900, 13, 1.00), M(1250, 11, 0.95), M(1750, 8, 0.70), M(2500, 6, 0.35),
    ]
    static let topre = SwitchProfile(
        id: "topre", name: "Topre", kind: "Topre",
        blurb: "Electro-capacitive rubber dome - muted, cushioned, deep thock.",
        down: [
            E(0.0, 0.12, noise(200, 1600, attack: 0.6, decay: 1.5)),
            E(0.0, 0.12, impact([M(240, 20, 1.0), M(420, 15, 0.6)], pulse: 2.0)),
            E(4.5, 1.00, impact(topreBody, pulse: 0.45, noise: 0.45, noiseDecay: 0.9), main: true),
            E(4.5, 0.12, noise(500, 3000, attack: 0.2, decay: 0.9, body: true)),
        ],
        up: [
            E(0.0, 1.00, impact(shifted(topreBody, freq: 1.25, decay: 0.70), pulse: 0.40,
                                noise: 0.25, noiseDecay: 1.0), main: true),
            E(0.0, 0.12, noise(200, 1500, attack: 0.5, decay: 1.5)),
        ],
        upLevel: 0.62, stabRattle: 0.40, lowpassHz: 6000, reflectionGain: 0.12,
        downLengthMs: 130, upLengthMs: 110, seed: 0x70E2_0008)

    // MARK: - Vintage

    /// Manual typewriter (bell-free): key lever thud, then the type slug hits
    /// the platen ~15 ms later and the steel typebar rings inharmonically;
    /// on release the lever returns and the bar falls back onto its felt rest.
    private static let typebarMetal: [M] = [
        M(180, 45, 0.35), M(310, 35, 0.30), M(760, 90, 0.30), M(1630, 110, 0.55),
        M(2480, 130, 1.00), M(3370, 110, 0.75), M(4620, 85, 0.55), M(6050, 60, 0.35),
        M(7900, 40, 0.18),
    ]
    static let typewriter = SwitchProfile(
        id: "typewriter", name: "Typewriter", kind: "Vintage",
        blurb: "Manual typewriter - lever thunk and a metallic slug strike, no bell.",
        down: [
            E(0.0, 0.15, noise(1500, 8000, attack: 0.05, decay: 0.4)),
            E(3.0, 0.35, impact([M(140, 40, 0.6), M(260, 30, 1.0), M(430, 22, 0.6), M(700, 15, 0.3)],
                                pulse: 1.2, noise: 0.3, noiseDecay: 1.0)),
            E(13.0, 1.00, impact(typebarMetal, pulse: 0.12, noise: 0.6, noiseDecay: 0.5,
                                 body: false), main: true),
            E(13.0, 0.50, noise(2500, 11000, attack: 0.03, decay: 0.7)),
            E(22.0, 0.10, impact([M(3100, 30, 1.0), M(4300, 25, 0.7)], pulse: 0.1, body: false)),
        ],
        up: [
            E(0.0, 0.60, impact([M(200, 30, 0.6), M(350, 25, 1.0), M(600, 18, 0.6), M(1000, 12, 0.3)],
                                pulse: 0.6, noise: 0.3, noiseDecay: 0.8), main: true),
            E(28.0, 0.45, impact([M(220, 30, 0.8), M(380, 25, 1.0), M(1700, 60, 0.3), M(2600, 70, 0.4)],
                                 pulse: 0.5, noise: 0.2, noiseDecay: 1.0, body: false)),
            E(0.0, 0.12, noise(1500, 8000, attack: 0.05, decay: 0.4)),
            E(1.0, 0.30, impact([M(1900, 25, 1.0), M(2900, 20, 0.7), M(4100, 15, 0.4)],
                                pulse: 0.15, noise: 0.3, noiseDecay: 0.4, body: false)),
        ],
        upLevel: 0.55, stabRattle: 0.50, lowpassHz: 12000, reflectionGain: 0.20,
        downLengthMs: 260, upLengthMs: 200, seed: 0x7E9E_0009)
}
