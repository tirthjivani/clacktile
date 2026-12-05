// Offline renderer: SwitchProfile -> SoundSet.
//
// Runs once per pack load on a background queue (never on the audio or
// event-tap threads). The output is plain mono Float arrays that the audio
// engine copies into its fixed sample bank, so nothing here affects runtime
// RAM after `AudioEngine.load` returns.
//
// Pure function of (profile, sampleRate, variantsPerSlot): no global mutable
// state, every random number comes from a generator seeded by the profile seed
// and the (class, direction, variant) triple, so renders are bit-identical and
// concurrent calls are safe. Scratch memory is owned by one `VoiceRenderer`
// per call and reused for every voice of that call.

import Foundation

public enum SwitchSynth {

    /// Hard cap on any rendered sample.
    static let maxLengthMs = 260.0
    /// Every sample's peak stays at or below this after normalisation.
    static let peakCeiling = 0.89
    /// Target weighted RMS (first 50 ms of a standard key-down) for a profile
    /// with `loudnessDB` = 0. Chosen so that every built-in profile reaches
    /// its own target (`targetLoudness` * 10^(loudnessDB/20)) with at most
    /// ~3 dB of limiting on its single loudest transient: the profiles' small
    /// trims (-0.5 to -3.9 dB; Silent -12.6 dB, i.e. ~10 dB below the rest)
    /// then come out as intended instead of being flattened by the peak cap
    /// (only Marbly, the peakiest, lands ~0.4 dB short of its target).
    static let targetLoudness = 0.160
    static let loudnessWindow = 0.050

    /// Deterministic (seeded) render of every slot. Finishes well under
    /// 300 ms for any built-in profile at 96 kHz on Apple Silicon.
    /// Never call this on the RT/tap thread.
    public static func render(_ profile: SwitchProfile, sampleRate: Double,
                              variantsPerSlot: Int = 6) -> SoundSet {
        let sr = sampleRate.isFinite ? min(max(sampleRate, 8000), 384_000) : 48_000
        let variants = max(1, variantsPerSlot)
        let renderer = VoiceRenderer(sampleRate: sr)

        let slotCount = KeyClass.count * KeyDirection.count
        var samples: [[Float]] = []
        samples.reserveCapacity(slotCount * variants)
        var classSlots = [[Int]](repeating: [], count: slotCount)

        for keyClass in KeyClass.allCases {
            for direction in KeyDirection.allCases {
                let slot = slotIndex(keyClass, direction)
                for v in 0..<variants {
                    classSlots[slot].append(samples.count)
                    samples.append(renderer.render(profile, keyClass, direction, variant: v))
                }
            }
        }

        normalise(&samples, classSlots: classSlots, profile: profile, sampleRate: sr)

        return SoundSet(id: "builtin:" + profile.id, name: profile.name, sampleRate: sr,
                        samples: samples, classSlots: classSlots)
    }

