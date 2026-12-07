// The three flags the keyboard event-tap thread needs on every keystroke:
// enabled, play-on-repeat, and quiet.
//
// Quiet is set while the Clacktile website's own keyboard is on screen and
// asking the app to stay silent (WebBridgeServer heartbeats; AppDelegate owns
// the deadline). It is a separate bit rather than "enabled = false" because
// the two have different owners and lifetimes: the user's on/off switch and
// the website's few-second hold must never overwrite each other, so
// set(enabled:playOnRepeat:) preserves it and setQuiet(_:) touches only it.
// Folding it into the same word keeps the hot path exactly as cheap as with
// two flags: one uncontended lock, one word load, one mask compare.
//
// Why not read Settings there? UserDefaults takes locks shared with the rest
// of the process, can touch the disk and allocates - none of which belongs on
// the tap thread, where any stall delays the keystroke's sound (and, if long
// enough, makes macOS disable the tap).
//
// Why a lock and not an atomic? The package targets macOS 13, and Swift's
// `Synchronization.Atomic` needs macOS 15; mixing C into this target is not
// allowed by SwiftPM. An os_unfair_lock is the documented-acceptable tool
// here (docs/ARCHITECTURE.md: "the tap thread may take an uncontended
// os_unfair_lock"). It is held for a single word load/store, and the only
// other party is the main thread when the user flips a setting, so contention
// is practically nil and it never allocates. (The quiet bit adds main-thread
// writes only when a website quiet window starts or ends, not per heartbeat.)
//
// The lock and the flag word live in manually allocated memory: an
// os_unfair_lock must never move, and Swift does not guarantee a stable
// address for a stored property passed with `&`. Allocated once, freed in
// deinit, so the footprint is constant.

import Foundation
import os

final class TapGate: @unchecked Sendable {
    private static let enabledBit: UInt32 = 1 << 0
    private static let repeatBit: UInt32 = 1 << 1
    /// The website asked for silence (see the file header).
    private static let quietBit: UInt32 = 1 << 2

    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let bits: UnsafeMutablePointer<UInt32>

    init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        bits = .allocate(capacity: 1)
        bits.initialize(to: 0)
    }

    deinit {
        bits.deinitialize(count: 1)
        bits.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    /// Main thread. Leaves the quiet bit as it is.
    func set(enabled: Bool, playOnRepeat: Bool) {
        let value = (enabled ? Self.enabledBit : 0) | (playOnRepeat ? Self.repeatBit : 0)
        os_unfair_lock_lock(lock)
        bits.pointee = (bits.pointee & Self.quietBit) | value
        os_unfair_lock_unlock(lock)
    }

    /// Main thread. Silences (or un-silences) every keystroke without
    /// touching the enabled / play-on-repeat bits.
    func setQuiet(_ quiet: Bool) {
        os_unfair_lock_lock(lock)
        if quiet {
            bits.pointee |= Self.quietBit
        } else {
            bits.pointee &= ~Self.quietBit
        }
        os_unfair_lock_unlock(lock)
    }

    /// Tap thread (hot path). Decides whether this event should make a sound:
    /// enabled and not quiet (one mask compare), and not an auto-repeat
    /// unless play-on-repeat is set.
    @inline(__always)
    func shouldPlay(isRepeat: Bool) -> Bool {
        os_unfair_lock_lock(lock)
        let value = bits.pointee
        os_unfair_lock_unlock(lock)
        guard value & (Self.enabledBit | Self.quietBit) == Self.enabledBit else { return false }
        return !isRepeat || value & Self.repeatBit != 0
    }
}
