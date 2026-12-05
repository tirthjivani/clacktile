// SoundBank: the engine's fixed-memory copy of one SoundSet.
//
// A SoundSet is a pile of Swift arrays: convenient to build, unsuitable for the
// real-time side (ARC, copy-on-write, bounds checks, scattered allocations).
// SoundBank copies it ONCE, on the main thread, into a few manually allocated
// blocks with stable addresses:
//
//   sampleData  - every sample back to back, one contiguous Float block
//   samples     - kc_sample[count] pointing into sampleData (what the mixer reads)
//   bank        - the kc_bank descriptor handed to kc_mixer_set_bank
//   indices     - UInt32 lists of variant sample indices, one list per slot
//   table       - (keyCode row, direction) -> LookupEntry {start, count, slot, x}
//
// After init nothing is mutated or reallocated until deinit, so the event-tap
// thread and the render thread can read these blocks without synchronisation
// beyond the publication itself (see AudioEngine). The owner must keep a bank
// alive until the mixer reports its generation retired.

import Foundation
import ClacktileDSP

/// One resolved (key, direction) entry. Plain old data so the tap thread can
/// read it through a raw pointer with no Swift runtime involvement.
struct LookupEntry {
    /// First element in `SoundBank.indices` of this key's variant list.
    var start: UInt32
    /// Number of variants; 0 = play nothing.
    var count: UInt16
    /// Identity of the variant list (shared by every key that resolves to the
    /// same class slot). Used to avoid repeating the same variant twice in a
    /// row for that list. Always < SoundBank.maxSlots.
    var slot: UInt16
    /// Horizontal key position, 0 = left edge ... 1 = right edge (for panning).
    var x: Float
}

public final class SoundBank {

    /// Key codes 0..<128 have their own rows; row 128 catches anything else.
    static let keyRows = 129
    static let tableEntries = keyRows * KeyDirection.count
    /// Upper bound on distinct variant lists: one per class slot plus one per
    /// possible key override. Lets the engine size its "last variant" memory
    /// once, independent of which pack is loaded.
    static let maxSlots = KeyClass.count * KeyDirection.count + 128 * KeyDirection.count

    let setID: String
    let sampleCount: Int
    let totalFrames: Int

    private let sampleData: UnsafeMutablePointer<Float>
    /// Bytes mapped for `sampleData` (a page multiple).
    private let sampleMapBytes: Int
    private let samples: UnsafeMutablePointer<kc_sample>
    /// Stable address; the mixer holds this pointer while the bank is live.
    public let bank: UnsafeMutablePointer<kc_bank>
    let indices: UnsafeMutablePointer<UInt32>
    private let indexCount: Int
    let table: UnsafeMutablePointer<LookupEntry>

    /// Bytes this bank owns (diagnostics).
    public var byteCount: Int {
        totalFrames * MemoryLayout<Float>.stride
            + sampleCount * MemoryLayout<kc_sample>.stride
            + MemoryLayout<kc_bank>.stride
            + indexCount * MemoryLayout<UInt32>.stride
            + Self.tableEntries * MemoryLayout<LookupEntry>.stride
    }

