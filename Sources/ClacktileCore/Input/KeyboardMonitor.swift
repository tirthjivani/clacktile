// Keyboard input: a listen-only CGEvent tap at the HID level, serviced by a
// dedicated high-priority thread.
//
// Why this shape:
//  * `.cghidEventTap` + `.headInsertEventTap` sees events at the earliest point
//    user space can, before the window server routes them to an app.
//  * `.listenOnly` means the tap can never delay, drop or alter input (the
//    system does not wait for our callback before delivering the event), and it
//    only needs Input Monitoring permission.
//  * A dedicated thread with its own CFRunLoop at QoS .userInteractive means
//    nothing on the main thread (menus, pack loading, timers) can sit between a
//    keystroke and the sound trigger.
//
// Real-time rules for the per-event path (`handle(type:event:)`): no
// allocation, no locks other than an uncontended unfair lock on rare paths,
// no logging, no ObjC object creation. The handler is called synchronously on
// the tap thread and must not block.

import CoreGraphics
import Foundation
import os

public final class KeyboardMonitor: @unchecked Sendable {
    // @unchecked Sendable: state shared between threads is limited to
    // (a) the `TapSession`, whose cross-thread fields are either immutable,
    // lock-protected, or ordered by semaphores (see its comments), and
    // (b) `pressed`/`capsLockOn`, which main touches only while no tap thread
    // exists. Everything else is main-thread-only.

    /// handler runs on the monitor's own thread. It must not block.
    public typealias Handler = (_ keyCode: UInt16, _ direction: KeyDirection, _ isRepeat: Bool) -> Void

    /// Main thread.
    public private(set) var isRunning = false

    /// Called on the main queue when the system tears the tap down underneath
    /// us (e.g. Input Monitoring revoked, or the tap was disabled and could not
    /// be re-enabled). By the time it runs the monitor has already stopped
    /// itself (`isRunning == false`); the app may call `start()` again later.
    public var onInvalidated: (() -> Void)?

    private let handler: Handler

    /// Pressed state per virtual keycode, 0 or 1. Allocated once for the
    /// monitor's lifetime (not per start). While running it is owned solely by
    /// the tap thread; `start()` resets it before the thread exists.
    private let pressed: UnsafeMutablePointer<UInt8>
    private static let keyCodeLimit = 128

    /// Last caps-lock state seen in a caps flagsChanged event (see
    /// `handleCapsLock`). Tap thread while running; seeded by `start()`.
    private var capsLockOn = false

    /// The running tap. Set on main before the tap thread starts and cleared
    /// on main after it has exited, so the tap thread may read it (rare paths
    /// only) without further synchronisation.
    private var session: TapSession?

