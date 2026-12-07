// App wiring: settings -> engine, keyboard tap -> engine, sound loading,
// the Input Monitoring permission flow, updates, and the actions behind the
// menu.
//
// Threads involved:
//  * main            - everything in this class unless marked otherwise.
//  * event tap       - KeyboardMonitor's handler. Reads only `TapGate` and
//                      calls `engine.trigger` (wait-free, no allocation).
//  * loadQueue       - renders a built-in profile or decodes a pack into a
//                      transient SoundSet, then hops back to main.
//  * web bridge      - WebBridgeServer's own serial queue (loopback HTTP for
//                      the Clacktile website); it reports quiet requests on
//                      the main queue, so everything here stays on main.
//  * CoreAudio I/O   - inside AudioEngine/ClacktileDSP; never touched here.
//
// Website quiet handoff: while the Clacktile website's keyboard is on screen
// it sends a heartbeat every second asking for 2.5 s of silence, so a
// keystroke is heard once (from the page) instead of twice. Each heartbeat
// moves a monotonic deadline forward; the gate's quiet bit is set when the
// first one arrives and cleared when the deadline passes (one one-shot
// timer, re-armed only when it fires early), when the page says ms=0, or
// when sounds are switched off. The menu refreshes on those transitions
// only, never per heartbeat.

