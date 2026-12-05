// Listening previews: simulate someone typing a string on a keyboard with a
// given sound pack and write the result as a 16-bit stereo WAV. Used by the
// bench tool (`--previews <dir>`) so a human can audition every profile, and
// by the integrator for quick A/B checks. Offline only.

import Foundation

extension SwitchSynth {

    /// Renders `profile` at `sampleRate`, then simulates typing `text`
    /// (realistic inter-key timing, key-ups, shift for capitals, stereo pan by
    /// key position, variant rotation) and writes a 16-bit stereo WAV to `url`.
    public static func renderPreviewWAV(_ profile: SwitchProfile, text: String,
                                        sampleRate: Double, to url: URL) throws {
        let set = render(profile, sampleRate: sampleRate, variantsPerSlot: 6)
        try renderPreviewWAV(set, text: text, to: url, seed: profile.seed)
    }

    /// Same typing simulation for any already-built SoundSet (e.g. an imported
    /// pack). The WAV is written at `set.sampleRate`.
    public static func renderPreviewWAV(_ set: SoundSet, text: String, to url: URL) throws {
        // FNV-1a of the id: a stable seed without touching global state.
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        for b in set.id.utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01B3 }
        try renderPreviewWAV(set, text: text, to: url, seed: h)
    }

    private struct Stroke {
        var time: Double            // seconds
        var keyClass: KeyClass
        var direction: KeyDirection
        var x: Double               // 0 = left edge, 1 = right edge
    }

    private static func renderPreviewWAV(_ set: SoundSet, text: String, to url: URL,
                                         seed: UInt64) throws {
        let sr = set.sampleRate
        var rng = SynthRNG(seed: SynthRNG.seed(seed, 0x7E57))
        let strokes = schedule(text, rng: &rng)

        var tailFrames = 0
        for s in set.samples { tailFrames = max(tailFrames, s.count) }
        let endTime = (strokes.map(\.time).max() ?? 0)
        let frames = Int((endTime + 0.4) * sr) + tailFrames
        var out = [Float](repeating: 0, count: frames * 2)

        var lastVariant = [Int](repeating: -1, count: KeyClass.count * KeyDirection.count)
        let width = 0.6     // matches the engine's default Voicing.stereoWidth

        for s in strokes {
            var slot = slotIndex(s.keyClass, s.direction)
            if set.classSlots.indices.contains(slot), set.classSlots[slot].isEmpty, s.direction == .down {
                slot = slotIndex(.standard, .down)      // engine fallback for empty down slots
            }
            guard set.classSlots.indices.contains(slot), !set.classSlots[slot].isEmpty else { continue }
            let choices = set.classSlots[slot]
            var pick = Int(rng.unit() * Double(choices.count))
            if choices.count > 1 && pick == lastVariant[slot] { pick = (pick + 1) % choices.count }
            lastVariant[slot] = pick
            let sample = set.samples[choices[pick]]

            // Per-press gain jitter (+/-1.5 dB) and equal-power pan, like the engine.
            let gain = pow(10, rng.bipolar() * 1.5 / 20)
            let pan = (s.x * 2 - 1) * width
            let gl = Float(gain * cos((pan + 1) * Double.pi / 4))
            let gr = Float(gain * sin((pan + 1) * Double.pi / 4))
            let start = Int(s.time * sr)
            let n = min(sample.count, frames - start)
            guard n > 0 else { continue }
            out.withUnsafeMutableBufferPointer { o in
                sample.withUnsafeBufferPointer { x in
                    for i in 0..<n {
                        o[(start + i) * 2] += gl * x[i]
                        o[(start + i) * 2 + 1] += gr * x[i]
                    }
                }
            }
        }

        var pk: Float = 0
        for v in out { pk = max(pk, abs(v)) }
        if pk > 0.98 {
            let g = 0.98 / pk
            for i in out.indices { out[i] *= g }
        }
        try SynthWAV.writeStereo16(interleaved: out, sampleRate: sr, to: url)
    }

    /// Turns text into timed key-down/key-up strokes. Timing models an
    /// average typist: ~95 ms between keys with bell-shaped jitter (60-140 ms),
    /// short pauses after words and punctuation, keys held 70-110 ms.
    private static func schedule(_ text: String, rng: inout SynthRNG) -> [Stroke] {
        var strokes: [Stroke] = []
        var t = 0.25
        for ch in text {
            guard let key = typedKey(ch) else { continue }
            let hold = rng.range(0.070, 0.110)
            if key.shift {
                // Touch typists use the shift on the opposite hand.
                let sx = key.x < 0.5 ? 0.88 : 0.08
                let sDown = max(0, t - rng.range(0.035, 0.060))
                strokes.append(Stroke(time: sDown, keyClass: .modifier, direction: .down, x: sx))
                strokes.append(Stroke(time: t + hold + rng.range(0.020, 0.060),
                                      keyClass: .modifier, direction: .up, x: sx))
            }
            strokes.append(Stroke(time: t, keyClass: key.keyClass, direction: .down, x: key.x))
            strokes.append(Stroke(time: t + hold, keyClass: key.keyClass, direction: .up, x: key.x))

            var gap = min(max(0.100 + 0.040 * rng.bell(), 0.060), 0.140)
            if ch == " " || ch == "," || ch == "." { gap += rng.range(0.0, 0.060) }
            if ch == "\n" { gap += 0.25 }
            t += gap
        }
        return strokes.sorted { $0.time < $1.time }
    }

    private struct TypedKey {
        var keyClass: KeyClass
        var x: Double
        var shift: Bool
    }

    /// Approximate ANSI positions (15-unit-wide board, key centres).
    private static func typedKey(_ ch: Character) -> TypedKey? {
        switch ch {
        case " ": return TypedKey(keyClass: .space, x: 0.46, shift: false)
        case "\n", "\r": return TypedKey(keyClass: .enter, x: 0.91, shift: false)
        case "\t": return TypedKey(keyClass: .modifier, x: 0.05, shift: false)
        case "\u{8}", "\u{7F}": return TypedKey(keyClass: .backspace, x: 0.93, shift: false)
        default: break
        }
        let rows: [(plain: String, shifted: String, offset: Double)] = [
            ("`1234567890-=", "~!@#$%^&*()_+", 0.0),
            ("qwertyuiop[]\\", "QWERTYUIOP{}|", 1.5),
            ("asdfghjkl;'", "ASDFGHJKL:\"", 1.75),
            ("zxcvbnm,./", "ZXCVBNM<>?", 2.25),
        ]
        for row in rows {
            if let i = row.plain.firstIndex(of: ch) {
                let col = Double(row.plain.distance(from: row.plain.startIndex, to: i))
                return TypedKey(keyClass: .standard, x: (row.offset + col + 0.5) / 15, shift: false)
            }
            if let i = row.shifted.firstIndex(of: ch) {
                let col = Double(row.shifted.distance(from: row.shifted.startIndex, to: i))
                return TypedKey(keyClass: .standard, x: (row.offset + col + 0.5) / 15, shift: true)
            }
        }
        return nil
    }
}