    public init(handler: @escaping Handler) {
        self.handler = handler
        pressed = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.keyCodeLimit)
        pressed.initialize(repeating: 0, count: Self.keyCodeLimit)
    }

    deinit {
        // Nothing on the tap thread holds a strong reference to the monitor
        // (the thread holds the session; the tap's userInfo is unretained), so
        // a forgotten running monitor does reach deinit, and stopping here
        // joins the thread before our storage goes away. Do not drop the last
        // reference from inside the handler: joining the tap thread from the
        // tap thread would deadlock.
        autoreleasepool { stopSession() }
        pressed.deinitialize(count: Self.keyCodeLimit)
        pressed.deallocate()
    }

    // MARK: - Lifecycle (main thread)

    /// Main thread. Returns false if the tap cannot be created (most often:
    /// Input Monitoring not granted). Never shows the permission prompt; use
    /// `InputPermission.request()` for that. Returns only once the tap's run
    /// loop source is installed, the tap is enabled and its run loop is
    /// running, so a `stop()` immediately afterwards is always effective.
    @discardableResult
    public func start() -> Bool {
        assert(Thread.isMainThread, "KeyboardMonitor.start() must be called on the main thread")
        // The TCC preflight, NSThread and CG calls autorelease a few objects.
        // A local pool keeps repeated start/stop flat even for callers with no
        // run loop draining pools (e.g. the headless bench cycling in a loop).
        return autoreleasepool { startSession() }
    }

    /// Main thread. Safe to call when not running. When it returns, the
    /// handler will not be called again and every resource of the session has
    /// been released.
    public func stop() {
        assert(Thread.isMainThread, "KeyboardMonitor.stop() must be called on the main thread")
        autoreleasepool { stopSession() }
    }

    private func startSession() -> Bool {
        if isRunning { return true }

        // Creating a keyboard tap without permission makes macOS show the
        // Input Monitoring prompt as a side effect. The app owns that moment
        // (onboarding), so bail out quietly instead.
        guard InputPermission.isGranted else { return false }

        // Build the layout table here, on the main thread, so its one-time
        // lazy initialisation (an allocation under swift_once) never happens on
        // the tap thread during the first keystroke.
        _ = KeyLayout.info(forKeyCode: 0)

        let mask: CGEventMask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
            | (CGEventMask(1) << CGEventType.flagsChanged.rawValue)

        // userInfo is unretained: the monitor outlives the tap because stop()
        // (also run from deinit) disables the tap, joins the thread that
        // services it and invalidates the port before returning.
        guard let port = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: keyboardMonitorTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            return false
        }

        // Reset tap-thread state while no tap thread exists.
        pressed.update(repeating: 0, count: Self.keyCodeLimit)
        capsLockOn = CGEventSource.flagsState(.hidSystemState).contains(.maskAlphaShift)

        let session = TapSession(port: port, source: source, monitor: self)
        self.session = session

        // The thread captures only the session, never the monitor, so it
        // cannot keep a forgotten monitor alive.
        let thread = Thread { KeyboardMonitor.runTapThread(session) }
        thread.name = "Clacktile.KeyboardMonitor"
        thread.qualityOfService = .userInteractive
        thread.start()
        session.ready.wait()

        TapPortRegistry.register(port: port, monitor: self)
        isRunning = true
        return true
    }

    private func stopSession() {
        guard isRunning, let session else { return }
        isRunning = false
        let port = session.port

        // Put CG's own invalidation callback back first, so invalidating the
        // port below is not mistaken for a system invalidation.
        TapPortRegistry.unregister(port: port)

        session.stopRequested.withLock { $0 = true }
        CGEvent.tapEnable(tap: port, enable: false)
        if let runLoop = session.runLoop {
            // Effective because start() only returned once the run loop was
            // inside CFRunLoopRun (a stop sent before the loop is entered would
            // be lost).
            CFRunLoopStop(runLoop)
        }
        // Join: after this no callback can be running or start.
        session.exited.wait()

        CFRunLoopSourceInvalidate(session.source)
        CFMachPortInvalidate(port)
        self.session = nil
    }

    // MARK: - Tap thread

    private static func runTapThread(_ session: TapSession) {
        // One pool for the thread's whole life: it catches anything CF/CG
        // autoreleases while setting the run loop up or tearing it down. The
        // per-event path creates no ObjC objects, so no per-event pool is
        // needed (and adding one would cost a push/pop per keystroke).
        autoreleasepool {
            let runLoop = CFRunLoopGetCurrent()!
            session.runLoop = runLoop
            CFRunLoopAddSource(runLoop, session.source, .defaultMode)
            CGEvent.tapEnable(tap: session.port, enable: true)

            // Signal readiness from *inside* the run loop: a block scheduled
            // here runs on the loop's first pass, i.e. after CFRunLoopRun has
            // set up its per-run state, so a CFRunLoopStop from stop() can no
            // longer be lost.
            var signalled = false
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) {
                signalled = true
                session.ready.signal()
            }
            // Returns on CFRunLoopStop, or if the system invalidated the port
            // (its source is removed, leaving the mode empty).
            CFRunLoopRun()
            if !signalled { session.ready.signal() }   // never leave start() waiting
            CFRunLoopRemoveSource(runLoop, session.source, .defaultMode)
        }
        if !session.stopRequested.withLock({ $0 }) {
            session.monitor?.reportInvalidation(of: session.port)
        }
        session.exited.signal()
    }

    /// Any thread. Rare path (allocation is fine here): hops to main, where
    /// the session is torn down and `onInvalidated` is called. A stale report
    /// (session already stopped or replaced) is ignored there.
    fileprivate func reportInvalidation(of port: CFMachPort) {
        DispatchQueue.main.async { [weak self] in
            self?.handleSystemInvalidation(of: port)
        }
    }

    private func handleSystemInvalidation(of port: CFMachPort) {
        guard isRunning, session?.port === port else { return }
        stop()
        onInvalidated?()
    }

    /// Tap thread, once per event. The real-time path.
    @inline(__always)
    fileprivate func handle(type: CGEventType, event: CGEvent) {
        switch type {
        case .keyDown:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            guard code >= 0, code < Self.keyCodeLimit else { return }
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                // Auto-repeat: passed through flagged so the app can honour
                // "play on repeat". Pressed state is left alone: if we never
                // saw this key's down (held across a tap re-enable), its up
                // stays suppressed.
                handler(UInt16(code), .down, true)
            } else {
                // A non-repeat keyDown is always a fresh physical press (HID
                // sends exactly one per press). If the key is already marked
                // pressed we missed its release (e.g. while the tap was
                // disabled), so this is still emitted rather than suppressed.
                pressed[Int(code)] = 1
                handler(UInt16(code), .down, false)
            }

        case .keyUp:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            guard code >= 0, code < Self.keyCodeLimit else { return }
            // Never emit an up without a down.
            guard pressed[Int(code)] != 0 else { return }
            pressed[Int(code)] = 0
            handler(UInt16(code), .up, false)

        case .flagsChanged:
            handleFlagsChanged(event)

        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // Rare path. A listen-only tap is not normally timed out (the
            // system does not wait for us), but the system can still disable
            // it, e.g. around secure input. Ignore the disable that stop()
            // itself causes.
            guard let session, !session.stopRequested.withLock({ $0 }) else { return }
            let port = session.port
            // Releases that happened while disabled were never seen: forget
            // every pressed key so a stale entry cannot swallow the next press
            // of a modifier (whose down is deduplicated) or emit a stray up.
            pressed.update(repeating: 0, count: Self.keyCodeLimit)
            CGEvent.tapEnable(tap: port, enable: true)
            if !CGEvent.tapIsEnabled(tap: port) {
                // Could not come back (permission revoked, port dead).
                reportInvalidation(of: port)
            }

        default:
            break
        }
    }

    // MARK: - Modifiers

    // Device-dependent modifier bits (IOKit NX_DEVICE*KEYMASK), which say
    // *which side* is held. CGEventFlags only names the device-independent
    // family bits, so these are spelled out.
    private static let deviceLeftControl: UInt64 = 0x0000_0001   // NX_DEVICELCTLKEYMASK
    private static let deviceLeftShift: UInt64 = 0x0000_0002     // NX_DEVICELSHFTKEYMASK
    private static let deviceRightShift: UInt64 = 0x0000_0004    // NX_DEVICERSHFTKEYMASK
    private static let deviceLeftCommand: UInt64 = 0x0000_0008   // NX_DEVICELCMDKEYMASK
    private static let deviceRightCommand: UInt64 = 0x0000_0010  // NX_DEVICERCMDKEYMASK
    private static let deviceLeftOption: UInt64 = 0x0000_0020    // NX_DEVICELALTKEYMASK
    private static let deviceRightOption: UInt64 = 0x0000_0040   // NX_DEVICERALTKEYMASK
    private static let deviceRightControl: UInt64 = 0x0000_2000  // NX_DEVICERCTLKEYMASK

    @inline(__always)
    private func handleFlagsChanged(_ event: CGEvent) {
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags.rawValue
        if code == 57 { // kVK_CapsLock
            handleCapsLock(flags: flags)
            return
        }
        guard code >= 0 && code < Self.keyCodeLimit,
              let direction = Self.modifierTransition(code: code, flags: flags,
                                                      wasPressed: pressed[code] != 0) else { return }
        pressed[code] = direction == .down ? 1 : 0
        handler(UInt16(code), direction, false)
    }

    /// OR of the eight device-dependent (left/right) modifier bits.
    public static let deviceSidedMask: UInt64 = 0x217F

    /// What a flagsChanged for a sided modifier (or fn) means, given whether
    /// the key was already marked pressed. nil = nothing to play (a repeated
    /// release, or a code that is not a modifier). Pure and allocation-free;
    /// public so clacktile-bench can test it without a real event tap.
    ///
    /// A flagsChanged names the key that changed, so a second "down" for a key
    /// already marked pressed is never a no-op:
    ///  * with left/right bits present (every normal HID keyboard), its
    ///    release was missed (session switch, tap paused), so the press plays,
    ///    as the keyDown branch does for a repeated non-repeat down;
    ///  * without them, sideIsDown's fallback misread this key's release while
    ///    the other side is still held (the family bit stays set), so it is an up.
    public static func modifierTransition(code: Int, flags: UInt64,
                                          wasPressed: Bool) -> KeyDirection? {
        let isDown: Bool
        switch code {
        case 56: // kVK_Shift
            isDown = sideIsDown(flags, side: Self.deviceLeftShift, otherSide: Self.deviceRightShift,
                                family: CGEventFlags.maskShift.rawValue)
        case 60: // kVK_RightShift
            isDown = sideIsDown(flags, side: Self.deviceRightShift, otherSide: Self.deviceLeftShift,
                                family: CGEventFlags.maskShift.rawValue)
        case 59: // kVK_Control
            isDown = sideIsDown(flags, side: Self.deviceLeftControl, otherSide: Self.deviceRightControl,
                                family: CGEventFlags.maskControl.rawValue)
        case 62: // kVK_RightControl
            isDown = sideIsDown(flags, side: Self.deviceRightControl, otherSide: Self.deviceLeftControl,
                                family: CGEventFlags.maskControl.rawValue)
        case 58: // kVK_Option
            isDown = sideIsDown(flags, side: Self.deviceLeftOption, otherSide: Self.deviceRightOption,
                                family: CGEventFlags.maskAlternate.rawValue)
        case 61: // kVK_RightOption
            isDown = sideIsDown(flags, side: Self.deviceRightOption, otherSide: Self.deviceLeftOption,
                                family: CGEventFlags.maskAlternate.rawValue)
        case 55: // kVK_Command
            isDown = sideIsDown(flags, side: Self.deviceLeftCommand, otherSide: Self.deviceRightCommand,
                                family: CGEventFlags.maskCommand.rawValue)
        case 54: // kVK_RightCommand
            isDown = sideIsDown(flags, side: Self.deviceRightCommand, otherSide: Self.deviceLeftCommand,
                                family: CGEventFlags.maskCommand.rawValue)
        case 63: // kVK_Function (fn / Globe): no sided bits; one key only.
            isDown = flags & CGEventFlags.maskSecondaryFn.rawValue != 0
        default:
            // flagsChanged also fires for non-modifier reasons (e.g. keycode 0
            // when a flag changes programmatically); nothing to play.
            return nil
        }

        if isDown {
            if wasPressed && code != 63 && flags & deviceSidedMask == 0 {
                return .up   // fallback misread: this is the release
            }
            return .down     // new press, or a press after a missed release
        }
        // An up while already up is a repeated report.
        return wasPressed ? .up : nil
    }

    /// Is the modifier on `side` held, according to `flags`?
    ///
    /// Primary signal: the device-dependent bit for that side. Fallback for
    /// keyboards/drivers that do not set device-dependent bits at all (some
    /// third-party and virtual keyboards): if neither side's bit is set but
    /// the family bit is, the only explanation is this key.
    @inline(__always)
    private static func sideIsDown(_ flags: UInt64, side: UInt64, otherSide: UInt64, family: UInt64) -> Bool {
        if flags & side != 0 { return true }
        return flags & otherSide == 0 && flags & family != 0
    }

    /// Caps lock is special: its flag is a *toggle state*, not "key held".
    ///
    /// On current macOS the HID system reports caps lock with one
    /// flagsChanged per physical press, carrying the new (toggled) state; the
    /// release is normally not reported at all (and a very short tap may be
    /// swallowed by Apple's caps-lock delay, producing no event). Some
    /// keyboards/remappers do report the release as a second flagsChanged with
    /// the state unchanged.
    ///
    /// Rule chosen, which is correct for both behaviours without timers (a
    /// delayed synthetic up would need a timer on the tap thread):
    ///  * the state differs from the last caps event -> a press -> `.down`;
    ///  * the state is unchanged and we are inside a press -> a reported
    ///    release -> `.up`.
    /// When only presses are reported, caps lock therefore plays its down
    /// sound on every press and never an up sound, which matches what the user
    /// physically did as closely as the OS lets us know.
    ///
    /// If something else flips caps lock between presses (another keyboard,
    /// software), the first press afterwards may read as a release; the next
    /// one is correct again.
    @inline(__always)
    private func handleCapsLock(flags: UInt64) {
        let code = 57
        let on = flags & CGEventFlags.maskAlphaShift.rawValue != 0
        if on == capsLockOn && pressed[code] != 0 {
            pressed[code] = 0
            handler(UInt16(code), .up, false)
        } else {
            capsLockOn = on
            pressed[code] = 1
            handler(UInt16(code), .down, false)
        }
    }
}