    /// Balances key-up against key-down, then applies one gain to the whole
    /// pack so every profile has about the same perceived loudness (switching
    /// packs should not jump in volume), without letting any sample exceed
    /// `peakCeiling`.
    private static func normalise(_ samples: inout [[Float]], classSlots: [[Int]],
                                  profile: SwitchProfile, sampleRate sr: Double) {
        func peak(_ s: [Float]) -> Double {
            var m: Float = 0
            for x in s { m = max(m, abs(x)) }
            return Double(m)
        }
        func meanPeak(_ idx: [Int]) -> Double {
            idx.isEmpty ? 0 : idx.reduce(0.0) { $0 + peak(samples[$1]) } / Double(idx.count)
        }

        let stdDown = classSlots[slotIndex(.standard, .down)]
        let stdUp = classSlots[slotIndex(.standard, .up)]
        let downPeak = meanPeak(stdDown), upPeak = meanPeak(stdUp)
        let upScale = upPeak > 0 && downPeak > 0 ? profile.upLevel * downPeak / upPeak : 1

        var isUp = [Bool](repeating: false, count: samples.count)
        for keyClass in KeyClass.allCases {
            for i in classSlots[slotIndex(keyClass, .up)] { isUp[i] = true }
        }

        // SynthLoudness of the standard key-down, as power mean over variants.
        var power = 0.0
        for i in stdDown {
            let l = SynthLoudness.weightedRMS(samples[i], sampleRate: sr, window: loudnessWindow)
            power += l * l
        }
        let loudness = stdDown.isEmpty ? 0 : sqrt(power / Double(stdDown.count))
        let target = targetLoudness * pow(10, profile.loudnessDB / 20)
        var gain = loudness > 0 ? target / loudness : 1

        // Keystrokes have a very high crest factor (~20 dB) and the single
        // loudest of the 60 variants (usually a stabilised key's double
        // strike) would otherwise dictate the gain of the whole pack, leaving
        // transient-heavy profiles several dB quieter than the rest. Instead
        // the gain may push that loudest sample up to `limiterMaxOver` above
        // the ceiling, and a soft knee squashes only those few top samples
        // (a ~1 ms transient losing at most ~3 dB is inaudible; it is what
        // any recording chain's limiter does). The asymptote is the ceiling,
        // so the contract "peak <= peakCeiling" holds for every sample.
        var maxPeak = 0.0
        for i in samples.indices { maxPeak = max(maxPeak, peak(samples[i]) * (isUp[i] ? upScale : 1)) }
        if maxPeak > 0 && maxPeak * gain > peakCeiling * limiterMaxOver {
            gain = peakCeiling * limiterMaxOver / maxPeak
        }

        let knee = Float(limiterKnee), span = Float(peakCeiling - limiterKnee)
        for i in samples.indices {
            let g = Float(gain * (isUp[i] ? upScale : 1))
            // Gain first, then the look-ahead limiter brings every peak down to
            // the knee without distortion; the soft knee below is a safety net.
            if g != 1 { for j in samples[i].indices { samples[i][j] *= g } }
            lookaheadLimit(&samples[i], ceiling: Float(peakCeiling) * 0.985, sampleRate: sr)
            samples[i].withUnsafeMutableBufferPointer { b in
                for j in b.indices {
                    let x = b[j]
                    let a = abs(x)
                    if a > knee {
                        // Unity slope at the knee (tanh'(0) = 1), so no kink.
                        let y = knee + span * Float(tanh(Double((a - knee) / span)))
                        b[j] = x < 0 ? -y : y
                    } else {
                        b[j] = x
                    }
                }
            }
        }
    }

    /// Safety soft knee (linear below this). The look-ahead limiter already
    /// keeps peaks under 0.985 x ceiling, so this almost never engages.
    static let limiterKnee = 0.86
    /// How far above the ceiling the loudest sample may be driven before the
    /// look-ahead limiter: 4.0 = +12 dB. The limiter turns the gain down
    /// smoothly around each transient instead of reshaping the waveform, so
    /// this buys loudness without audible distortion.
    static let limiterMaxOver = 4.0
    /// Look-ahead limiter timing: gain starts dropping this long before a
    /// peak, is held this long after it, and is smoothed over `lookahead`.
    static let limiterLookahead = 0.0004
    static let limiterHold = 0.0006

    /// Look-ahead peak limiter (offline, O(n)). Gain at sample n is the box
    /// average (radius r) of the sliding minimum (window [m-hold, m+ahead])
    /// of the per-sample required gain min(1, ceiling/|x|). Because r <= ahead
    /// and r <= hold, every value in the average is <= the required gain at
    /// n, so |x[n] * g[n]| <= ceiling exactly, with no waveshaping.
    static func lookaheadLimit(_ b: inout [Float], ceiling: Float, sampleRate sr: Double) {
        let n = b.count
        guard n > 0 else { return }
        var need = [Float](repeating: 1, count: n)
        var anyOver = false
        for i in 0..<n {
            let a = abs(b[i])
            if a > ceiling { need[i] = ceiling / a; anyOver = true }
        }
        guard anyOver else { return }
        let ahead = max(1, Int(limiterLookahead * sr))
        let hold = max(ahead, Int(limiterHold * sr))
        // Sliding minimum over [m - hold, m + ahead] with a monotonic deque.
        var gmin = [Float](repeating: 1, count: n)
        var dq = [Int](); dq.reserveCapacity(hold + ahead + 2)
        var head = 0
        var next = 0
        for m in 0..<n {
            let hi = min(n - 1, m + ahead)
            while next <= hi {
                while dq.count > head && need[dq[dq.count - 1]] >= need[next] { dq.removeLast() }
                dq.append(next); next += 1
            }
            while dq[head] < m - hold { head += 1 }
            gmin[m] = need[dq[head]]
            if head > 4096 { dq.removeFirst(head); head = 0 }
        }
        // Box average of radius r = ahead (edges treated as gain 1 only
        // outside the buffer, where there is no signal to protect).
        let r = ahead
        var sum: Double = 0
        for k in 0...min(n - 1, r) { sum += Double(gmin[k]) }
        sum += Double(max(0, r - (n - 1)))   // pad past the end with 1
        let width = Double(2 * r + 1)
        for i in 0..<n {
            // window [i-r, i+r]; values outside [0, n) count as 1
            let lowPad = max(0, r - i)
            let g = Float((sum + Double(lowPad)) / width)
            b[i] *= min(g, gmin[i])
            // slide: add i+r+1, remove i-r
            let add = i + r + 1
            sum += add < n ? Double(gmin[add]) : 1
            let rem = i - r
            if rem >= 0 { sum -= Double(gmin[rem]) }
        }
    }
}

