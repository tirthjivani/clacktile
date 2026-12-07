// clacktile-bench: headless self-test and benchmark for Clacktile.
//
//   clacktile-bench                  selftest + bench + memory + latency
//   clacktile-bench --selftest       correctness checks (no audio device)
//   clacktile-bench --bench          render / synth / trigger cost
//   clacktile-bench --memory         footprint stability under 2M keystrokes + 300 pack swaps
//   clacktile-bench --latency        real output device, master volume 0 (silent)
//   clacktile-bench --previews DIR   typing preview WAV for every built-in profile
//   clacktile-bench --update-test    self-updater end to end (temp files only; not in the default run)
//   clacktile-bench --export-web DIR sounds + manifest for the website demo (see site/build-sounds.sh)
//
// Exit status: 0 = every check passed, 1 = a check failed, 64 = bad usage.
// Everything runs on the main thread except where noted; the offline modes
// make the bench play the part of the CoreAudio render thread.

import CoreGraphics
import Darwin
import Foundation
import ClacktileCore
import ClacktileDSP

// MARK: - Utilities

setvbuf(stdout, nil, _IOLBF, 0)

var failures: [String] = []

func check(_ ok: Bool, _ what: @autoclosure () -> String) {
    if ok {
        print("  ok    \(what())")
    } else {
        let w = what()
        print("  FAIL  \(w)")
        failures.append(w)
    }
}

func section(_ title: String) {
    print("\n== \(title) " + String(repeating: "=", count: max(0, 66 - title.count)))
}

let timebase: mach_timebase_info_data_t = {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return tb
}()

@inline(__always) func ticks() -> UInt64 { mach_absolute_time() }

@inline(__always) func nanos(_ t: UInt64) -> Double {
    Double(t) * Double(timebase.numer) / Double(timebase.denom)
}

/// Resident footprint as Activity Monitor's "Memory" column reports it.
func physFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? info.phys_footprint : 0
}

/// user_wired_count of the VM region holding `p` (0 if it cannot be read).
func userWiredCount(_ p: UnsafeRawPointer?) -> Int {
    guard let p else { return 0 }
    var address = mach_vm_address_t(UInt(bitPattern: p))
    var size: mach_vm_size_t = 0
    var depth: natural_t = 1_000
    var info = vm_region_submap_info_data_64_t()
    var count = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: Int32.self, capacity: Int(count)) {
            mach_vm_region_recurse(mach_task_self_, &address, &size, &depth, $0, &count)
        }
    }
    guard kr == KERN_SUCCESS, address <= mach_vm_address_t(UInt(bitPattern: p)) else { return 0 }
    return Int(info.user_wired_count)
}

func mb(_ bytes: UInt64) -> String { String(format: "%.2f MB", Double(bytes) / 1_048_576) }
func kbDelta(_ a: UInt64, _ b: UInt64) -> String {
    String(format: "%+.1f KB", (Double(b) - Double(a)) / 1024)
}
func f(_ x: Double, _ digits: Int = 1) -> String { String(format: "%.\(digits)f", x) }

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return .nan }
    let i = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
    return sorted[i]
}

/// Deterministic xorshift so runs are comparable.
struct Rng {
    var s: UInt64
    init(_ seed: UInt64) { s = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
    mutating func next() -> UInt64 {
        s ^= s << 13; s ^= s >> 7; s ^= s << 17
        return s
    }
    mutating func unit() -> Float { Float(next() >> 40) / Float(1 << 24) }
    mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }
}

/// The repo's bundled recorded presets (the bench runs outside an app bundle).
func useRepoBundledSounds() {
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    BundledSounds.root = repo.appendingPathComponent("Resources/Sounds", isDirectory: true)
}

/// A mixer-owned bank built straight from a SoundSet, for tests that drive
/// kc_mixer directly.
func renderBuiltIn(_ id: String, rate: Double) -> SoundSet {
    if let sound = BundledSounds.sound(id: id), let set = try? BundledSounds.load(sound, sampleRate: rate) {
        return set   // recorded preset: exercises the audio decoder too
    }
    let profile = BuiltInProfiles.profile(id: id) ?? BuiltInProfiles.all[0]
    return SwitchSynth.render(profile, sampleRate: rate)
}

// MARK: - Self-test

