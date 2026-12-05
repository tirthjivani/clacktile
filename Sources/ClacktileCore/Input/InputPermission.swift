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

    /// Opens System Settings at Privacy & Security -> Input Monitoring.
    public static func openSystemSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}
