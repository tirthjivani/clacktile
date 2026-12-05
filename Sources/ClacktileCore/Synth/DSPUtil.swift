// Small, allocation-free DSP building blocks for the offline switch synth.
//
// Everything here runs at pack-load time on a background queue, never on the
// audio or event-tap threads. It is still written as tight scalar loops over
// raw buffers because the synth has a hard budget (< 300 ms per profile at
// 96 kHz with 6 variants) and Swift arrays in inner loops cost bounds checks
// and copy-on-write probes.
//
// Internal processing is Double: the high-Q resonators used for clicks and
// metallic modes ring for thousands of samples and Float recursion would add
// audible drift/noise to their tails. Output is converted to Float once.

import Foundation

// MARK: - Deterministic random numbers

/// SplitMix64. Tiny, fast, good statistical quality, and fully deterministic
/// across runs and machines, which is what we need: the same profile must
/// render bit-identical samples every time (the self-test checks this).
/// No global state - every render creates its own generators from seeds.
struct SynthRNG {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    /// Derives a well-mixed seed from several integers (profile seed, key class,
    /// direction, variant, ...). Mixing through the SplitMix finaliser means
    /// neighbouring inputs (variant 0 vs 1) give unrelated streams.
    static func seed(_ parts: UInt64...) -> UInt64 {
        var h: UInt64 = 0x243F_6A88_85A3_08D3
        for p in parts {
            var g = SynthRNG(seed: h ^ (p &* 0x9E37_79B9_7F4A_7C15))
            h = g.next()
        }
        return h
    }

    @inline(__always)
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    @inline(__always)
    mutating func unit() -> Double { Double(next() >> 11) * (1.0 / 9_007_199_254_740_992.0) }

    /// Uniform in [-1, 1).
    @inline(__always)
    mutating func bipolar() -> Double { unit() * 2 - 1 }

    /// Bell-shaped in roughly [-1, 1] (mean of three uniforms, scaled): most
    /// values near the centre, occasional larger deviations - closer to how a
    /// human's timing and force actually vary than a flat distribution.
    @inline(__always)
    mutating func bell() -> Double { (bipolar() + bipolar() + bipolar()) / 3 * 1.7 }

    /// Multiplicative jitter: 1 +/- fraction (uniform).
    @inline(__always)
    mutating func jitter(_ fraction: Double) -> Double { 1 + bipolar() * fraction }

    /// Uniform in [lo, hi).
    @inline(__always)
    mutating func range(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * unit() }
}

// MARK: - SynthBiquad (RBJ cookbook), transposed direct form II

struct SynthBiquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0

    /// Identity filter (used when a cutoff lands above the usable band).
    static let bypass = SynthBiquad()

    static func lowpass(_ freq: Double, q: Double = 0.7071, sampleRate sr: Double) -> SynthBiquad {
        // A lowpass at or above ~0.45*fs does nothing useful and the bilinear
        // warp near Nyquist gets ill-conditioned; skip it.
        guard freq < 0.45 * sr else { return .bypass }
        let w = 2 * Double.pi * max(freq, 10) / sr
        let alpha = sin(w) / (2 * q), c = cos(w)
        let a0 = 1 + alpha
        return SynthBiquad(b0: (1 - c) / 2 / a0, b1: (1 - c) / a0, b2: (1 - c) / 2 / a0,
                      a1: -2 * c / a0, a2: (1 - alpha) / a0)
    }

    static func highpass(_ freq: Double, q: Double = 0.7071, sampleRate sr: Double) -> SynthBiquad {
        let f = min(max(freq, 5), 0.45 * sr)
        let w = 2 * Double.pi * f / sr
        let alpha = sin(w) / (2 * q), c = cos(w)
        let a0 = 1 + alpha
        return SynthBiquad(b0: (1 + c) / 2 / a0, b1: -(1 + c) / a0, b2: (1 + c) / 2 / a0,
                      a1: -2 * c / a0, a2: (1 - alpha) / a0)
    }

    /// High shelf, slope S = 1.
    static func highShelf(_ freq: Double, gainDB: Double, sampleRate sr: Double) -> SynthBiquad {
        let f = min(max(freq, 10), 0.45 * sr)
        let A = pow(10, gainDB / 40)
        let w = 2 * Double.pi * f / sr
        let c = cos(w), s = sin(w)
        let alpha = s / 2 * sqrt(2.0)
        let sqA2a = 2 * sqrt(A) * alpha
        let a0 = (A + 1) - (A - 1) * c + sqA2a
        return SynthBiquad(b0: A * ((A + 1) + (A - 1) * c + sqA2a) / a0,
                      b1: -2 * A * ((A - 1) + (A + 1) * c) / a0,
                      b2: A * ((A + 1) + (A - 1) * c - sqA2a) / a0,
                      a1: 2 * ((A - 1) - (A + 1) * c) / a0,
                      a2: ((A + 1) - (A - 1) * c - sqA2a) / a0)
    }

    /// Filters `count` samples in place starting at `p`. State starts at zero.
    func process(_ p: UnsafeMutablePointer<Double>, count: Int) {
        if b0 == 1 && b1 == 0 && b2 == 0 && a1 == 0 && a2 == 0 { return }
        var z1 = 0.0, z2 = 0.0
        for i in 0..<count {
            let x = p[i]
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            p[i] = y
        }
    }
}

// MARK: - Modal resonator