func selftest() {
    section("selftest: SwitchSynth (every built-in profile @ 48 kHz)")
    check(!BuiltInProfiles.all.isEmpty, "BuiltInProfiles.all is not empty (\(BuiltInProfiles.all.count) profiles)")
    check(BuiltInProfiles.profile(id: BuiltInProfiles.defaultID) != nil,
          "default profile '\(BuiltInProfiles.defaultID)' exists")
    check(BuiltInProfiles.profile(id: "no-such-switch") == nil, "unknown profile id returns nil")
    let ids = BuiltInProfiles.all.map(\.id)
    check(Set(ids).count == ids.count, "profile ids are unique")
    let expectedIDs = ["creamy", "thocky", "clacky", "clicky", "poppy", "marbly", "silent", "plasticy"]
    check(ids == expectedIDs && BuiltInProfiles.defaultID == "creamy",
          "8 presets in menu order, default creamy: \(ids.joined(separator: " "))")

    let slotCount = KeyClass.count * KeyDirection.count
    for p in BuiltInProfiles.all {
        let set = SwitchSynth.render(p, sampleRate: 48_000)
        var finite = true
        var peak: Float = 0
        var maxLead = 0
        for s in set.samples {
            var lead = -1
            for (i, v) in s.enumerated() {
                if !v.isFinite { finite = false }
                let a = abs(v)
                if a > peak { peak = a }
                if lead < 0 && a > 1e-3 { lead = i }
            }
            maxLead = max(maxLead, lead < 0 ? s.count : lead)
        }
        let validIdx = set.classSlots.allSatisfy { $0.allSatisfy { $0 >= 0 && $0 < set.samples.count } }
        let allFilled = set.classSlots.count == slotCount && set.classSlots.allSatisfy { !$0.isEmpty }
        let ok = set.id == "builtin:" + p.id && set.sampleRate == 48_000 && !set.samples.isEmpty
            && set.classSlots.count == slotCount && !set.classSlots[slotIndex(.standard, .down)].isEmpty
            && validIdx && finite && peak <= 0.9 && maxLead <= 48
        check(ok, "\(p.id.padding(toLength: 11, withPad: " ", startingAt: 0)) "
              + "\(set.samples.count) samples, \(String(format: "%.0f", Double(set.sampleBytes) / 1024)) KB, "
              + "peak \(String(format: "%.3f", peak)), lead-in ≤ \(maxLead) frames, "
              + "slots \(allFilled ? "10/10" : "INCOMPLETE"), finite \(finite)")
    }

    section("selftest: bundled recorded presets (Resources/Sounds)")
    do {
        // Outside an app bundle: point the registry at the repo's folder.
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        BundledSounds.root = repo.appendingPathComponent("Resources/Sounds", isDirectory: true)
        check(BundledSounds.available.count == BundledSounds.all.count,
              "all \(BundledSounds.all.count) bundled sounds present in Resources/Sounds")
        for sound in BundledSounds.all {
            do {
                let set = try BundledSounds.load(sound, sampleRate: 48_000)
                let std = set.classSlots[slotIndex(.standard, .down)].count
                let space = set.classSlots[slotIndex(.space, .down)].count
                let enter = set.classSlots[slotIndex(.enter, .down)].count
                var peak: Float = 0, finite = true
                for s in set.samples { for v in s { finite = finite && v.isFinite; peak = max(peak, abs(v)) } }
                check(std >= 8 && space >= 1 && enter >= 1 && finite && peak <= 0.96 && peak > 0.3,
                      "\(sound.id): \(set.samples.count) samples (standard \(std), space \(space), enter \(enter)), "
                      + "\(set.sampleBytes / 1024) KB, peak \(String(format: "%.2f", peak)), id \(set.id)")
                check(isBuiltInPresetID(sound.id), "\(sound.id) counts as a built-in preset id")
            } catch {
                check(false, "\(sound.id) loads: \(error.localizedDescription)")
            }
        }
    }

    section("selftest: SoundBank lookup resolution")
    do {
        // Eight tiny samples; index 99 is deliberately invalid.
        let samples: [[Float]] = (0..<8).map { i in [Float](repeating: Float(i + 1) * 0.01, count: 32) }
        var slots = [[Int]](repeating: [], count: slotCount)
        slots[slotIndex(.standard, .down)] = [0, 1]
        slots[slotIndex(.standard, .up)] = [2]
        // modifier down + up empty: down falls back to standard, up plays nothing
        slots[slotIndex(.backspace, .down)] = [3]
        slots[slotIndex(.enter, .down)] = [99, 4]
        slots[slotIndex(.space, .down)] = [5]
        slots[slotIndex(.space, .up)] = [6]
        let overrides: [Int: [Int]] = [
            keyOverrideIndex(0, .down): [7],    // A press -> override
            keyOverrideIndex(1, .up): [7],      // S release -> override
            keyOverrideIndex(2, .down): [99],   // D press -> invalid override -> class
            keyOverrideIndex(300, .down): [7],  // out of range key code: ignored
        ]
        let set = SoundSet(id: "test:bank", name: "Bank test", sampleRate: 48_000,
                           samples: samples, classSlots: slots, keyOverrides: overrides)
        let bank = SoundBank(set: set, targetRate: 48_000)
        let cases: [(UInt16, KeyDirection, [Int], String)] = [
            (0, .down, [7], "A down -> key override"),
            (0, .up, [2], "A up -> standard up (no override)"),
            (1, .down, [0, 1], "S down -> standard down"),
            (1, .up, [7], "S up -> key override"),
            (2, .down, [0, 1], "D down, invalid override -> class"),
            (56, .down, [0, 1], "shift down, empty modifier slot -> standard down"),
            (56, .up, [], "shift up, empty modifier up -> nothing"),
            (51, .down, [3], "delete down -> backspace class"),
            (51, .up, [], "delete up, empty -> nothing"),
            (36, .down, [4], "return down -> enter class, invalid index dropped"),
            (49, .down, [5], "space down -> space class"),
            (49, .up, [6], "space up -> space class"),
            (200, .down, [0, 1], "unknown key code 200 down -> standard"),
            (200, .up, [2], "unknown key code 200 up -> standard up"),
        ]
        for (code, dir, want, what) in cases {
            let got = bank.resolve(keyCode: code, direction: dir)
            check(got == want, "\(what): \(got)")
        }
        check(bank.bank.pointee.count == 8, "bank descriptor holds 8 samples")
        check(abs(bank.position(keyCode: 0) - KeyLayout.info(forKeyCode: 0).x) < 1e-6,
              "bank stores the KeyLayout pan position")

        let slow = SoundSet(id: "test:rate", name: "Rate", sampleRate: 44_100,
                            samples: [[Float](repeating: 0.1, count: 441)],
                            classSlots: [[0]] + [[Int]](repeating: [], count: slotCount - 1))
        let resampled = SoundBank(set: slow, targetRate: 48_000)
        let frames = resampled.bank.pointee.samples[0].frames
        check(frames == 480, "441 frames @ 44.1 kHz -> \(frames) frames @ 48 kHz (want 480)")

        // The render thread's sample data must be wired (mlock), not merely
        // touched once, so idle-time compression/swap cannot fault it later.
        let dataWired = userWiredCount(resampled.bank.pointee.samples[0].data)
        let descWired = userWiredCount(resampled.bank.pointee.samples)
        check(dataWired > 0 && descWired > 0,
              "sample data and descriptors are wired (user_wired_count \(dataWired), \(descWired))")
    }

    section("selftest: KeyLayout")
    do {
        let expect: [(UInt16, KeyClass, String)] = [
            (0, .standard, "A"), (49, .space, "space"), (36, .enter, "return"), (76, .enter, "keypad enter"),
            (51, .backspace, "delete"), (117, .backspace, "forward delete"), (56, .modifier, "left shift"),
            (60, .modifier, "right shift"), (55, .modifier, "command"), (57, .modifier, "caps lock"),
            (48, .modifier, "tab"), (53, .modifier, "escape"), (122, .standard, "F1"), (126, .standard, "up arrow"),
        ]
        for (code, cls, name) in expect {
            let got = KeyLayout.info(forKeyCode: code).keyClass
            check(got == cls, "\(name) (\(code)) -> \(got)")
        }
        var inRange = true
        for c in 0..<1024 {
            let x = KeyLayout.info(forKeyCode: UInt16(c)).x
            if !(x >= 0 && x <= 1) { inRange = false }
        }
        check(inRange, "x in [0, 1] for key codes 0..<1024")
        let row = [12, 13, 14, 15, 17, 16, 32, 34, 31, 35].map { KeyLayout.info(forKeyCode: UInt16($0)).x } // QWERTYUIOP
        check(zip(row, row.dropFirst()).allSatisfy { $0 < $1 },
              "QWERTYUIOP runs left to right (\(f(Double(row.first!), 3)) ... \(f(Double(row.last!), 3)))")
        check(KeyLayout.info(forKeyCode: 200) == KeyInfo(keyClass: .standard, x: 0.5), "code 200 -> (.standard, 0.5)")
    }

    section("selftest: mixer impulse via the C API")
    do {
        guard let m = kc_mixer_create(8, 64, 48_000) else { check(false, "kc_mixer_create"); return }
        defer { kc_mixer_destroy(m) }
        let n = 64
        let data = UnsafeMutablePointer<Float>.allocate(capacity: n)
        data.initialize(repeating: 0, count: n)
        data[0] = 0.25
        defer { data.deallocate() }
        var sample = kc_sample(data: UnsafePointer(data), frames: UInt32(n))
        var bank = kc_bank(samples: nil, count: 0, generation: 0)
        let L = UnsafeMutablePointer<Float>.allocate(capacity: n), R = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { L.deallocate(); R.deallocate() }
        withUnsafePointer(to: &sample) { sp in
            bank.samples = sp
            bank.count = 1
            kc_mixer_set_rendering(m, true)
            let gen = kc_mixer_set_bank(m, &bank)
            check(gen == 1, "first bank gets generation 1")
            kc_mixer_set_master_gain(m, 1)
            for _ in 0..<200 { kc_mixer_render(m, L, R, UInt32(n)) }   // let the master gain settle at 1

            func impulse(pan: Float) -> (Float, Float, Bool) {
                _ = kc_mixer_push(m, KC_QUEUE_INPUT, kc_trigger(sample_index: 0, gain: 1, pan: pan, rate: 1, generation: 0))
                kc_mixer_render(m, L, R, UInt32(n))
                var restZero = true
                for i in 1..<n where L[i] != 0 || R[i] != 0 { restZero = false }
                let first = (L[0], R[0])
                kc_mixer_render(m, L, R, UInt32(n))  // the voice has ended; nothing may follow
                for i in 0..<n where L[i] != 0 || R[i] != 0 { restZero = false }
                return (first.0, first.1, restZero)
            }
            let hardL = impulse(pan: -1)
            check(hardL.0 == 0.25 && hardL.1 == 0 && hardL.2, "pan -1: L \(hardL.0) R \(hardL.1), frames 1..63 silent")
            let hardR = impulse(pan: 1)
            check(hardR.0 == 0 && hardR.1 == 0.25 && hardR.2, "pan +1: L \(hardR.0) R \(hardR.1)")
            let centre = impulse(pan: 0)
            let want = 0.25 * Float(0.5).squareRoot()
            check(centre.0 == centre.1 && abs(centre.0 - want) < 1e-6,
                  "pan 0: L == R == \(centre.0) (equal power \(want))")

            // Stale triggers queued across a stop must not play on restart,
            // but a keystroke pushed after restart and before the first render must.
            let before = kc_mixer_get_stats(m).triggers_started
            kc_mixer_set_rendering(m, false)
            _ = kc_mixer_push(m, KC_QUEUE_INPUT, kc_trigger(sample_index: 0, gain: 1, pan: 0, rate: 1, generation: 0))
            kc_mixer_set_rendering(m, true)
            kc_mixer_render(m, L, R, UInt32(n))
            check(kc_mixer_get_stats(m).triggers_started == before && L[0] == 0,
                  "trigger queued across stop/start is discarded")
            _ = kc_mixer_push(m, KC_QUEUE_INPUT, kc_trigger(sample_index: 0, gain: 1, pan: -1, rate: 1, generation: 0))
            kc_mixer_render(m, L, R, UInt32(n))
            check(kc_mixer_get_stats(m).triggers_started == before + 1 && L[0] == 0.25,
                  "trigger pushed after restart plays in the first cycle")

            // Bad index is counted, not played.
            _ = kc_mixer_push(m, KC_QUEUE_INPUT, kc_trigger(sample_index: 5, gain: 1, pan: 0, rate: 1, generation: 0))
            kc_mixer_render(m, L, R, UInt32(n))
            check(kc_mixer_get_stats(m).triggers_dropped_bad_index == 1, "out-of-range sample index is counted as bad")

            // Bank-generation tag: a trigger resolved against bank 1 but drained
            // after bank 2 was adopted must not play bank 2's sample; one tagged
            // with a bank not adopted yet waits for it instead of being dropped.
            let data2 = UnsafeMutablePointer<Float>.allocate(capacity: n)
            data2.initialize(repeating: 0, count: n)
            data2[0] = 0.5
            defer { data2.deallocate() }
            var sample2 = kc_sample(data: UnsafePointer(data2), frames: UInt32(n))
            withUnsafePointer(to: &sample2) { sp2 in
                var bank2 = kc_bank(samples: sp2, count: 1, generation: 0)
                let s0 = kc_mixer_get_stats(m)
                _ = kc_mixer_push(m, KC_QUEUE_INPUT, kc_trigger(sample_index: 0, gain: 1, pan: -1, rate: 1,
                                                                generation: UInt32(truncatingIfNeeded: gen)))
                let gen2 = kc_mixer_set_bank(m, &bank2)
                kc_mixer_render(m, L, R, UInt32(n))
                let s1 = kc_mixer_get_stats(m)
                check(s1.triggers_started == s0.triggers_started
                      && s1.triggers_dropped_bad_index == s0.triggers_dropped_bad_index + 1 && L[0] == 0,
                      "trigger tagged with the previous bank is dropped after a swap (L[0] \(L[0]))")
                _ = kc_mixer_push(m, KC_QUEUE_INPUT, kc_trigger(sample_index: 0, gain: 1, pan: -1, rate: 1,
                                                                generation: UInt32(truncatingIfNeeded: gen2 + 1)))
                kc_mixer_render(m, L, R, UInt32(n))
                let s2 = kc_mixer_get_stats(m)
                let gen3 = kc_mixer_set_bank(m, &bank)   // bank 1 again, as generation gen2 + 1
                kc_mixer_render(m, L, R, UInt32(n))
                let s3 = kc_mixer_get_stats(m)
                check(gen3 == gen2 + 1 && s2.triggers_started == s1.triggers_started
                      && s2.triggers_dropped_bad_index == s1.triggers_dropped_bad_index
                      && s3.triggers_started == s2.triggers_started + 1 && L[0] == 0.25,
                      "trigger tagged with a not-yet-adopted bank waits one cycle, then plays it")
            }
            kc_mixer_set_rendering(m, false)
        }
    }

    section("selftest: PackLibrary on a generated native pack")
    do {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("clacktile-bench-\(getpid())-\(UInt32.random(in: 0...UInt32.max))", isDirectory: true)
        let folder = root.appendingPathComponent("BenchPack", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #"{ "name": "Bench Pack", "gain": 1.0 }"#.write(to: folder.appendingPathComponent("pack.json"),
                                                               atomically: true, encoding: .utf8)
            let files: [(String, Double)] = [("down-standard-1.wav", 500), ("down-standard-2.wav", 600),
                                             ("up-standard-1.wav", 900), ("down-space.wav", 250)]
            for (name, hz) in files {
                try writeTestWAV(folder.appendingPathComponent(name), hz: hz, rate: 44_100, ms: 60)
            }
            let packs = PackLibrary.scan(in: root)
            check(packs.count == 1, "scan(in:) finds 1 pack (\(packs.count))")
            if let p = packs.first {
                check(p.id == "pack:BenchPack" && p.name == "Bench Pack" && p.format == .clacktile,
                      "pack info: id \(p.id), name \(p.name), format \(p.format)")
                let set = try PackLibrary.load(p, sampleRate: 48_000)
                let peak = set.samples.flatMap { $0 }.map { abs($0) }.max() ?? 0
                let finite = set.samples.allSatisfy { $0.allSatisfy(\.isFinite) }
                check(set.sampleRate == 48_000 && set.classSlots.count == slotCount, "loaded at 48 kHz with 10 slots")
                check(set.classSlots[slotIndex(.standard, .down)].count == 2
                      && set.classSlots[slotIndex(.standard, .up)].count == 1
                      && set.classSlots[slotIndex(.space, .down)].count == 1
                      && set.classSlots[slotIndex(.enter, .down)].isEmpty,
                      "slots: standard down 2, standard up 1, space down 1, enter down empty")
                let len = set.samples.map(\.count).max() ?? 0
                check(finite && peak <= 0.95 + 1e-6 && len > 0 && len <= 48_000,
                      "samples finite, peak \(f(Double(peak), 3)) <= 0.95, longest \(len) frames (60 ms source, resampled & trimmed)")
            }
            let missing = PackInfo(id: "pack:missing", name: "Missing", url: root.appendingPathComponent("nope"),
                                   format: .clacktile)
            do {
                _ = try PackLibrary.load(missing, sampleRate: 48_000)
                check(false, "missing pack throws")
            } catch {
                check(!(error.localizedDescription.isEmpty), "missing pack throws: \(error.localizedDescription)")
            }
        } catch {
            check(false, "native pack round trip threw: \(error.localizedDescription)")
        }
    }

    section("selftest: pack hardening (corrupt and hostile pack files)")
    do {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("clacktile-bench-hard-\(getpid())-\(UInt32.random(in: 0...UInt32.max))", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        func pack(_ name: String, config: String) throws -> (URL, PackInfo) {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try config.write(to: folder.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
            return (folder, PackInfo(id: "pack:" + name, name: name, url: folder, format: .mechvibes))
        }
        // uiohook 30/31/32 = A/S/D = mac key codes 0/1/2.
        let multi = #"{ "key_define_type": "multi", "defines": { "30": "a.caf", "31": "b.wav" } }"#
        do {
            // A CAF whose header claims 0.1 Hz (or 1e-300 Hz): before the
            // range check this resampled to 31.7M frames (132 MB) or crashed.
            for rate in [0.1, 1e-300] {
                let (folder, info) = try pack("TinyRate\(rate)", config: multi)
                try writeTestCAF(folder.appendingPathComponent("a.caf"), rate: rate,
                                 samples: (0..<2_000).map { Float(sin(Double($0) * 0.3) * 0.5) })
                try writeTestWAV(folder.appendingPathComponent("b.wav"), hz: 500, rate: 44_100, ms: 60)
                let before = physFootprint()
                let t0 = DispatchTime.now().uptimeNanoseconds
                let set = try PackLibrary.load(info, sampleRate: 48_000)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
                let grew = Int64(bitPattern: physFootprint() &- before)
                check(set.keyOverrides[keyOverrideIndex(0, .down)] == nil
                      && set.keyOverrides[keyOverrideIndex(1, .down)] != nil && ms < 1_000 && grew < 16 << 20,
                      "CAF claiming \(rate) Hz is rejected; the rest of the pack loads (\(f(ms)) ms, \(kbDelta(before, before &+ UInt64(max(0, grew)))))")
            }

            // One float WAV with garbage magnitudes next to a normal clip: the
            // good clip must keep its level and nothing non-finite may survive.
            for garbage: Float in [1e30, .greatestFiniteMagnitude] {
                let (folder, info) = try pack("Garbage\(garbage)",
                                              config: #"{ "key_define_type": "multi", "defines": { "30": "a.wav", "31": "b.wav" } }"#)
                try writeFloatWAV(folder.appendingPathComponent("a.wav"), rate: 44_100,
                                  samples: (0..<2_000).map { $0 < 500 ? 0 : garbage })
                try writeTestWAV(folder.appendingPathComponent("b.wav"), hz: 500, rate: 44_100, ms: 60)
                let set = try PackLibrary.load(info, sampleRate: 48_000)
                let finite = set.samples.allSatisfy { $0.allSatisfy(\.isFinite) }
                let good = set.keyOverrides[keyOverrideIndex(1, .down)]?.first.map { set.samples[$0] } ?? []
                let goodPeak = good.map { abs($0) }.max() ?? 0
                check(finite && goodPeak > 0.1,
                      "float file with \(garbage) samples does not mute the pack (finite \(finite), good clip peak \(f(Double(goodPeak), 3)))")
            }

            // A symlink inside the pack that leads outside it is refused; a
            // link that stays inside still works.
            do {
                let outside = root.appendingPathComponent("outside", isDirectory: true)
                try fm.createDirectory(at: outside, withIntermediateDirectories: true)
                try writeTestWAV(outside.appendingPathComponent("secret.wav"), hz: 700, rate: 44_100, ms: 60)
                let (folder, info) = try pack("Links", config:
                    #"{ "key_define_type": "multi", "defines": { "30": "link/secret.wav", "31": "x.wav", "32": "in.wav" } }"#)
                try writeTestWAV(folder.appendingPathComponent("b.wav"), hz: 500, rate: 44_100, ms: 60)
                try fm.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "../outside")
                try fm.createSymbolicLink(atPath: folder.appendingPathComponent("x.wav").path,
                                          withDestinationPath: "../outside/secret.wav")
                try fm.createSymbolicLink(atPath: folder.appendingPathComponent("in.wav").path, withDestinationPath: "b.wav")
                let set = try PackLibrary.load(info, sampleRate: 48_000)
                check(set.keyOverrides[keyOverrideIndex(0, .down)] == nil
                      && set.keyOverrides[keyOverrideIndex(1, .down)] == nil
                      && set.keyOverrides[keyOverrideIndex(2, .down)] != nil,
                      "symlinks escaping the pack are refused, an in-pack link still loads")
            }

            // Absurd slice times from JSON: 1e300 ms must mean "to the end",
            // not an Int64 overflow (trap in debug, UB/silent key in release).
            do {
                let (folder, info) = try pack("HugeTimes", config:
                    #"{ "key_define_type": "single", "sound": "s.wav", "defines": { "30": [0, 1e300], "31": [1e300, 10], "32": [0, 50] } }"#)
                try writeTestWAV(folder.appendingPathComponent("s.wav"), hz: 500, rate: 44_100, ms: 60)
                let set = try PackLibrary.load(info, sampleRate: 48_000)
                check(set.keyOverrides[keyOverrideIndex(0, .down)] != nil
                      && set.keyOverrides[keyOverrideIndex(1, .down)] == nil
                      && set.keyOverrides[keyOverrideIndex(2, .down)] != nil,
                      "duration 1e300 ms plays to the end of the file; start 1e300 ms is out of range")
            }

            // With ffmpeg installed, one corrupt .ogg in a multi pack only
            // silences its own keys (it used to fail the whole pack).
            if ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].contains(where: fm.isExecutableFile(atPath:)) {
                let (folder, info) = try pack("BadOgg",
                                              config: #"{ "key_define_type": "multi", "defines": { "30": "c.ogg", "31": "b.wav" } }"#)
                var rng = Rng(7)
                try Data((0..<5_000).map { _ in UInt8(truncatingIfNeeded: rng.int(256)) })
                    .write(to: folder.appendingPathComponent("c.ogg"))
                try writeTestWAV(folder.appendingPathComponent("b.wav"), hz: 500, rate: 44_100, ms: 60)
                let set = try PackLibrary.load(info, sampleRate: 48_000)
                check(set.keyOverrides[keyOverrideIndex(0, .down)] == nil
                      && set.keyOverrides[keyOverrideIndex(1, .down)] != nil,
                      "corrupt .ogg (ffmpeg conversion fails) only silences its own key")
            } else {
                print("  skip  corrupt .ogg in a multi pack (ffmpeg not installed)")
            }
        } catch {
            check(false, "pack hardening threw: \(error.localizedDescription)")
        }

        // Conversion cache sweep: leftovers from a crash and long-unused
        // conversions go; fresh files stay.
        do {
            let cache = root.appendingPathComponent("cache", isDirectory: true)
            try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            let now = Date()
            let files: [(String, TimeInterval)] = [(".tmp-old.wav", 3_600), (".tmp-new.wav", 10),
                                                   ("0000000000000001-0000000000000002.wav", 40 * 86_400),
                                                   ("0000000000000003-0000000000000004.wav", 86_400)]
            for (name, age) in files {
                let url = cache.appendingPathComponent(name)
                try Data([0]).write(to: url)
                try fm.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
            }
            let removed = PackLibrary.pruneConversionCache(in: cache, now: now)
            let left = Set(try fm.contentsOfDirectory(atPath: cache.path))
            check(removed == 2 && left == [".tmp-new.wav", "0000000000000003-0000000000000004.wav"],
                  "cache sweep removes a stale .tmp and a 40-day-unused conversion, keeps fresh files (\(left.sorted()))")
        } catch {
            check(false, "cache sweep threw: \(error.localizedDescription)")
        }
    }

    section("selftest: modifier keys (flagsChanged state machine)")
    do {
        let shift = CGEventFlags.maskShift.rawValue, cmd = CGEventFlags.maskCommand.rawValue
        let lShift: UInt64 = 0x2, rShift: UInt64 = 0x4, lCmd: UInt64 = 0x8
        func t(_ code: Int, _ flags: UInt64, _ was: Bool) -> String {
            switch KeyboardMonitor.modifierTransition(code: code, flags: flags, wasPressed: was) {
            case .down?: return "down"
            case .up?: return "up"
            case nil: return "-"
            }
        }
        check(t(56, shift | lShift, false) == "down" && t(56, shift | rShift, true) == "up" && t(56, 0, true) == "up"
              && t(56, 0, false) == "-", "left shift down/up (also while right shift is held); repeated up ignored")
        check(t(55, cmd | lCmd, true) == "down",
              "Command down after a missed release still plays (side bits present)")
        // No side bits (some virtual keyboards): L down, R down, L up (code 56,
        // family bit still set by R), R up, L down again.
        let seq = [t(56, shift, false), t(60, shift, false), t(56, shift, true), t(60, 0, true), t(56, shift, false)]
        check(seq == ["down", "down", "up", "up", "down"],
              "no side bits: shift rollover keeps every press and release (\(seq.joined(separator: " ")))")
        check(t(63, CGEventFlags.maskSecondaryFn.rawValue, false) == "down" && t(0, shift, false) == "-",
              "fn press; non-modifier flagsChanged plays nothing")
    }

    section("selftest: AudioEngine offline (real trigger -> mixer -> bank retirement)")
    do {
        let engine = AudioEngine()
        engine.masterVolume = 1
        check(engine.beginOfflineRendering(), "beginOfflineRendering")
        engine.load(renderBuiltIn(BuiltInProfiles.defaultID, rate: engine.sampleRate))
        let n = 64
        let L = UnsafeMutablePointer<Float>.allocate(capacity: n), R = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { L.deallocate(); R.deallocate() }
        for _ in 0..<100 { engine.renderOffline(left: L, right: R, frames: UInt32(n)) }
        engine.trigger(keyCode: 0, direction: .down, queue: KC_QUEUE_INPUT)
        engine.renderOffline(left: L, right: R, frames: UInt32(n))
        var energy: Float = 0
        for i in 0..<n { energy += L[i] * L[i] + R[i] * R[i] }
        let s1 = engine.stats()
        check(s1.triggers_started == 1 && energy > 0, "trigger plays in the next cycle (energy \(String(format: "%.2e", energy)))")
        var v = Voicing(); v.keyUpSounds = false
        engine.setVoicing(v)
        engine.trigger(keyCode: 0, direction: .up, queue: KC_QUEUE_INPUT)
        engine.renderOffline(left: L, right: R, frames: UInt32(n))
        check(engine.stats().triggers_started == 1, "key-up suppressed when Voicing.keyUpSounds is false")
        engine.load(renderBuiltIn("clicky", rate: engine.sampleRate))
        check(engine.collectRetiredBanks() == 1, "old bank waits for the render thread")
        for _ in 0..<8 { engine.renderOffline(left: L, right: R, frames: UInt32(n)) }
        check(engine.collectRetiredBanks() == 0, "old bank freed after its fade (8 cycles)")
        check(engine.loadedSetID == "builtin:clicky", "loadedSetID \(engine.loadedSetID ?? "nil")")
        engine.endOfflineRendering()
        engine.trigger(keyCode: 0, direction: .down, queue: KC_QUEUE_INPUT)
        check(engine.stats().triggers_dropped_queue_full == 0, "trigger on a stopped engine is ignored")
    }

    // Website quiet bridge: protocol rules (pure) and a live loopback server
    // (WebBridgeTest.swift). Plays nothing, starts no process.
    webBridgeSelftest()
}

/// 16-bit mono PCM WAV with a decaying sine burst.
func writeTestWAV(_ url: URL, hz: Double, rate: Int, ms: Double) throws {
    let n = Int(Double(rate) * ms / 1000)
    var pcm = Data(capacity: n * 2)
    for i in 0..<n {
        let t = Double(i) / Double(rate)
        let v = 0.6 * sin(2 * .pi * hz * t) * exp(-t * 60)
        var s = Int16(max(-32767, min(32767, v * 32767))).littleEndian
        withUnsafeBytes(of: &s) { pcm.append(contentsOf: $0) }
    }
    var d = Data()
    func u32(_ x: UInt32) { var v = x.littleEndian; withUnsafeBytes(of: &v) { d.append(contentsOf: $0) } }
    func u16(_ x: UInt16) { var v = x.littleEndian; withUnsafeBytes(of: &v) { d.append(contentsOf: $0) } }
    d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + pcm.count)); d.append(contentsOf: Array("WAVE".utf8))
    d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
    d.append(contentsOf: Array("data".utf8)); u32(UInt32(pcm.count)); d.append(pcm)
    try d.write(to: url)
}

/// Mono 32-bit float WAV (format 3), samples written as-is (may be garbage).
func writeFloatWAV(_ url: URL, rate: Int, samples: [Float]) throws {
    var d = Data()
    func u32(_ x: UInt32) { var v = x.littleEndian; withUnsafeBytes(of: &v) { d.append(contentsOf: $0) } }
    func u16(_ x: UInt16) { var v = x.littleEndian; withUnsafeBytes(of: &v) { d.append(contentsOf: $0) } }
    let bytes = samples.count * 4
    d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + bytes)); d.append(contentsOf: Array("WAVE".utf8))
    d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(3); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 4)); u16(4); u16(32)
    d.append(contentsOf: Array("data".utf8)); u32(UInt32(bytes))
    for s in samples { u32(s.bitPattern) }
    try d.write(to: url)
}

