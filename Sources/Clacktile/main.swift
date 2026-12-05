// Clacktile entry point. A plain AppKit run loop with no storyboard, no
// SwiftUI and no Combine: the resident footprint is the AppKit baseline plus
// one sound bank.

import AppKit

// Top-level code is not main-actor isolated in the Swift 5 language mode,
// but it does run on the main thread; assumeIsolated states that (and checks
// it) so the @MainActor AppDelegate can be created here.
MainActor.assumeIsolated {
    let app = NSApplication.shared
    // NSApplication.delegate is weak; this local lives until app.run()
    // returns, which is the life of the process.
    let delegate = AppDelegate()
    app.delegate = delegate
    // Menu-bar only: no Dock icon, no main menu. Info.plist also sets
    // LSUIElement, which takes effect before this line runs (so there is no
    // Dock flash at launch); this call covers running the bare binary via
    // `swift run`.
    app.setActivationPolicy(.accessory)
    app.run()
    withExtendedLifetime(delegate) {}
}