import AppKit
import ClacktileCore
import ClacktileDSP

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let settings = Settings()
    let engine = AudioEngine()

    private let gate = TapGate()
    private var monitor: KeyboardMonitor!
    private var menuController: StatusMenuController!
    private(set) var updates: UpdateController!

    // MARK: Observable state (read by StatusMenuController)

    /// What is actually loaded in the engine right now (nil until the first
    /// load finishes). Can differ from `settings.source` while a load runs.
    private(set) var activeSource: SoundSource?
    private(set) var activeName: String?
    private(set) var isLoading = false
    /// Last sound-loading failure, shown as a disabled item in the menu.
    private(set) var loadErrorMessage: String?
    /// Last audio-output failure (e.g. no output device), shown in the menu.
    private(set) var engineErrorMessage: String?
    /// True while sounds are enabled but the keyboard tap is not running
    /// (Input Monitoring not granted yet, or revoked while running).
    private(set) var needsInputPermission = false
    /// Last result of PackLibrary.scan(), in menu order.
    private(set) var packs: [PackInfo] = []
    /// True while the Clacktile website asked for silence (its own keyboard
    /// is on screen and focused). Keystrokes make no sound meanwhile.
    private(set) var isWebQuiet = false

    var isEnabled: Bool { settings.enabled }

    // MARK: Private state

    /// Serial: two quick selections never render concurrently (which would
    /// briefly double the transient memory), and results arrive in order.
    private let loadQueue = DispatchQueue(label: "dev.clacktile.sound-load", qos: .userInitiated)
    /// Bumped for every load request; a finished load whose generation is not
    /// the latest is discarded (the user picked something else meanwhile).
    private var loadGeneration: UInt64 = 0
    /// Reason of the load in flight, so a reload triggered by a device change
    /// mid-load keeps the user's intent (preview, error clearing, alert).
    private var pendingReason: LoadReason?
    private var permissionTimer: Timer?

    /// Loopback listener for the website's quiet heartbeats; exists only
    /// while sounds are enabled and the `webBridge` hidden setting is on.
    private var webBridge: WebBridgeServer?
    /// When the current website quiet window ends, in
    /// ProcessInfo.systemUptime seconds (monotonic, so a clock change cannot
    /// stretch or cut it). Meaningful only while isWebQuiet.
    private var webQuietDeadline: TimeInterval = 0
    /// One-shot timer that ends the quiet window; nil while not quiet.
    private var webQuietTimer: Timer?
    /// When `webQuietTimer` is due, in the same clock as the deadline.
    private var webQuietTimerDue: TimeInterval = 0

    private enum LoadReason {
        case launch          // initial load
        case userPick        // explicit menu choice: preview + alert on failure
        case formatChange    // device or sample rate changed
        case fallback        // default profile after a failed pack
    }

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        engine.preferredBufferFrames = settings.bufferFrames
        engine.masterVolume = settings.volume
        engine.setVoicing(settings.voicing)
        engine.onFormatChange = { [weak self] _ in
            self?.audioFormatChanged()
        }

        monitor = KeyboardMonitor(handler: Self.makeKeyHandler(gate: gate, engine: engine))
        monitor.onInvalidated = Self.makeInvalidationHandler(owner: self)

        packs = PackLibrary.scan()
        updates = UpdateController(app: self)
        menuController = StatusMenuController(app: self)
        updates.onChange = { [unowned self] in self.menuController.refreshStatusItem() }

        // Load before starting audio: the bank is ready by the time the
        // first keystroke arrives, and loading is independent of whether
        // sounds are enabled (enabling later is then instant).
        loadSource(settings.source, reason: .launch)
        applyEnabledState()

        // Coming back from System Settings (or any activation) is the moment
        // a fresh Input Monitoring grant is most likely to have happened.
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive(_:)),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        updates.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        updates?.stop()
        stopPermissionPolling()
        stopWebBridge()
        gate.set(enabled: false, playOnRepeat: false)
        monitor?.stop()
        engine.stop()
    }

    // MARK: - Tap-thread closures
    //
    // Built in nonisolated static functions on purpose: a closure literal
    // written inside this @MainActor class would inherit main-actor
    // isolation, and newer Swift runtimes may assert that such a closure
    // really runs on the main thread. These two run on the tap thread.

    /// The hot path: one call per key event, on the event-tap thread.
    /// No Settings/UserDefaults, no allocation, no ObjC messaging.
    nonisolated private static func makeKeyHandler(gate: TapGate, engine: AudioEngine) -> KeyboardMonitor.Handler {
        return { keyCode, direction, isRepeat in
            guard gate.shouldPlay(isRepeat: isRepeat) else { return }
            engine.trigger(keyCode: keyCode, direction: direction, queue: KC_QUEUE_INPUT)
        }
    }

    /// The tap can be invalidated from its own thread (e.g. permission
    /// revoked); state changes always happen on main.
    nonisolated private static func makeInvalidationHandler(owner: AppDelegate) -> () -> Void {
        return { [weak owner] in
            DispatchQueue.main.async {
                owner?.inputMonitorInvalidated()
            }
        }
    }

    // MARK: - Enabled / audio / input

    /// Brings engine, tap and gate in line with `settings.enabled`.
    ///
    /// Disabled means *off*: the audio unit is stopped (no render callbacks,
    /// zero CPU) and the event tap is removed as well, so Clacktile is not in
    /// the system's input path at all. Re-creating the tap on enable costs a
    /// few milliseconds, once, which is a better trade than a tap that sees
    /// every keystroke only to ignore it. The sound bank stays loaded so
    /// enabling is instant and memory stays flat across toggles.
    private func applyEnabledState() {
        if settings.enabled {
            startAudio()
            startInput()
            startWebBridge()
        } else {
            // Close the gate first so no trigger is queued into an engine that
            // is about to stop (it would otherwise play stale on next start).
            gate.set(enabled: false, playOnRepeat: settings.playOnRepeat)
            stopPermissionPolling()
            // Off means no listener either; this also ends any quiet window,
            // so switching back on never starts out silent.
            stopWebBridge()
            monitor.stop()
            engine.stop()
            needsInputPermission = false
        }
        updateGate()
        menuController.refreshStatusItem()
    }

    private func startAudio() {
        guard !engine.isRunning else { return }
        do {
            try engine.start()
            engineErrorMessage = nil
        } catch {
            engineErrorMessage = "Audio output unavailable: \(error.localizedDescription)"
        }
    }

    private func startInput() {
        if monitor.isRunning {
            needsInputPermission = false
            stopPermissionPolling()
            return
        }
        // Once per build: if the permission was asked for before but this
        // build does not have it, the entry in System Settings is likely
        // left over from a copy signed differently (it shows as on, but
        // macOS ignores it). Clear it so the prompt below is the real one.
        let build = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
        if !InputPermission.isGranted, settings.hasRequestedInputPermission, build > 0,
           settings.inputRepairBuild != build, let id = Bundle.main.bundleIdentifier {
            settings.inputRepairBuild = build
            if InputPermission.resetStaleGrant(bundleID: id) {
                settings.hasRequestedInputPermission = false
            }
        }
        if !InputPermission.isGranted && !settings.hasRequestedInputPermission {
            // The system prompt, once per install (persisted): asking on
            // every launch would nag. Afterwards "Grant Input Monitoring…"
            // in the menu asks again and opens System Settings.
            settings.hasRequestedInputPermission = true
            InputPermission.request()
        }
        if monitor.start() {
            needsInputPermission = false
            stopPermissionPolling()
        } else {
            needsInputPermission = true
            startPermissionPolling()
        }
    }

    /// The gate only opens when sounds are enabled *and* the audio unit is
    /// running, so a failed engine never accumulates queued triggers.
    private func updateGate() {
        gate.set(enabled: settings.enabled && engine.isRunning, playOnRepeat: settings.playOnRepeat)
    }

    /// Re-checks the keyboard tap: called when the menu opens and when the
    /// app becomes active. If sounds are on but the tap is down (permission
    /// just granted, or the tap was torn down), try to start it right away
    /// instead of waiting for the next poll.
    func recheckInput() {
        guard settings.enabled else { return }
        if monitor.isRunning {
            if needsInputPermission {
                needsInputPermission = false
                stopPermissionPolling()
                menuController.refreshStatusItem()
            }
            return
        }
        if monitor.start() {
            needsInputPermission = false
            stopPermissionPolling()
        } else {
            needsInputPermission = true
            startPermissionPolling()
        }
        menuController.refreshStatusItem()
    }

    @objc private func appDidBecomeActive(_ note: Notification) {
        recheckInput()
    }

    private func inputMonitorInvalidated() {
        monitor.stop()
        guard settings.enabled else { return }
        needsInputPermission = true
        startPermissionPolling()
        menuController.refreshStatusItem()
    }

    // MARK: Permission polling
    //
    // CGPreflightListenEventAccess() can keep answering "no" for the rest of
    // the process's life after the user grants access, while creating the
    // tap already works - so each tick simply tries to start the monitor.
    // The timer exists only while the tap is down; once running it is gone
    // and costs nothing.

    private func startPermissionPolling() {
        guard permissionTimer == nil else { return }
        let timer = Timer(timeInterval: 1.5, target: self, selector: #selector(permissionTimerFired(_:)),
                          userInfo: nil, repeats: true)
        timer.tolerance = 0.3 // let the system coalesce wake-ups
        // .common so it keeps firing while the menu is open (event tracking).
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
    }

    private func stopPermissionPolling() {
        permissionTimer?.invalidate()
        permissionTimer = nil
    }

    @objc private func permissionTimerFired(_ timer: Timer) {
        guard settings.enabled else {
            stopPermissionPolling()
            return
        }
        guard monitor.isRunning || monitor.start() else { return }
        needsInputPermission = false
        stopPermissionPolling()
        menuController.refreshStatusItem()
    }

    // MARK: - Website quiet bridge
    //
    // The server lives on its own queue and calls back on main; this section
    // only turns its requests into the gate's quiet bit. The deadline is
    // kept here (not in the server) because the gate, the menu and the
    // enabled state are all main-thread things.

    private func startWebBridge() {
        guard webBridge == nil, settings.webBridge else { return }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        let server = WebBridgeServer(version: version)
        server.onQuiet = { [weak self] ms in
            self?.webQuietRequested(milliseconds: ms)
        }
        // No onReady: if every port is taken the app simply works without
        // the handoff (the server logs why).
        webBridge = server
        server.start()
    }

    private func stopWebBridge() {
        webBridge?.stop()
        webBridge = nil
        endWebQuiet()
    }

    /// Main queue, from WebBridgeServer: ms > 0 starts or extends the quiet
    /// window to now + ms; 0 ends it.
    private func webQuietRequested(milliseconds ms: Int) {
        guard ms > 0, settings.enabled, webBridge != nil else {
            endWebQuiet()
            return
        }
        webQuietDeadline = ProcessInfo.processInfo.systemUptime + Double(ms) / 1000
        // A heartbeat that moves the deadline later leaves the timer alone:
        // when it fires it sees the new deadline and re-arms itself (no
        // timer churn per heartbeat). Only a deadline earlier than the timer
        // (a shorter request after a longer one) reschedules it now.
        if webQuietTimer == nil || webQuietDeadline < webQuietTimerDue {
            scheduleWebQuietTimer()
        }
        if !isWebQuiet {
            isWebQuiet = true
            gate.setQuiet(true)
            menuController.refreshStatusItem()
        }
    }

    private func scheduleWebQuietTimer() {
        webQuietTimer?.invalidate()
        let now = ProcessInfo.processInfo.systemUptime
        let remaining = max(0.01, webQuietDeadline - now)
        webQuietTimerDue = now + remaining
        let timer = Timer(timeInterval: remaining, target: self, selector: #selector(webQuietTimerFired(_:)),
                          userInfo: nil, repeats: false)
        timer.tolerance = 0.1
        // .common so quiet ends on time even while the menu is open.
        RunLoop.main.add(timer, forMode: .common)
        webQuietTimer = timer
    }

    @objc private func webQuietTimerFired(_ timer: Timer) {
        guard timer === webQuietTimer else { return }
        webQuietTimer = nil
        if ProcessInfo.processInfo.systemUptime < webQuietDeadline {
            scheduleWebQuietTimer()   // heartbeats moved the deadline
        } else {
            endWebQuiet()             // the page went away without saying so
        }
    }

    private func endWebQuiet() {
        webQuietTimer?.invalidate()
        webQuietTimer = nil
        webQuietDeadline = 0
        guard isWebQuiet else { return }
        isWebQuiet = false
        gate.setQuiet(false)
        menuController?.refreshStatusItem()
    }

    // MARK: - Sound loading

    private enum LoadPlan: Sendable {
        case builtIn(SwitchProfile)
        case bundled(BundledSound)
        case pack(PackInfo)
        case missingPack(String)
    }

    private struct LoadFailure: Error {
        let message: String
    }

    private func loadSource(_ source: SoundSource, reason: LoadReason) {
        loadGeneration &+= 1
        let generation = loadGeneration
        let rate = engine.sampleRate
        let plan = resolve(source)
        isLoading = true
        pendingReason = reason

        loadQueue.async { [weak self] in
            // Off the main thread: synthesis or decoding takes up to a few
            // hundred ms. Only value types cross back to main.
            let result: Result<SoundSet, LoadFailure>
            switch plan {
            case .builtIn(let profile):
                result = .success(SwitchSynth.render(profile, sampleRate: rate))
            case .bundled(let sound):
                do {
                    result = .success(try BundledSounds.load(sound, sampleRate: rate))
                } catch {
                    result = .failure(LoadFailure(message: error.localizedDescription))
                }
            case .pack(let info):
                do {
                    result = .success(try PackLibrary.load(info, sampleRate: rate))
                } catch {
                    result = .failure(LoadFailure(message: error.localizedDescription))
                }
            case .missingPack:
                result = .failure(LoadFailure(message: "The pack folder is missing or unreadable."))
            }
            DispatchQueue.main.async {
                self?.finishLoad(result, source: source, generation: generation, reason: reason)
            }
        }
    }

    /// Main thread. Maps a source to something the load queue can render
    /// without touching main-thread state.
    private func resolve(_ source: SoundSource) -> LoadPlan {
        switch source {
        case .builtIn(let id):
            if let sound = BundledSounds.sound(id: id), BundledSounds.url(for: sound) != nil {
                return .bundled(sound)
            }
            let profile = BuiltInProfiles.profile(id: id)
                ?? BuiltInProfiles.profile(id: BuiltInProfiles.defaultID)
                ?? BuiltInProfiles.all[0]
            return .builtIn(profile)
        case .pack:
            let key = source.storageKey
            if let info = packs.first(where: { $0.id == key }) {
                return .pack(info)
            }
            // Maybe added since the last scan.
            packs = PackLibrary.scan()
            if let info = packs.first(where: { $0.id == key }) {
                return .pack(info)
            }
            return .missingPack(key)
        }
    }

    private func finishLoad(_ result: Result<SoundSet, LoadFailure>, source: SoundSource,
                            generation: UInt64, reason: LoadReason) {
        // A newer request superseded this one; dropping the set here frees
        // it immediately.
        guard generation == loadGeneration else { return }

        switch result {
        case .success(let set):
            if set.sampleRate != engine.sampleRate {
                // The device rate changed while we were rendering. Render
                // again at the new rate (onFormatChange may also request it;
                // the generation counter collapses the duplicates).
                loadSource(source, reason: reason)
                return
            }
            engine.load(set)
            isLoading = false
            pendingReason = nil
            activeSource = source
            activeName = set.name
            if reason == .userPick { loadErrorMessage = nil }
            menuController.refreshStatusItem()
            if reason == .userPick { playPreview() }

        case .failure(let failure):
            isLoading = false
            pendingReason = nil
            let name = displayName(for: source)
            loadErrorMessage = "Couldn’t load “\(name)”: \(failure.message)"
            let fallback = SoundSource.builtIn(BuiltInProfiles.defaultID)
            // The menu must show what is actually playing, so the selection
            // moves to the default profile (built-ins cannot fail to render,
            // so this cannot loop).
            settings.source = fallback
            if source != fallback {
                loadSource(fallback, reason: .fallback)
            }
            menuController.refreshStatusItem()
            if reason == .userPick {
                showAlert(title: "Couldn’t load “\(name)”",
                          message: "\(failure.message)\n\nClacktile switched back to \(displayName(for: fallback)).",
                          style: .warning)
            }
        }
    }

    private func audioFormatChanged() {
        // A new device can make a previously failed start succeed.
        if settings.enabled && !engine.isRunning {
            startAudio()
            updateGate()
            menuController.refreshStatusItem()
        }
        // If a user pick is still loading, re-render it as that pick.
        let reason: LoadReason = pendingReason == .userPick ? .userPick : .formatChange
        loadSource(settings.source, reason: reason)
    }

    func displayName(for source: SoundSource) -> String {
        switch source {
        case .builtIn(let id):
            return BuiltInProfiles.profile(id: id)?.name ?? BundledSounds.sound(id: id)?.name ?? id
        case .pack:
            let key = source.storageKey
            if let info = packs.first(where: { $0.id == key }) { return info.name }
            return String(key.dropFirst("pack:".count))
        }
    }

    // MARK: - Previews (main thread, KC_QUEUE_UI)

    /// Three keystrokes (two letters and a space) so a switch is heard in
    /// context right after it loads.
    private func playPreview() {
        playKeys([0x00 /* A */, 0x02 /* D */, 0x31 /* space */], spacing: 0.13)
    }

    private func playKeys(_ keyCodes: [UInt16], spacing: TimeInterval) {
        guard engine.isRunning else { return }
        for (i, code) in keyCodes.enumerated() {
            let t = Double(i) * spacing
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                self?.previewTrigger(code, .down)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + t + 0.075) { [weak self] in
                self?.previewTrigger(code, .up)
            }
        }
    }

    private func previewTrigger(_ code: UInt16, _ direction: KeyDirection) {
        guard engine.isRunning else { return }
        engine.trigger(keyCode: code, direction: direction, queue: KC_QUEUE_UI)
    }

    // MARK: - Menu actions

    func setEnabled(_ enabled: Bool) {
        guard enabled != settings.enabled else { return }
        settings.enabled = enabled
        applyEnabledState()
    }

    /// Live, every slider movement.
    func volumeChanged(_ value: Float) {
        engine.masterVolume = value
        settings.volume = value
    }

    /// Slider released: one keystroke at the new level.
    func volumeCommitted(_ value: Float) {
        volumeChanged(value)
        playKeys([0x28 /* K */], spacing: 0)
    }

    /// A feature toggle changed: push the new voicing to the engine (it is
    /// copied under the engine's lock, so the next keystroke uses it).
    func voicingChanged() {
        engine.setVoicing(settings.voicing)
        playKeys([0x00, 0x25, 0x28], spacing: 0.09)   // A, L, K: hear the difference
    }

    func select(_ source: SoundSource) {
        settings.source = source
        if case .builtIn = source, source == activeSource, !isLoading {
            // Re-picking the active preset: nothing to load, just let the
            // user hear it. (Re-picking a pack reloads it from disk, so
            // edits to its files apply without a "Reload" command.)
            loadErrorMessage = nil
            playPreview()
            return
        }
        loadSource(source, reason: .userPick)
    }

    /// Re-scans the packs folder. Returns true if the list changed (the menu
    /// rebuilds its pack section only then).
    @discardableResult
    func rescanPacks() -> Bool {
        let scanned = PackLibrary.scan()
        guard scanned != packs else { return false }
        packs = scanned
        return true
    }

    func openPacksFolder() {
        // PackLibrary.directory creates the folder on access.
        NSWorkspace.shared.open(PackLibrary.directory)
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            let state = try LoginItem.setEnabled(on)
            if on && state == .requiresApproval {
                promptLoginItemApproval()
            }
        } catch {
            showAlert(title: "Couldn’t change Launch at Login",
                      message: error.localizedDescription, style: .warning)
        }
    }

    func promptLoginItemApproval() {
        let response = showAlert(
            title: "Allow Clacktile to open at login",
            message: "macOS needs your approval. Turn Clacktile on in System Settings > General > Login Items.",
            style: .informational,
            buttons: ["Open Login Items", "Later"])
        if response == .alertFirstButtonReturn {
            LoginItem.openSystemSettings()
        }
    }

    /// The user asked: show the system prompt again (it only appears if
    /// macOS has not recorded a decision; otherwise it just lists Clacktile
    /// in System Settings) and open the Input Monitoring pane.
    func grantInputMonitoring() {
        settings.hasRequestedInputPermission = true
        InputPermission.request()
        InputPermission.openSystemSettings()
        startPermissionPolling()
    }

    /// Relaunches the app bundle. Some macOS versions only honour a fresh
    /// Input Monitoring grant in a new process.
    func relaunch() {
        let bundleURL = Bundle.main.bundleURL
        let task = Process()
        if bundleURL.pathExtension == "app" {
            // Wait for this process to exit before opening the new instance,
            // so two copies never run (and tap the keyboard) at once. The
            // shell outlives us; pid and path go in as arguments, not
            // interpolated into the script.
            task.executableURL = URL(fileURLWithPath: "/bin/sh")
            task.arguments = [
                "-c",
                "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.1; done; exec /usr/bin/open -n \"$2\"",
                "clacktile-relaunch",
                String(ProcessInfo.processInfo.processIdentifier),
                bundleURL.path,
            ]
        } else if let executable = Bundle.main.executableURL {
            // Bare binary (swift run): start a new copy directly.
            task.executableURL = executable
        } else {
            return
        }
        do {
            try task.run()
        } catch {
            showAlert(title: "Couldn’t relaunch Clacktile",
                      message: "\(error.localizedDescription)\n\nQuit and open Clacktile again manually.",
                      style: .warning)
            return
        }
        NSApp.terminate(nil)
    }

    func showAbout() {
        activateApp()
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: NSAttributedString(
                string: "Mechanical keyboard sounds, played the instant you type.\n\n"
                    + "Typewriter: \u{201C}WWS Typewriter\u{201D} (Erika 5, 1940) by Work With Sounds / "
                    + "Konrad Gutkowski, CC BY 4.0, via Wikimedia Commons; bell: \u{201C}typewriter ding\u{201D} "
                    + "by _stubb, CC0.",
                attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                             .foregroundColor: NSColor.secondaryLabelColor]),
        ])
    }

    // MARK: - Alerts

    /// An accessory app is never frontmost by itself, so activate first or
    /// the alert opens behind the user's current window.
    @discardableResult
    func showAlert(title: String, message: String, style: NSAlert.Style,
                   buttons: [String] = ["OK"]) -> NSApplication.ModalResponse {
        activateApp()
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        for b in buttons { alert.addButton(withTitle: b) }
        return alert.runModal()
    }

    private func activateApp() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}