// MARK: - Session

/// Everything one running tap needs, shared by the main thread and the tap
/// thread. One is allocated per start() (never per event).
private final class TapSession: @unchecked Sendable {
    // @unchecked Sendable: `port`/`source`/the semaphores are immutable
    // references to thread-safe objects; `stopRequested` is lock-protected;
    // `runLoop` is written by the tap thread before it signals `ready` and read
    // by main only after waiting on `ready`.

    let port: CFMachPort
    let source: CFRunLoopSource
    /// Signalled from inside the tap thread's running run loop.
    let ready = DispatchSemaphore(value: 0)
    /// Signalled as the tap thread's last action: stop()'s join.
    let exited = DispatchSemaphore(value: 0)
    /// Set by main before it stops the run loop; tells the tap thread "asked
    /// to stop" apart from "the system invalidated the tap". Read only on rare
    /// paths, never per keystroke.
    let stopRequested = OSAllocatedUnfairLock(initialState: false)
    var runLoop: CFRunLoop?
    /// Weak: only used to report a system invalidation; must not keep a
    /// forgotten monitor alive.
    weak var monitor: KeyboardMonitor?

    init(port: CFMachPort, source: CFRunLoopSource, monitor: KeyboardMonitor) {
        self.port = port
        self.source = source
        self.monitor = monitor
    }
}

