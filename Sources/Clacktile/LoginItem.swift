// "Launch at Login" through SMAppService (macOS 13+), the modern replacement
// for login-item helper bundles. Registration is owned by the system: the
// user can also flip it in System Settings > General > Login Items, so the
// state is always read back from SMAppService rather than cached.

import Foundation
import ServiceManagement

enum LoginItem {
    enum State: Equatable {
        case enabled
        case disabled
        /// Registered, but the user must allow it in Login Items settings.
        case requiresApproval
        /// The system cannot find the app bundle (e.g. running the bare
        /// binary via `swift run`, or from a translocated/quarantined path).
        case unavailable
    }

    static var state: State {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .unavailable
        case .notRegistered: return .disabled
        @unknown default: return .disabled
        }
    }

    /// Whether this process is running from an .app bundle at all. Without
    /// one, SMAppService has nothing to register.
    static var isBundled: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    /// Register or unregister. Throws with a user-presentable message.
    /// Returns the state after the change, which can be `.requiresApproval`.
    @discardableResult
    static func setEnabled(_ enabled: Bool) throws -> State {
        guard isBundled else { throw LoginItemError.notBundled }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Common causes: ad-hoc signed app outside /Applications, or a
            // copy the system has translocated. The NSError text from
            // ServiceManagement is terse, so add the actionable part.
            throw LoginItemError.failed(underlying: error.localizedDescription)
        }
        return state
    }

    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

enum LoginItemError: LocalizedError {
    case notBundled
    case failed(underlying: String)

    var errorDescription: String? {
        switch self {
        case .notBundled:
            return "Launch at Login needs the Clacktile app bundle. Build it with scripts/build-app.sh and run Clacktile.app."
        case .failed(let underlying):
            return "macOS refused to change the login item (\(underlying)). Move Clacktile.app to /Applications and try again, or add it manually in System Settings > General > Login Items."
        }
    }
}