/// Mono float32 CAF with an arbitrary (possibly absurd) Float64 sample rate.
func writeTestCAF(_ url: URL, rate: Double, samples: [Float]) throws {
    var d = Data()
    func be32(_ x: UInt32) { var v = x.bigEndian; withUnsafeBytes(of: &v) { d.append(contentsOf: $0) } }
    func be64(_ x: UInt64) { var v = x.bigEndian; withUnsafeBytes(of: &v) { d.append(contentsOf: $0) } }
    d.append(contentsOf: Array("caff".utf8)); d.append(contentsOf: [0, 1, 0, 0])   // version 1, flags 0
    d.append(contentsOf: Array("desc".utf8)); be64(32)
    be64(rate.bitPattern); d.append(contentsOf: Array("lpcm".utf8))
    be32(1 | 2)                       // float, little-endian
    be32(4); be32(1); be32(1); be32(32)
    d.append(contentsOf: Array("data".utf8)); be64(UInt64(4 + samples.count * 4)); be32(0)
    for s in samples { var v = s.bitPattern.littleEndian; withUnsafeBytes(of: &v) { d.append(contentsOf: $0) } }
    try d.write(to: url)
}

// MARK: - Bench

func bench() {
    section("bench: kc_mixer_render, 64-frame cycles @ 48 kHz, 48 voices kept active")
    let set = renderBuiltIn(BuiltInProfiles.defaultID, rate: 48_000)
    let bank = SoundBank(set: set, targetRate: 48_000)
    let budgetNs = 64.0 / 48_000 * 1e9
    for jitter in [false, true] {
        guard let m = kc_mixer_create(48, 256, 48_000) else { check(false, "kc_mixer_create"); return }
        kc_mixer_set_rendering(m, true)
        _ = kc_mixer_set_bank(m, bank.bank)
        kc_mixer_set_master_gain(m, 0.5)
        let L = UnsafeMutablePointer<Float>.allocate(capacity: 64), R = UnsafeMutablePointer<Float>.allocate(capacity: 64)
        var rng = Rng(42)
        let count = Int(bank.bank.pointee.count)
        var times: [Double] = []
        times.reserveCapacity(20_000)
        var voiceSum = 0
        for cycle in 0..<22_000 {
            let active = Int(kc_mixer_get_stats(m).active_voices)
            if active < 48 {
                for _ in 0..<(48 - active) {
                    let rate: Float = jitter ? 1 + (rng.unit() + rng.unit() - 1) * 0.02 : 1
                    _ = kc_mixer_push(m, KC_QUEUE_INPUT,
                                      kc_trigger(sample_index: UInt32(rng.int(count)), gain: 0.3,
                                                 pan: rng.unit() * 1.2 - 0.6, rate: rate, generation: 0))
                }
            }
            let t0 = ticks()
            kc_mixer_render(m, L, R, 64)
            let dt = nanos(ticks() - t0)
            if cycle >= 2_000 {          // skip warm-up
                times.append(dt)
                voiceSum += Int(kc_mixer_get_stats(m).active_voices)
            }
        }
        times.sort()
        let mean = times.reduce(0, +) / Double(times.count)
        let st = kc_mixer_get_stats(m)
        print("  \(jitter ? "pitch jitter (interpolated)" : "rate 1.0 (unity path)      "): "
              + "mean \(f(mean, 0)) ns, median \(f(percentile(times, 0.5), 0)) ns, p99 \(f(percentile(times, 0.99), 0)) ns, "
              + "max \(f(times.last!, 0)) ns  = \(f(mean / budgetNs * 100, 3))% of the \(f(budgetNs / 1000, 2)) µs budget "
              + "(avg voices \(f(Double(voiceSum) / Double(times.count), 1)), stolen \(st.voices_stolen))")
        check(mean < budgetNs * 0.05, "mean render cost < 5% of budget")
        kc_mixer_set_rendering(m, false)
        kc_mixer_destroy(m)
        L.deallocate(); R.deallocate()
    }

    section("bench: SwitchSynth.render per profile (6 variants per slot)")
    for p in BuiltInProfiles.all {
        var row = "  \(p.id.padding(toLength: 11, withPad: " ", startingAt: 0))"
        for rate in [48_000.0, 96_000.0] {
            var best = Double.infinity
            var bytes = 0
            for _ in 0..<3 {
                let t0 = ticks()
                let s = SwitchSynth.render(p, sampleRate: rate)
                best = min(best, nanos(ticks() - t0) / 1e6)
                bytes = s.sampleBytes
            }
            row += "  \(Int(rate / 1000)) kHz: \(f(best, 1).leftPad(5)) ms (\(f(Double(bytes) / 1_048_576, 2)) MB)"
            if rate == 96_000 { check(best < 300, "\(p.id) renders in < 300 ms at 96 kHz") }
        }
        print(row)
    }

    section("bench: AudioEngine.trigger() on the calling thread")
    do {
        let engine = AudioEngine()
        engine.masterVolume = 0
        engine.beginOfflineRendering()
        engine.load(set)
        let L = UnsafeMutablePointer<Float>.allocate(capacity: 64), R = UnsafeMutablePointer<Float>.allocate(capacity: 64)
        defer { L.deallocate(); R.deallocate() }
        let keys: [UInt16] = [0, 1, 2, 3, 49, 36, 51, 56, 12, 13, 14, 15]
        var total = 0.0
        var calls = 0
        var batches: [Double] = []
        for round in 0..<10_000 {
            let t0 = ticks()
            for i in 0..<128 {
                let k = keys[(round + i) % keys.count]
                engine.trigger(keyCode: k, direction: (i & 1) == 0 ? .down : .up, queue: KC_QUEUE_INPUT)
            }
            let dt = nanos(ticks() - t0)
            if round >= 500 { total += dt; calls += 128; batches.append(dt / 128) }
            engine.renderOffline(left: L, right: R, frames: 64)   // drain the ring (not timed)
        }
        engine.endOfflineRendering()
        batches.sort()
        let st = engine.stats()
        print("  \(calls) calls: mean \(f(total / Double(calls), 1)) ns/call, "
              + "median batch \(f(percentile(batches, 0.5), 1)) ns/call, p99 batch \(f(percentile(batches, 0.99), 1)) ns/call "
              + "(started \(st.triggers_started), queue-full drops \(st.triggers_dropped_queue_full))")
        check(total / Double(calls) < 1_000, "trigger() < 1 µs per call")
        check(st.triggers_dropped_queue_full == 0, "no queue-full drops at 128 triggers per cycle")
    }
}