// MARK: - C callback

/// The CGEventTap callback. A plain function so it converts to a
/// `@convention(c)` pointer (no captures); the monitor comes in via userInfo.
private func keyboardMonitorTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                        userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if let userInfo {
        // _withUnsafeGuaranteedRef: use the unretained reference without a
        // retain/release pair per event. Sound because stop() joins this
        // thread before the monitor can be freed.
        Unmanaged<KeyboardMonitor>.fromOpaque(userInfo)._withUnsafeGuaranteedRef {
            $0.handle(type: type, event: event)
        }
    }
    // Listen-only: the return value is ignored by the system, but returning
    // the event unchanged is the documented convention.
    return Unmanaged.passUnretained(event)
}

// MARK: - Invalidation registry

/// Maps live tap ports to their monitors so a CFMachPort invalidation (the
/// system tearing the tap down) can be routed back to the right monitor.
///
/// Why a registry: CFMachPortInvalidationCallBack passes the port's context
/// `info`, which belongs to CoreGraphics (it created the port), not to us.
/// CG may also have installed its own invalidation callback, so ours chains to
/// whatever was there before and restores it on unregister.
///
/// Touched only on start/stop and on invalidation: never per keystroke.
private enum TapPortRegistry {
    fileprivate struct Entry {
        let port: CFMachPort
        weak var monitor: KeyboardMonitor?
        let previous: CFMachPortInvalidationCallBack?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [Entry] = []

    static func register(port: CFMachPort, monitor: KeyboardMonitor) {
        lock.lock()
        let previous = CFMachPortGetInvalidationCallBack(port)
        entries.append(Entry(port: port, monitor: monitor, previous: previous))
        lock.unlock()
        // Outside the lock: if the port is already invalid, CF calls the
        // callback synchronously, and the callback takes the lock.
        CFMachPortSetInvalidationCallBack(port, tapPortInvalidated)
    }

    /// Restores the previous callback. No-op if the invalidation already
    /// claimed the entry.
    static func unregister(port: CFMachPort) {
        guard let entry = take(port) else { return }
        CFMachPortSetInvalidationCallBack(port, entry.previous)
    }

    fileprivate static func take(_ port: CFMachPort) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard let i = entries.firstIndex(where: { $0.port === port }) else { return nil }
        return entries.remove(at: i)
    }

    fileprivate static let tapPortInvalidated: CFMachPortInvalidationCallBack = { port, info in
        guard let port, let entry = TapPortRegistry.take(port) else { return }
        entry.previous?(port, info)
        entry.monitor?.reportInvalidation(of: port)
    }
}
