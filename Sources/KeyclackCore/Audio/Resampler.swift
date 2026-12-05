// Offline sample-rate conversion for one-shot clips (pack loading, device
// rate changes). Never called on the render or event-tap thread: it
// allocates its output and a small kernel table on every call.
//
// Design: band-limited interpolation with a Kaiser-windowed sinc
// (Smith's "digital audio resampling" method). For each output sample we
// evaluate the continuous kernel centred on the exact (fractional) input
// position, so any ratio works (44.1k -> 48k, 96k -> 48k, 48k -> 44.1k, ...)
// without building a rational polyphase bank.
//
//  * 32 zero crossings per side (64 taps at the input rate when upsampling)
//    with Kaiser beta = 8 gives roughly 80 dB of stopband rejection and a
//    transition band of about +/-8% of Nyquist. 16-tap kernels would leave
//    audible imaging on bright switch transients; 64 taps cost nothing here
//    because this runs once per pack load, off the main thread.
//  * When downsampling, the cutoff tracks the *output* Nyquist (the kernel
//    stretches over more input samples), so content above the new Nyquist
//    is filtered out instead of aliasing back down.
//  * The cutoff sits at 92% of the relevant Nyquist so the transition band
//    ends right at Nyquist: images/aliases are attenuated by the full
//    stopband while the passband stays flat to ~84% of Nyquist (~20 kHz at
//    48 kHz output).
//  * Each output sample is normalised by the sum of the kernel weights it
//    used, which makes the DC gain exactly 1 (no level change, no ripple
//    from the finite kernel) and lets the clip edges fade naturally because
//    out-of-range input samples count as zeros.
//  * Sample 0 of the output is aligned with sample 0 of the input, so the
//    attack of a keystroke stays at the start of the clip (latency!).

import Foundation

public enum Resampler {
    /// Zero crossings of the sinc on each side of the centre.
    static let zeroCrossings = 32
    /// Kernel table points per zero crossing (linear interpolation between them).
    static let tableResolution = 512
    /// Kaiser window shape: ~80 dB stopband.
    static let kaiserBeta = 8.0
    /// Cutoff as a fraction of min(input, output) Nyquist.
    static let cutoffFraction = 0.92

    /// Converts `input` (mono samples at `from` Hz) to `to` Hz.
    ///
    /// Output length is `round(input.count * to / from)` (at least 1 for a
    /// non-empty input, at most `maxOutput`). Equal rates return the input unchanged (no copy:
    /// Swift arrays are copy-on-write). Invalid rates also return the input
    /// unchanged rather than trapping, because a bad device report must
    /// never crash the app. `maxOutput` caps the output length, so a caller
    /// that keeps only a prefix never allocates or computes the rest (and the
    /// length cannot overflow Int for absurd ratios).
    public static func resample(_ input: [Float], from: Double, to: Double,
                                maxOutput: Int = .max) -> [Float] {
        guard !input.isEmpty,
              from.isFinite, to.isFinite, from > 0, to > 0,
              from != to else { return input }

        let ratio = to / from
        // Capped in Double before converting, so an absurd ratio cannot
        // overflow Int (2^31 frames is far beyond any clip).
        let cap = Double(min(max(maxOutput, 1), Int(Int32.max)))
        let outCount = max(1, Int(min((Double(input.count) * ratio).rounded(), cap)))
        // Normalised cutoff relative to the *input* Nyquist.
        let cutoff = cutoffFraction * min(1.0, ratio)
        let table = kernelTable()
        let step = from / to                       // input samples per output sample
        let radius = Double(zeroCrossings) / cutoff // kernel half-width in input samples
        let tableScale = cutoff * Double(tableResolution)
        let tableLimit = Double(zeroCrossings * tableResolution)
        let n = input.count

        var output = [Float](repeating: 0, count: outCount)
        input.withUnsafeBufferPointer { src in
            table.withUnsafeBufferPointer { tab in
                output.withUnsafeMutableBufferPointer { dst in
                    for j in 0..<outCount {
                        let t = Double(j) * step
                        let first = Int((t - radius).rounded(.up))
                        let last = Int((t + radius).rounded(.down))
                        var acc: Double = 0
                        var weightSum: Double = 0
                        var i = first
                        while i <= last {
                            // Distance from the centre in table units.
                            let pos = abs(t - Double(i)) * tableScale
                            if pos < tableLimit {
                                let idx = Int(pos)
                                let frac = pos - Double(idx)
                                let w0 = Double(tab[idx])
                                let w = w0 + (Double(tab[idx + 1]) - w0) * frac
                                weightSum += w
                                if i >= 0 && i < n { acc += Double(src[i]) * w }
                            }
                            i += 1
                        }
                        dst[j] = weightSum > 1e-9 ? Float(acc / weightSum) : 0
                    }
                }
            }
        }
        return output
    }

    /// One-sided kernel `sinc(x) * kaiser(x / zeroCrossings)` for x in
    /// [0, zeroCrossings], sampled `tableResolution` times per zero crossing,
    /// plus two guard points so `idx + 1` is always valid.
    ///
    /// Built per call (≈16k entries, well under a millisecond) instead of
    /// being cached in a static, so nothing stays resident after a pack loads.
    static func kernelTable() -> [Float] {
        let count = zeroCrossings * tableResolution + 2
        var table = [Float](repeating: 0, count: count)
        let i0Beta = besselI0(kaiserBeta)
        let z = Double(zeroCrossings)
        for k in 0..<count {
            let x = Double(k) / Double(tableResolution)
            if x >= z { table[k] = 0; continue }
            let sinc = x == 0 ? 1.0 : sin(Double.pi * x) / (Double.pi * x)
            let r = x / z
            let window = besselI0(kaiserBeta * (1 - r * r).squareRoot()) / i0Beta
            table[k] = Float(sinc * window)
        }
        return table
    }

    /// Zeroth-order modified Bessel function of the first kind (power series).
    static func besselI0(_ x: Double) -> Double {
        var sum = 1.0
        var term = 1.0
        let halfX = x / 2
        var k = 1.0
        while k < 64 {
            term *= (halfX / k) * (halfX / k)
            sum += term
            if term < sum * 1e-12 { break }
            k += 1
        }
        return sum
    }
}