extension String {
    func leftPad(_ n: Int) -> String { count >= n ? self : String(repeating: " ", count: n - count) + self }
}

// MARK: - Memory

func memory() {
    section("memory: 2,000,000 keystrokes + 300 pack swaps through AudioEngine (offline render)")
    let baseline = physFootprint()
    let engine = AudioEngine()
    engine.masterVolume = 0.7
    guard engine.beginOfflineRendering() else { check(false, "beginOfflineRendering"); return }
    let rate = engine.sampleRate
    useRepoBundledSounds()
    // Synthesised presets plus the recorded ones (decoded from disk each swap).
    let profiles = BuiltInProfiles.all.map(\.id) + BundledSounds.available.map(\.id)
    let L = UnsafeMutablePointer<Float>.allocate(capacity: 64), R = UnsafeMutablePointer<Float>.allocate(capacity: 64)
    defer { L.deallocate(); R.deallocate() }
    var rng = Rng(7)
    var swaps = 0
    var maxRetiring = 0

    func swapPack(_ id: String) {
        autoreleasepool {
            engine.load(renderBuiltIn(id, rate: rate))   // render -> bank -> publish; SoundSet dropped here
        }
        swaps += 1
    }

    /// Types `n` keystrokes (down + up each) at `perCycle` keystrokes per
    /// 64-frame cycle, swapping packs every `swapEvery` keystrokes.
    func type(_ n: Int, perCycle: Int, swapEvery: Int, onProgress: ((Int) -> Void)? = nil) {
        var done = 0
        var sinceSwap = 0
        var nextMark = n / 4
        while done < n {
            for _ in 0..<perCycle {
                let r = rng.int(140)
                let code = UInt16(r < 128 ? r : 200 + r)      // ~9% unknown codes
                engine.trigger(keyCode: code, direction: .down, queue: KC_QUEUE_INPUT)
                engine.trigger(keyCode: code, direction: .up, queue: KC_QUEUE_INPUT)
            }
            engine.renderOffline(left: L, right: R, frames: 64)
            maxRetiring = max(maxRetiring, engine.collectRetiredBanks())
            done += perCycle
            sinceSwap += perCycle
            if sinceSwap >= swapEvery {
                sinceSwap = 0
                swapPack(profiles[swaps % profiles.count])
            }
            if let cb = onProgress, done >= nextMark {
                cb(done)
                nextMark += n / 4
            }
        }
    }

    // Warm-up: every profile once (so malloc has seen every bank size),
    // plus enough typing to touch every code path.
    for id in profiles { swapPack(id) }
    type(40_000, perCycle: 4, swapEvery: 10_000)
    for _ in 0..<16 { engine.renderOffline(left: L, right: R, frames: 64) }
    _ = engine.collectRetiredBanks()
    let warm = physFootprint()
    let swapsBefore = swaps
    print("  baseline (before engine)      \(mb(baseline))")
    print("  after warm-up                 \(mb(warm))  (\(kbDelta(baseline, warm)) vs baseline; \(swapsBefore) swaps, 40k keystrokes)")

    // Phase A: typing only, one bank. The hot path allocates nothing, so the
    // footprint must not move at all (one 16 KB page of slack).
    let typingStart = physFootprint()
    type(1_000_000, perCycle: 4, swapEvery: Int.max)
    let typingEnd = physFootprint()
    print("  typing only, 1,000,000 keys   \(mb(typingEnd))  (\(kbDelta(typingStart, typingEnd)) vs before)")
    check(Int64(typingEnd) - Int64(typingStart) <= 16 * 1024,
          "typing alone does not grow the footprint (\(kbDelta(typingStart, typingEnd)))")

    // Phase B: 2,000,000 keystrokes with 300 pack swaps spread through them.
    let statsBefore = engine.stats()
    let total = 2_000_000
    let swapEvery = (total / 300 / 4) * 4      // a multiple of perCycle, so exactly >= 300 swaps happen
    var samples: [(Int, UInt64)] = []
    let t0 = ticks()
    type(total, perCycle: 4, swapEvery: swapEvery) { done in
        let fp = physFootprint()
        samples.append((done, fp))
        print("  after \(String(done).leftPad(9)) keystrokes   \(mb(fp))  (\(kbDelta(warm, fp)) vs warm-up)")
    }
    for _ in 0..<16 { engine.renderOffline(left: L, right: R, frames: 64) }
    let left = engine.collectRetiredBanks()
    let secs = nanos(ticks() - t0) / 1e9
    let end = physFootprint()
    let st = engine.stats()
    engine.endOfflineRendering()
    print("  end                           \(mb(end))  (\(kbDelta(warm, end)) vs warm-up)")
    print("  \(swaps - swapsBefore) pack swaps, \(st.triggers_started - statsBefore.triggers_started) voices started, "
          + "\(st.voices_stolen - statsBefore.voices_stolen) stolen, peak voices \(st.peak_active_voices), "
          + "queue-full drops \(st.triggers_dropped_queue_full), bad index \(st.triggers_dropped_bad_index), "
          + "max banks awaiting retirement \(maxRetiring), \(f(secs, 1)) s")
    let maxGrowth = samples.map { Int64($0.1) - Int64(warm) }.max() ?? 0
    check(swaps - swapsBefore >= 300, "at least 300 pack swaps (\(swaps - swapsBefore))")
    check(left == 0, "every retired bank was freed")
    check(Int64(end) - Int64(warm) <= 256 * 1024,
          "growth after warm-up \(kbDelta(warm, end)) <= 256 KB (largest checkpoint \(String(format: "%+.1f KB", Double(maxGrowth) / 1024)))")
    check(st.triggers_dropped_queue_full == 0, "no queue-full drops")
}