// MARK: - Key-class shaping

/// How a key's size changes its sound. Larger keycaps are heavier and longer,
/// so their modes are lower and ring longer; their contact with the plate is
/// spread over a wider area (a softer, wider pulse). Stabilised keys bottom
/// out on two stems plus a wire, so the impact is doubled ("flam") and the
/// wire rattles in its housings.
struct SynthClassShape {
    var freq: Double      // multiplier on body mode frequencies
    var decay: Double     // multiplier on body mode T60
    var gain: Double      // multiplier on body event levels
    var length: Double    // multiplier on rendered length
    var pulse: Double     // multiplier on body contact width
    var stabilised: Bool
    var rattle: Double    // stabiliser rattle amount (times profile.stabRattle)

    static func of(_ keyClass: KeyClass) -> SynthClassShape {
        switch keyClass {
        case .standard:
            return SynthClassShape(freq: 1.00, decay: 1.00, gain: 1.00, length: 1.00, pulse: 1.00,
                              stabilised: false, rattle: 0)
        case .modifier:   // 1.25-1.75u caps: a touch lower, a touch longer
            return SynthClassShape(freq: 0.93, decay: 1.08, gain: 1.00, length: 1.05, pulse: 1.06,
                              stabilised: false, rattle: 0)
        case .backspace:  // 2u, stabilised
            return SynthClassShape(freq: 0.86, decay: 1.20, gain: 1.06, length: 1.15, pulse: 1.12,
                              stabilised: true, rattle: 0.8)
        case .enter:      // 2.25u, stabilised
            return SynthClassShape(freq: 0.83, decay: 1.25, gain: 1.08, length: 1.20, pulse: 1.15,
                              stabilised: true, rattle: 0.9)
        case .space:      // 6.25u bar: lowest, longest, most stabiliser noise
            return SynthClassShape(freq: 0.68, decay: 1.50, gain: 1.12, length: 1.40, pulse: 1.30,
                              stabilised: true, rattle: 1.3)
        }
    }
}

// MARK: - Voice renderer

/// Owns the scratch buffers for one `render` call. Not shared between threads.
private final class VoiceRenderer {
    let sr: Double
    let capacity: Int        // frames in the longest possible sample
    let excCapacity: Int     // frames in the longest possible excitation
    let mix: UnsafeMutablePointer<Double>
    let scratch: UnsafeMutablePointer<Double>
    let dry: UnsafeMutablePointer<Double>
    let exc: UnsafeMutablePointer<Double>

    init(sampleRate: Double) {
        sr = sampleRate
        capacity = Int(SwitchSynth.maxLengthMs * 0.001 * sampleRate) + 16
        excCapacity = Int(0.040 * sampleRate) + 16
        mix = .allocate(capacity: capacity)
        scratch = .allocate(capacity: capacity)
        dry = .allocate(capacity: capacity)
        exc = .allocate(capacity: excCapacity)
    }

    deinit {
        mix.deallocate()
        scratch.deallocate()
        dry.deallocate()
        exc.deallocate()
    }

    @inline(__always) func frames(ms: Double) -> Int { Int((ms * 0.001 * sr).rounded()) }