    /// Copies (and, if `targetRate` differs from `set.sampleRate`, resamples)
    /// the set. Main thread / background only - never on a real-time thread.
    public init(set: SoundSet, targetRate: Double) {
        setID = set.id

        // 1. Sample data, resampled if necessary. Resampling produces temporary
        //    arrays; they are dropped at the end of init, so the steady-state
        //    footprint is just the contiguous block below.
        let needsResample = targetRate > 0 && set.sampleRate > 0
            && abs(set.sampleRate - targetRate) > 0.01
        let source: [[Float]] = needsResample
            ? set.samples.map { Resampler.resample($0, from: set.sampleRate, to: targetRate) }
            : set.samples

        sampleCount = source.count
        // A UInt32 frame count is the mixer's limit; anything longer would be
        // a broken pack (a 24-hour keystroke), so clamp rather than trap.
        let lengths = source.map { min($0.count, Int(UInt32.max)) }
        totalFrames = lengths.reduce(0, +)

        // Locals first: closures below may not capture a half-initialised self.
        // The sample block (about 1 MB per pack) is mapped straight from the
        // kernel instead of malloc'd: munmap in deinit returns it to the
        // system at once, so a pack swap leaves no freed-but-cached megabyte
        // in malloc's large-allocation cache and the footprint returns to
        // exactly where it was. Anonymous pages arrive zeroed and are touched
        // right below by the copy (no first-touch fault); wireRealtimeMemory()
        // then mlocks them so idle-time compression or swap cannot page them
        // out between keystrokes.
        let mapBytes = Self.roundToPages(max(totalFrames, 1) * MemoryLayout<Float>.stride)
        guard let raw = mmap(nil, mapBytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              raw != MAP_FAILED else {
            fatalError("SoundBank: mmap of \(mapBytes) bytes failed (errno \(errno))")
        }
        let data = raw.bindMemory(to: Float.self, capacity: max(totalFrames, 1))
        let descs = UnsafeMutablePointer<kc_sample>.allocate(capacity: max(source.count, 1))
        var offset = 0
        for (i, s) in source.enumerated() {
            let n = lengths[i]
            s.withUnsafeBufferPointer { src in
                if n > 0 { (data + offset).initialize(from: src.baseAddress!, count: n) }
            }
            (descs + i).initialize(to: kc_sample(data: UnsafePointer(data + offset), frames: UInt32(n)))
            offset += n
        }
        sampleData = data
        sampleMapBytes = mapBytes
        samples = descs

        bank = .allocate(capacity: 1)
        bank.initialize(to: kc_bank(samples: UnsafePointer(descs),
                                    count: UInt32(source.count), generation: 0))

        // 2. Variant lists. Invalid indices (out of range) are dropped here so
        //    the hot path never has to validate anything.
        let valid: ([Int]) -> [UInt32] = { list in
            list.compactMap { ($0 >= 0 && $0 < source.count) ? UInt32($0) : nil }
        }
        var flat: [UInt32] = []
        var classRanges: [(start: UInt32, count: UInt16)] = []
        for slot in 0..<(KeyClass.count * KeyDirection.count) {
            let list = slot < set.classSlots.count ? valid(set.classSlots[slot]) : []
            classRanges.append((UInt32(flat.count), UInt16(clamping: list.count)))
            flat.append(contentsOf: list.prefix(Int(UInt16.max)))
        }

        // 3. Per-key table. Resolution order: key override -> the key's class
        //    slot -> (key-down only) the standard key-down slot -> nothing.
        var entries = [LookupEntry](repeating: LookupEntry(start: 0, count: 0, slot: 0, x: 0.5),
                                    count: Self.tableEntries)
        var nextSlot = UInt16(KeyClass.count * KeyDirection.count)
        for row in 0..<Self.keyRows {
            let info = KeyLayout.info(forKeyCode: UInt16(row < 128 ? row : 0xFFFF))
            let x = row < 128 ? min(max(info.x, 0), 1) : 0.5
            for dir in KeyDirection.allCases {
                var entry = LookupEntry(start: 0, count: 0, slot: 0, x: x)
                if row < 128, let o = set.keyOverrides[keyOverrideIndex(UInt16(row), dir)] {
                    let list = valid(o)
                    if !list.isEmpty {
                        entry.start = UInt32(flat.count)
                        entry.count = UInt16(clamping: list.count)
                        entry.slot = nextSlot
                        nextSlot += 1
                        flat.append(contentsOf: list.prefix(Int(UInt16.max)))
                    }
                }
                if entry.count == 0 {
                    var slot = slotIndex(info.keyClass, dir)
                    if classRanges[slot].count == 0 && dir == .down {
                        slot = slotIndex(.standard, .down)
                    }
                    entry.start = classRanges[slot].start
                    entry.count = classRanges[slot].count
                    entry.slot = UInt16(slot)
                }
                entries[row * KeyDirection.count + dir.rawValue] = entry
            }
        }
        assert(Int(nextSlot) <= Self.maxSlots)

        let flatCount = flat.count
        let idx = UnsafeMutablePointer<UInt32>.allocate(capacity: max(flatCount, 1))
        flat.withUnsafeBufferPointer { src in
            if flatCount > 0 { idx.initialize(from: src.baseAddress!, count: flatCount) }
        }
        let tbl = UnsafeMutablePointer<LookupEntry>.allocate(capacity: Self.tableEntries)
        entries.withUnsafeBufferPointer { src in
            tbl.initialize(from: src.baseAddress!, count: Self.tableEntries)
        }
        indexCount = flatCount
        indices = idx
        table = tbl
        wireRealtimeMemory(lock: true)
    }

    /// Every block a keystroke reads: the samples, their descriptors and the
    /// bank (render thread), and the index list and lookup table (tap thread).
    private var wiredRanges: [(UnsafeRawPointer, Int)] {
        [(UnsafeRawPointer(sampleData), sampleMapBytes),
         (UnsafeRawPointer(samples), max(sampleCount, 1) * MemoryLayout<kc_sample>.stride),
         (UnsafeRawPointer(bank), MemoryLayout<kc_bank>.stride),
         (UnsafeRawPointer(indices), max(indexCount, 1) * MemoryLayout<UInt32>.stride),
         (UnsafeRawPointer(table), Self.tableEntries * MemoryLayout<LookupEntry>.stride)]
    }

    /// A page that was touched once can still be compressed or swapped out
    /// while the user is not typing; the first keystroke afterwards would then
    /// fault on the I/O thread (tens of µs to ms, against a 1.3 ms deadline).
    /// mlock keeps these pages resident. They are resident already, so the
    /// footprint does not change; a failure (RLIMIT_MEMLOCK) only loses the
    /// guarantee and is ignored. munlock happens before the memory is freed.
    private func wireRealtimeMemory(lock: Bool) {
        for (p, n) in wiredRanges { _ = lock ? mlock(p, n) : munlock(p, n) }
    }

    private static func roundToPages(_ bytes: Int) -> Int {
        let page = Int(getpagesize())
        return (bytes + page - 1) / page * page
    }

    /// Diagnostics (allocates; never on a real-time path): the sample indices
    /// a key event resolves to, after override -> class -> standard-down
    /// fallback. Empty means the event plays nothing.
    public func resolve(keyCode: UInt16, direction: KeyDirection) -> [Int] {
        let row = keyCode < 128 ? Int(keyCode) : Self.keyRows - 1
        let e = table[row * KeyDirection.count + direction.rawValue]
        return (0..<Int(e.count)).map { Int(indices[Int(e.start) + $0]) }
    }

    /// Diagnostics: pan position (0...1) the bank stored for a key code.
    public func position(keyCode: UInt16) -> Float {
        let row = keyCode < 128 ? Int(keyCode) : Self.keyRows - 1
        return table[row * KeyDirection.count].x
    }

    deinit {
        // Everything is trivial (POD), so deallocate without deinitialize.
        wireRealtimeMemory(lock: false)
        munmap(UnsafeMutableRawPointer(sampleData), sampleMapBytes)
        samples.deallocate()
        bank.deallocate()
        indices.deallocate()
        table.deallocate()
    }
}