// MARK: - Latency

func latency() {
    section("latency: real default output device, 64-frame buffer, master volume 0 (silent)")
    let engine = AudioEngine()
    engine.masterVolume = 0          // silence: the mixer's master gain starts at 0 and stays there
    engine.preferredBufferFrames = 64
    var v = Voicing(); v.keyUpSounds = false
    engine.setVoicing(v)
    engine.load(renderBuiltIn(BuiltInProfiles.defaultID, rate: engine.sampleRate))
    do {
        try engine.start()
    } catch {
        check(false, "AudioEngine.start(): \(error.localizedDescription)")
        return
    }
    defer { engine.stop() }
    usleep(300_000)                  // let the I/O cycle settle
    let r = engine.latencyReport()
    let ms = { (frames: UInt32) in f(Double(frames) / r.sampleRate * 1000, 2) }
    print("  device            \(r.deviceName)\(r.isBluetooth ? " (Bluetooth)" : "")")
    print("  sample rate       \(f(r.sampleRate, 0)) Hz")
    print("  buffer            \(r.bufferFrames) frames (\(ms(r.bufferFrames)) ms)")
    print("  device latency    \(r.deviceLatencyFrames) frames (\(ms(r.deviceLatencyFrames)) ms)")
    print("  safety offset     \(r.safetyOffsetFrames) frames (\(ms(r.safetyOffsetFrames)) ms)")
    print("  stream latency    \(r.streamLatencyFrames) frames (\(ms(r.streamLatencyFrames)) ms)")
    print("  total (report)    \(f(r.totalMilliseconds, 2)) ms  = (2 x buffer + device + safety + stream) / rate")
    check(r.bufferFrames > 0 && r.sampleRate > 0, "latency report is populated")
    check(r.bufferFrames <= 64 || r.isBluetooth, "buffer applied (64 requested, \(r.bufferFrames) in effect)")

    // trigger -> render pickup. The mixer counts triggers_started when the
    // render callback drains the ring at the top of a cycle, so spinning on
    // that counter (a relaxed atomic read, ~ns) timestamps the consuming cycle.
    var rng = Rng(99)
    var pickups: [Double] = []
    var cycles: [UInt64] = []
    var missed = 0
    for _ in 0..<300 {
        usleep(useconds_t(3_000 + rng.int(9_000)))
        let s0 = engine.stats()
        let t0 = ticks()
        engine.trigger(keyCode: 0, direction: .down, queue: KC_QUEUE_INPUT)
        var got = false
        while nanos(ticks() - t0) < 100_000_000 {
            let s = engine.stats()
            if s.triggers_started > s0.triggers_started {
                pickups.append(nanos(ticks() - t0) / 1000)
                cycles.append(s.render_cycles - s0.render_cycles)
                got = true
                break
            }
        }
        if !got { missed += 1 }
    }
    pickups.sort()
    let bufUs = Double(r.bufferFrames) / r.sampleRate * 1e6
    let med = percentile(pickups, 0.5)
    print("  trigger -> render pickup over \(pickups.count) presses (µs): min \(f(pickups.first ?? .nan)) "
          + "median \(f(med)) p95 \(f(percentile(pickups, 0.95))) p99 \(f(percentile(pickups, 0.99))) "
          + "max \(f(pickups.last ?? .nan))  (one buffer = \(f(bufUs)) µs; cycles elapsed max \(cycles.max() ?? 0))")
    let outputMs = Double(r.bufferFrames + r.deviceLatencyFrames + r.safetyOffsetFrames + r.streamLatencyFrames)
        / r.sampleRate * 1000
    print("  after pickup the cycle reaches the speaker in (buffer + device + safety + stream) = \(f(outputMs, 2)) ms")
    print("  estimated key -> sound (excl. HID/event-tap hop): median \(f(med / 1000 + outputMs, 2)) ms, "
          + "worst \(f((pickups.last ?? 0) / 1000 + outputMs, 2)) ms")
    check(missed == 0, "every trigger was picked up (\(missed) missed)")
    check(med <= bufUs * 1.5 + 500, "median pickup <= 1.5 buffers + 0.5 ms")
    let st = engine.stats()
    check(st.triggers_dropped_bad_index == 0 && st.triggers_dropped_queue_full == 0, "no drops")
}