    func render(_ p: SwitchProfile, _ keyClass: KeyClass, _ direction: KeyDirection,
                variant: Int) -> [Float] {
        let shape = SynthClassShape.of(keyClass)
        var rng = SynthRNG(seed: SynthRNG.seed(p.seed, UInt64(keyClass.rawValue),
                                               UInt64(direction.rawValue), UInt64(variant)))
        let events = direction == .down ? p.down : p.up
        let baseMs = (direction == .down ? p.downLengthMs : p.upLengthMs) * shape.length
        let total = min(capacity, frames(ms: min(baseMs, SwitchSynth.maxLengthMs)))
        SynthBuffer.zero(mix, count: total)

        // Press force varies from stroke to stroke. A harder press reaches the
        // bottom sooner and excites slightly higher modes; this correlated
        // variation is what makes repeated presses sound human rather than
        // independently randomised.
        let force = rng.bell() * 0.5
        let timeScale = 1 - 0.12 * force
        let brightness = 1 + 0.025 * force

        var mainTime = 0.0, mainLevel = 0.0
        for (i, e) in events.enumerated() {
            var t = e.timeMs * timeScale
            if i > 0 && e.timeMs > 0 { t += rng.bipolar() * 0.5 }
            t = max(0, t)
            var level = e.level * rng.jitter(0.12)
            let flam = shape.stabilised && e.isMain
            let len: Int
            switch e.sound {
            case .impact(let imp):
                if imp.followsKeyClass { level *= shape.gain }
                len = renderImpact(imp, shape: shape, flam: flam, brightness: brightness,
                                   available: total - frames(ms: t), rng: &rng)
            case .noise(let nb):
                if nb.followsKeyClass { level *= shape.gain }
                len = renderNoise(nb, shape: shape, available: total - frames(ms: t), rng: &rng)
            }
            if e.isMain { mainTime = t; mainLevel = level }
            addScratch(count: len, at: frames(ms: t), level: level)
        }

        if shape.stabilised && p.stabRattle > 0 && mainLevel > 0 {
            addStabiliserNoise(direction, shape: shape, amount: p.stabRattle,
                               mainTime: mainTime, mainLevel: mainLevel, total: total, rng: &rng)
        }

        return finish(p, shape: shape, direction: direction, total: total, rng: &rng)
    }

    /// Peak-normalises scratch[0..<count] to `level` and adds it at `offset`.
    private func addScratch(count: Int, at offset: Int, level: Double) {
        guard count > 0 else { return }
        let pk = SynthBuffer.peak(scratch, count: count)
        guard pk > 1e-12 else { return }
        let g = level / pk
        let dst = mix + offset
        for i in 0..<count { dst[i] += g * scratch[i] }
    }

    // MARK: Impact