enum SynthResonator {
    /// Adds the response of one damped mode, excited by `exc[0..<excCount]`,
    /// into `out[0..<count]`.
    ///
    /// Two-pole resonator with zeros at DC and Nyquist (a constant-peak-gain
    /// band-pass):
    ///   y[n] = 2r cos(w) y[n-1] - r^2 y[n-2] + (amp/2) (x[n] - x[n-2]).
    /// Its impulse response is ~ amp * r^n cos(n w), i.e. unit amplitude at
    /// every frequency, so an excitation pulse of unit *area* gives the same
    /// mode amplitude at any sample rate; the gain at the centre frequency is
    /// amp / (2(1-r)). The zeros matter: a plain all-pole resonator has a DC
    /// gain only ~10 dB below its peak when heavily damped, and a bank of
    /// short-lived 1-4 kHz modes then sums into a strong, coherent low-
    /// frequency bump that makes every key sound boomy. `t60` is the time
    /// to decay by 60 dB.
    static func add(freq: Double, t60: Double, amp: Double, sampleRate sr: Double,
                    exc: UnsafePointer<Double>, excCount: Int,
                    out: UnsafeMutablePointer<Double>, count: Int) {
        guard freq > 0, freq < 0.45 * sr, amp != 0, count > 0 else { return }
        let w = 2 * Double.pi * freq / sr
        let r = exp(-6.907_755 / (max(t60, 1e-4) * sr))   // ln(1000) = 6.9078
        let a1 = 2 * r * cos(w), a2 = r * r
        let g = 0.5 * amp
        var y1 = 0.0, y2 = 0.0, x1 = 0.0, x2 = 0.0
        // Driven part: excitation is non-zero only for a few ms (plus the two
        // samples in which the x[n-2] term still sees it).
        let driven = min(excCount + 2, count)
        for i in 0..<driven {
            let x = i < excCount ? exc[i] : 0
            let y = a1 * y1 - a2 * y2 + g * (x - x2)
            out[i] += y
            y2 = y1; y1 = y
            x2 = x1; x1 = x
        }
        // Free ringing: same recursion without the input term (cheaper and
        // keeps the hot loop branch-free).
        if driven < count {
            for i in driven..<count {
                let y = a1 * y1 - a2 * y2
                out[i] += y
                y2 = y1; y1 = y
            }
        }
    }
}

// MARK: - Buffer helpers

enum SynthBuffer {
    @inline(__always)
    static func peak(_ p: UnsafePointer<Double>, count: Int) -> Double {
        var m = 0.0
        for i in 0..<count { let a = abs(p[i]); if a > m { m = a } }
        return m
    }

    @inline(__always)
    static func scale(_ p: UnsafeMutablePointer<Double>, count: Int, by g: Double) {
        for i in 0..<count { p[i] *= g }
    }

    @inline(__always)
    static func zero(_ p: UnsafeMutablePointer<Double>, count: Int) {
        p.update(repeating: 0, count: count)
    }
}

// MARK: - SynthLoudness

enum SynthLoudness {
    /// Approximate perceived loudness of the first `window` seconds of `x`:
    /// RMS after a K-weighting-like pre-filter (high-pass ~100 Hz plus a +4 dB
    /// shelf above ~1.7 kHz, after ITU-R BS.1770). Plain RMS would make bright,
    /// clacky profiles sound louder than deep thocky ones at the same value.
    static func weightedRMS(_ x: [Float], sampleRate sr: Double, window: Double) -> Double {
        let n = min(x.count, max(1, Int(window * sr)))
        guard n > 0 else { return 0 }
        let tmp = UnsafeMutablePointer<Double>.allocate(capacity: n)
        defer { tmp.deallocate() }
        for i in 0..<n { tmp[i] = Double(x[i]) }
        SynthBiquad.highpass(100, q: 0.5, sampleRate: sr).process(tmp, count: n)
        SynthBiquad.highShelf(1700, gainDB: 4, sampleRate: sr).process(tmp, count: n)
        var e = 0.0
        for i in 0..<n { e += tmp[i] * tmp[i] }
        return sqrt(e / Double(n))
    }
}

// MARK: - WAV writing

enum SynthWAV {
    /// Writes interleaved stereo Float samples as 16-bit PCM WAV with TPDF
    /// dither (deterministic seed, so previews are reproducible).
    static func writeStereo16(interleaved: [Float], sampleRate: Double, to url: URL) throws {
        let frames = interleaved.count / 2
        let rate = UInt32(sampleRate.rounded())
        let dataBytes = UInt32(frames * 4)
        var d = Data(capacity: 44 + Int(dataBytes))
        func u32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(1)              // PCM
        u16(2)              // channels
        u32(rate)
        u32(rate * 4)       // byte rate
        u16(4)              // block align
        u16(16)             // bits per sample
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)

        var pcm = [Int16](repeating: 0, count: frames * 2)
        var rng = SynthRNG(seed: 0x5EED_D17E)
        for i in 0..<(frames * 2) {
            let dither = (rng.unit() - rng.unit())          // TPDF, +/-1 LSB
            let v = Double(interleaved[i]) * 32767.0 + dither
            pcm[i] = Int16(max(-32768, min(32767, v.rounded())))
        }
        pcm.withUnsafeBytes { raw in
            if Int16(1).littleEndian == 1 {
                d.append(contentsOf: raw)
            } else {
                for s in pcm { u16(UInt16(bitPattern: s)) }
            }
        }
        try d.write(to: url, options: .atomic)
    }
}
