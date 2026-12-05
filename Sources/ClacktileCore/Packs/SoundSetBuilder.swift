// Shared assembly step for imported packs: collects decoded clips (with
// de-duplication), enforces the memory budget while decoding, then applies
// pack gain and a pack-wide peak ceiling.

import Foundation

struct SoundSetBuilder {
    /// Hard ceiling for the decoded sample data of one pack (mono Float32 at
    /// the device rate). The engine copies the set into its own bank, so the
    /// steady-state footprint is this plus nothing; refusing bigger packs is
    /// what keeps "RAM must not grow" true for user content too.
    static let byteLimit = 64 * 1024 * 1024
    /// Pack-wide peak ceiling after gain (headroom for the mixer's sums).
    static let peakCeiling: Float = 0.95

    let sampleRate: Double
    private(set) var samples: [[Float]] = []
    private(set) var totalBytes = 0
    /// clip key (file + slice) -> sample index, or -1 for a clip that decoded
    /// to silence / out of range, so it is not decoded again for the next key.
    private var indexByKey: [String: Int] = [:]

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
    }

    /// Returns the sample index for `key`, decoding with `make` only the first
    /// time. Nil when the clip is silent or out of range.
    mutating func sample(forKey key: String, make: () throws -> [Float]?) throws -> Int? {
        if let existing = indexByKey[key] { return existing >= 0 ? existing : nil }
        guard let clip = try make(), !clip.isEmpty else {
            indexByKey[key] = -1
            return nil
        }
        return try append(clip, key: key)
    }

    /// Appends a clip unconditionally (native packs: one file = one variant).
    mutating func append(_ clip: [Float], key: String? = nil) throws -> Int {
        let bytes = clip.count * MemoryLayout<Float>.size
        if totalBytes + bytes > Self.byteLimit {
            throw PackError.tooLarge(limitMB: Self.byteLimit / (1024 * 1024))
        }
        totalBytes += bytes
        samples.append(clip)
        let index = samples.count - 1
        if let key { indexByKey[key] = index }
        return index
    }

    /// Applies `gain`, then scales the whole pack down (never up) so its
    /// loudest sample is at most `peakCeiling`. One factor for every clip
    /// keeps the recorded balance between press and release sounds.
    ///
    /// Scales in place and hands the arrays over (the builder is left empty),
    /// so finishing never holds two copies of the pack's audio.
    mutating func finish(id: String, name: String, classSlots: [[Int]], keyOverrides: [Int: [Int]],
                         gain: Float) -> SoundSet {
        // Peak over finite samples only: one Inf/NaN must not turn the shared
        // scale into 0 (silencing every clip) or poison the bank with NaN.
        var peak: Float = 0
        for clip in samples {
            for s in clip where s.isFinite { peak = max(peak, abs(s)) }
        }
        let g = max(0, gain.isFinite ? gain : 1)
        var scale = g
        if peak * g > Self.peakCeiling, peak > 0 { scale = Self.peakCeiling / peak }
        // Always one pass (load time only), so a non-finite sample can never
        // reach the SoundBank even when scale == 1.
        for i in samples.indices {
            samples[i].withUnsafeMutableBufferPointer { buf in
                for j in buf.indices { let v = buf[j]; buf[j] = v.isFinite ? v * scale : 0 }
            }
        }
        let set = SoundSet(id: id, name: name, sampleRate: sampleRate, samples: samples,
                           classSlots: classSlots, keyOverrides: keyOverrides)
        samples = []
        indexByKey = [:]
        totalBytes = 0
        return set
    }
}