    /// Renders one impact into `scratch`; returns the frame count written.
    private func renderImpact(_ imp: SwitchProfile.Impact, shape: SynthClassShape, flam: Bool,
                              brightness: Double, available: Int,
                              rng: inout SynthRNG) -> Int {
        guard available > 0 else { return 0 }
        let body = imp.followsKeyClass
        let fScale = body ? shape.freq * brightness : 1
        let dScale = body ? shape.decay : 1
        let widthMs = imp.pulseWidthMs * (body ? shape.pulse : 1) * rng.jitter(0.10)
        let pulseN = max(2, frames(ms: widthMs))

        // --- excitation ---
        let noiseTau = max(1.0, imp.noiseDecayMs * 0.001 * sr)
        let noiseN = imp.noise > 0 ? min(excCapacity, Int(noiseTau * 6)) : 0
        var maxOffset = 0
        for s in imp.strikes { maxOffset = max(maxOffset, frames(ms: s.offsetMs * 1.1)) }
        if flam { maxOffset = max(maxOffset, frames(ms: 2.4)) }
        let excN = min(excCapacity, maxOffset + max(pulseN, noiseN) + 1)
        SynthBuffer.zero(exc, count: excN)

        addPulse(at: 0, width: pulseN, gain: 1, count: excN)
        for s in imp.strikes {
            let off = frames(ms: s.offsetMs * rng.jitter(0.08))
            addPulse(at: off, width: max(2, Int(Double(pulseN) * rng.jitter(0.1))),
                     gain: s.gain * rng.jitter(0.10), count: excN)
        }
        if flam {
            // The far stem of a stabilised key lands a moment after the near one.
            addPulse(at: frames(ms: rng.range(0.6, 2.2)), width: pulseN,
                     gain: rng.range(0.40, 0.75), count: excN)
        }
        if noiseN > 0 {
            // Noise std normalised so `noise` = 1 has the same low-frequency
            // spectral density as the unit-area pulse, at any sample rate:
            // E|N(f)|^2 = sigma^2 * (energy length in samples) = noiseTau/2.
            let sigma = imp.noise / sqrt(noiseTau / 2)
            let decay = exp(-1 / noiseTau)
            var env = 1.0
            for i in 0..<min(noiseN, excN) {
                exc[i] += sigma * env * rng.bipolar() * 1.732   // uniform -> unit variance
                env *= decay
            }
        }

        // --- modal bank ---
        var maxT60 = 0.0
        for m in imp.modes { maxT60 = max(maxT60, m.t60Ms) }
        let len = min(available, excN + frames(ms: maxT60 * dScale * 1.25 * 1.1))
        SynthBuffer.zero(scratch, count: len)
        for m in imp.modes {
            let f = m.freq * fScale * rng.jitter(0.025)
            let t60 = m.t60Ms * dScale * rng.jitter(0.10) * 0.001
            let a = m.amp * rng.jitter(0.15)
            SynthResonator.add(freq: f, t60: t60, amp: a, sampleRate: sr,
                          exc: exc, excCount: excN, out: scratch, count: len)
        }
        return len
    }

    /// Adds a raised-cosine pulse of unit area (times gain) into `exc`.
    private func addPulse(at offset: Int, width: Int, gain: Double, count: Int) {
        guard offset < count else { return }
        let n = min(width, count - offset)
        let k = 2 * Double.pi / Double(width)
        let g = gain / Double(width)          // sum of (1 - cos) over width = width
        for i in 0..<n { exc[offset + i] += g * (1 - cos(k * (Double(i) + 0.5))) }
    }

    // MARK: Noise burst

