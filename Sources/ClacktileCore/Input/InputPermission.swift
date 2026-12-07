// Input Monitoring (TCC "ListenEvent") permission.
//
// A listen-only CGEvent tap on keyboard events needs only Input Monitoring,
// not the broader Accessibility permission an active (filtering) tap needs.
// `KeyboardMonitor.start()` checks `isGranted` itself and never triggers the
// system prompt; the app decides when to prompt by calling `request()`.

import AppKit
import CoreGraphics

public enum InputPermission {
    /// Whether this process may receive keyboard events from an event tap.
    /// Cheap, never prompts.
    public static var isGranted: Bool {
        CGPreflightListenEventAccess()
    }

    /// Asks macOS for Input Monitoring. The first call for an app shows the
    /// system prompt; later calls only add the app (unchecked) to the list in
    /// System Settings. The grant usually takes effect only for event taps
    /// created after it, so the app should retry `KeyboardMonitor.start()`
    /// once `isGranted` turns true.
    public static func request() {
        _ = CGRequestListenEventAccess()
    }

    /// Removes this app's Input Monitoring entry with `tccutil reset`.
    ///
    /// macOS ties the grant to the code signature it saw when the switch was
    /// turned on. After an update from a copy signed differently (the early
    /// ad-hoc builds), System Settings still shows Clacktile switched on, but
    /// the entry belongs to the old code and is not honoured, and the system
    /// prompt never comes back because macOS has a decision on record. Clearing
    /// the entry makes the next `request()` show the real prompt. Needs no
    /// admin rights for the app's own bundle id. Returns true on success.
    @discardableResult
    public static func resetStaleGrant(bundleID: String) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        task.arguments = ["reset", "ListenEvent", bundleID]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return false }
        task.waitUntilExit()
        return task.terminationStatus == 0
    }

    /// Opens System Settings at Privacy & Security -> Input Monitoring.
    public static func openSystemSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}