// MARK: - Previews

func previews(_ dir: String) {
    section("previews -> \(dir)")
    let url = URL(fileURLWithPath: dir, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    } catch {
        check(false, "create \(dir): \(error.localizedDescription)")
        return
    }
    let text = "the quick brown fox jumps over the lazy dog"
    for p in BuiltInProfiles.all {
        let out = url.appendingPathComponent("\(p.id).wav")
        do {
            let t0 = ticks()
            try SwitchSynth.renderPreviewWAV(p, text: text, sampleRate: 48_000, to: out)
            let size = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int) ?? 0
            check(size > 44, "\(p.id).wav  \(size / 1024) KB in \(f(nanos(ticks() - t0) / 1e6, 0)) ms")
        } catch {
            check(false, "\(p.id): \(error.localizedDescription)")
        }
    }
}

// MARK: - Web export

/// Mono 16-bit PCM WAV.
func writeMono16WAV(_ url: URL, rate: Int, samples: [Float]) throws {
    var pcm = Data(capacity: samples.count * 2)
    for x in samples {
        let v = x.isFinite ? max(-1, min(1, x)) : 0
        var s = Int16(v * 32767).littleEndian
        withUnsafeBytes(of: &s) { pcm.append(contentsOf: $0) }
    }
    var d = Data()
    func u32(_ x: UInt32) { var v = x.littleEndian; withUnsafeBytes(of: &v) { d.append(contentsOf: $0) } }
    func u16(_ x: UInt16) { var v = x.littleEndian; withUnsafeBytes(of: &v) { d.append(contentsOf: $0) } }
    d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + pcm.count)); d.append(contentsOf: Array("WAVE".utf8))
    d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
    d.append(contentsOf: Array("data".utf8)); u32(UInt32(pcm.count)); d.append(pcm)
    try d.write(to: url)
}