    private func renderNoise(_ nb: SwitchProfile.NoiseBurst, shape: SynthClassShape, available: Int,
                             rng: inout SynthRNG) -> Int {
        guard available > 0 else { return 0 }
        let fScale = nb.followsKeyClass ? shape.freq : 1
        let attackN = max(1, frames(ms: nb.attackMs * rng.jitter(0.1)))
        let tau = max(1.0, nb.decayMs * rng.jitter(0.1) * 0.001 * sr)
        // 7 time constants (-61 dB) plus a little room for the filters to ring.
        let len = min(available, attackN + Int(tau * 7) + frames(ms: 1))
        let decay = exp(-1 / tau)
        // Crackle: sparse random spikes (~2500/s) mixed into the hiss.
        let spikeP = 2500 / sr
        let grain = min(max(nb.grain, 0), 1)
        var env = 1.0
        for i in 0..<len {
            let e: Double
            if i < attackN {
                e = 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(attackN))
            } else {
                e = env
                env *= decay
            }
            var s = rng.bipolar() * (1 - grain)
            if grain > 0 && rng.unit() < spikeP { s += grain * 6 * rng.bipolar() }
            scratch[i] = e * s
        }
        SynthBiquad.highpass(nb.lowHz * fScale, sampleRate: sr).process(scratch, count: len)
        SynthBiquad.lowpass(nb.highHz * fScale, sampleRate: sr).process(scratch, count: len)
        return len
    }

    // MARK: Stabilisers

    /// Wire rattle on down (the wire slaps its housings a few ms after the
    /// bottom-out), a single wire tick on up.
    private func addStabiliserNoise(_ direction: KeyDirection, shape: SynthClassShape, amount: Double,
                                    mainTime: Double, mainLevel: Double, total: Int,
                                    rng: inout SynthRNG) {
        let hits = direction == .down ? 2 + Int(rng.unit() * 2.99) + (shape.rattle > 1 ? 1 : 0) : 1
        for _ in 0..<hits {
            let dt = direction == .down ? rng.range(2.0, 13.0) * (shape.rattle > 1 ? 1.3 : 1)
                                        : rng.range(0.5, 4.0)
            let t = mainTime + dt
            let off = frames(ms: t)
            guard off < total else { continue }
            let base = direction == .down ? rng.range(0.07, 0.18) : rng.range(0.08, 0.14)
            let level = mainLevel * amount * shape.rattle * base
            let wire = SwitchProfile.Impact(
                modes: [.init(rng.range(1500, 2100), 7, 0.6),
                        .init(rng.range(2900, 3700), 6, 1.0),
                        .init(rng.range(4600, 5600), 4, 0.55),
                        .init(rng.range(700, 950), 9, 0.35)],
                pulseWidthMs: 0.10, noise: 0.6, noiseDecayMs: 0.3, followsKeyClass: false)
            let len = renderImpact(wire, shape: shape, flam: false, brightness: 1,
                                   available: total - off, rng: &rng)
            addScratch(count: len, at: off, level: level)
        }
    }

    // MARK: Output stage

    private func finish(_ p: SwitchProfile, shape: SynthClassShape, direction: KeyDirection,
                        total: Int, rng: inout SynthRNG) -> [Float] {
        // Case / cavity resonance: the whole keystroke drives a few modes of
        // the shell. Mode amp is normalised to the resonator's gain at its
        // centre frequency (2(1-r) undoes the 1/(2(1-r)) peak of the
        // two-pole), so `amp` = level at resonance relative to the dry sound.
        if !p.caseModes.isEmpty {
            dry.update(from: mix, count: total)
            for m in p.caseModes {
                let f = m.freq * shape.freq.squareRoot() * rng.jitter(0.02)
                let t60 = m.t60Ms * shape.decay * 0.001
                let r = exp(-6.907_755 / (max(t60, 1e-4) * sr))
                SynthResonator.add(freq: f, t60: t60, amp: m.amp * 2 * (1 - r), sampleRate: sr,
                                   exc: dry, excCount: total, out: mix, count: total)
            }
        }

        // Material damping (bigger caps a little darker) and the low cut
        // (DC/rumble only, unless the profile asks for more).
        SynthBiquad.lowpass(p.lowpassHz * shape.freq.squareRoot(), q: 0.6, sampleRate: sr)
            .process(mix, count: total)
        SynthBiquad.highpass(p.highpassHz, q: 0.6, sampleRate: sr).process(mix, count: total)

        // Desk/case early reflections: three short taps. They glue the
        // components together into "a key on a desk" rather than a dry
        // synthesised blip. Kept short (< 12 ms) and quiet so they never read
        // as an echo.
        if p.reflectionGain > 0 {
            dry.update(from: mix, count: total)
            let taps: [(ms: Double, g: Double)] = [(3.3, 1.0), (6.9, -0.6), (11.2, 0.35)]
            for tap in taps {
                let d = frames(ms: tap.ms * rng.jitter(0.06))
                guard d < total else { continue }
                let g = p.reflectionGain * tap.g
                for i in d..<total { mix[i] += g * dry[i - d] }
            }
        }

        let pk = SynthBuffer.peak(mix, count: total)
        guard pk > 1e-12 else { return [0] }

        // Trim leading silence (contract: no more than 1 ms before the attack).
        let onThreshold = pk * 0.003
        var start = 0
        while start < total && abs(mix[start]) < onThreshold { start += 1 }
        start = max(0, start - frames(ms: 0.2))

        // Trim the inaudible tail (below -56 dB of peak), keep a floor length.
        let offThreshold = pk * 0.0016
        var last = total - 1
        while last > start && abs(mix[last]) < offThreshold { last -= 1 }
        let minMs = direction == .down ? 90.0 : 70.0
        var end = min(total, last + frames(ms: 4))
        end = min(total, max(end, start + frames(ms: minMs)))
        let n = max(1, end - start)

        // Raised-cosine fade so the truncated tail never clicks.
        let fadeN = min(frames(ms: 8), n / 4)
        if fadeN > 1 {
            for i in 0..<fadeN {
                let g = 0.5 + 0.5 * cos(Double.pi * Double(i + 1) / Double(fadeN))
                mix[start + n - fadeN + i] *= g
            }
        }

        let src = mix + start
        return [Float](unsafeUninitializedCapacity: n) { buf, count in
            for i in 0..<n { buf[i] = Float(src[i]) }
            count = n
        }
    }
}