/// `--export-web DIR`: the sounds for the website's typing demo. For every
/// built-in preset (synthesised, then bundled recordings, in menu order) it
/// writes a few variants per key class and direction as small mono WAVs
/// (`<id>/<class>-<down|up>-<n>.wav`), a typing preview
/// (`previews/<id>.wav`, the same simulation as `--previews`) and
/// `manifest.json` describing it all. site/build-sounds.sh converts the WAVs
/// for the web.
func exportWeb(_ dir: String) {
    section("web export -> \(dir)")
    useRepoBundledSounds()
    let root = URL(fileURLWithPath: dir, isDirectory: true)
    let fm = FileManager.default
    let rate = 48_000
    let text = "the quick brown fox jumps over the lazy dog"
    let classNames: [KeyClass: String] = [.standard: "standard", .modifier: "modifier",
                                          .backspace: "backspace", .enter: "enter", .space: "space"]
    do {
        try fm.createDirectory(at: root.appendingPathComponent("previews"), withIntermediateDirectories: true)
    } catch {
        check(false, "create \(dir): \(error.localizedDescription)")
        return
    }

    struct Entry { let id, name, kind, blurb: String; let set: SoundSet }
    var entries: [Entry] = []
    for p in BuiltInProfiles.all {
        entries.append(Entry(id: p.id, name: p.name, kind: p.kind, blurb: p.blurb,
                             set: SwitchSynth.render(p, sampleRate: Double(rate))))
    }
    for s in BundledSounds.all {
        do {
            entries.append(Entry(id: s.id, name: s.name, kind: "Recorded", blurb: s.blurb,
                                 set: try BundledSounds.load(s, sampleRate: Double(rate))))
        } catch {
            check(false, "\(s.id): \(error.localizedDescription)")
        }
    }

    var presets: [[String: Any]] = []
    for e in entries {
        let presetDir = root.appendingPathComponent(e.id, isDirectory: true)
        try? fm.removeItem(at: presetDir)
        do {
            try fm.createDirectory(at: presetDir, withIntermediateDirectories: true)
            var slots: [String: [String: [String]]] = [:]
            var files = 0
            for kc in KeyClass.allCases {
                var byDir: [String: [String]] = [:]
                for kd in KeyDirection.allCases {
                    let slot = slotIndex(kc, kd)
                    guard e.set.classSlots.indices.contains(slot) else { continue }
                    // Alpha key-downs are most of what anyone hears: give them one extra.
                    let limit = (kc == .standard && kd == .down) ? 4 : 3
                    var names: [String] = []
                    for (n, index) in e.set.classSlots[slot].prefix(limit).enumerated() {
                        let name = "\(classNames[kc]!)-\(kd == .down ? "down" : "up")-\(n + 1).wav"
                        try writeMono16WAV(presetDir.appendingPathComponent(name), rate: rate,
                                           samples: e.set.samples[index])
                        names.append("\(e.id)/\(name)")
                        files += 1
                    }
                    if !names.isEmpty { byDir[kd == .down ? "down" : "up"] = names }
                }
                if !byDir.isEmpty { slots[classNames[kc]!] = byDir }
            }
            let preview = root.appendingPathComponent("previews/\(e.id).wav")
            try SwitchSynth.renderPreviewWAV(e.set, text: text, to: preview)
            presets.append(["id": e.id, "name": e.name, "kind": e.kind, "blurb": e.blurb,
                            "preview": "previews/\(e.id).wav", "slots": slots])
            check(files > 0, "\(e.id): \(files) samples + preview")
        } catch {
            check(false, "\(e.id): \(error.localizedDescription)")
        }
    }
    let manifest: [String: Any] = ["sampleRate": rate, "defaultID": BuiltInProfiles.defaultID,
                                   "presets": presets]
    do {
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: root.appendingPathComponent("manifest.json"))
        check(true, "manifest.json  \(presets.count) presets")
    } catch {
        check(false, "manifest.json: \(error.localizedDescription)")
    }
}

// MARK: - Main

var args = Array(CommandLine.arguments.dropFirst())
var modes: [String] = []
var previewDir: String?
var exportWebDir: String?
while !args.isEmpty {
    let a = args.removeFirst()
    switch a {
    case "--selftest", "--bench", "--memory", "--latency", "--update-test": modes.append(a)
    case "--previews":
        guard !args.isEmpty else { fputs("--previews needs a directory\n", stderr); exit(64) }
        previewDir = args.removeFirst()
    case "--export-web":
        guard !args.isEmpty else { fputs("--export-web needs a directory\n", stderr); exit(64) }
        exportWebDir = args.removeFirst()
    case "-h", "--help":
        print("usage: clacktile-bench [--selftest] [--bench] [--memory] [--latency] [--update-test] [--previews DIR] [--export-web DIR]")
        exit(0)
    default:
        fputs("unknown option \(a)\n", stderr)
        exit(64)
    }
}
if modes.isEmpty && previewDir == nil && exportWebDir == nil { modes = ["--selftest", "--bench", "--memory", "--latency"] }

print("clacktile-bench  pid \(getpid())  footprint at start \(mb(physFootprint()))")
for mode in modes {
    switch mode {
    case "--selftest": selftest()
    case "--bench": bench()
    case "--memory": memory()
    case "--latency": latency()
    case "--update-test": updateTest()
    default: break
    }
}
if let dir = previewDir { previews(dir) }
if let dir = exportWebDir { exportWeb(dir) }

print("")
if failures.isEmpty {
    print("ALL CHECKS PASSED")
    exit(0)
} else {
    print("\(failures.count) CHECK(S) FAILED:")
    for f in failures { print("  - \(f)") }
    exit(1)
}
