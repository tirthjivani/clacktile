// The app side of self-updates: when to check, what the menu shows, and the
// "Install Update & Relaunch" click. All logic that touches the network or
// the disk is in ClacktileCore/Update and runs on a utility queue.
//
// Policy:
//  * automatic checks 20 s after launch, then every 24 h - one one-shot
//    timer at a time, never firing more than once a day; silent unless an
//    update is found (then the menu item changes and the icon gets a dot);
//  * "Check for Updates…" reports the result in a small alert;
//  * an update is only ever installed when the user clicks, so Clacktile
//    never relaunches by surprise while someone is typing.
//
// Memory: nothing is kept between checks. Each check builds an Updater,
// runs one curl child process and drops everything; the only state left is
// the small decoded feed while an update is waiting.

import AppKit
import ClacktileCore

@MainActor
final class UpdateController: NSObject {
    enum State: Equatable {
        case idle
        case checking(userInitiated: Bool)
        case available(UpdateFeed)
        case installing(UpdateFeed, status: String)
    }

    private(set) var state: State = .idle {
        didSet { if state != oldValue { onChange?() } }
    }
    /// Called on every state change (refreshes the status icon).
    var onChange: (() -> Void)?

    private unowned let app: AppDelegate
    private var timer: Timer?
    private let queue = DispatchQueue(label: "dev.clacktile.updater", qos: .utility)

    init(app: AppDelegate) {
        self.app = app
        super.init()
    }

    // MARK: Read by the menu

    var availableUpdate: UpdateFeed? {
        switch state {
        case .available(let f), .installing(let f, _): return f
        case .idle, .checking: return nil
        }
    }

    /// A one-line progress note while installing, else nil.
    var statusLine: String? {
        if case .installing(_, let status) = state { return status }
        return nil
    }

    var isBusy: Bool {
        switch state {
        case .checking, .installing: return true
        case .idle, .available: return false
        }
    }

    // MARK: Scheduling

    func start() {
        // A bare `swift run` binary has no version to compare and nothing to
        // replace, so it never checks on its own.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        schedule(after: UpdateConfig.firstCheckDelay)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func schedule(after interval: TimeInterval) {
        timer?.invalidate()
        let t = Timer(timeInterval: interval, target: self, selector: #selector(timerFired(_:)),
                      userInfo: nil, repeats: false)
        // Generous tolerance lets macOS coalesce the wake-up with others.
        t.tolerance = interval < 120 ? 5 : 60 * 60
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    @objc private func timerFired(_ t: Timer) {
        timer = nil
        check(userInitiated: false)
    }

    // MARK: Checking

    func check(userInitiated: Bool) {
        switch state {
        case .checking, .installing:
            return
        case .available(let feed):
            if userInitiated { offerInstall(feed) }
            return
        case .idle:
            break
        }
        state = .checking(userInitiated: userInitiated)
        let config = UpdateConfig.forRunningApp()
        queue.async { [weak self] in
            // Leftovers of an install that never completed are useless now.
            Updater.clearCache(at: config.cacheDirectory)
            let result: Result<UpdateDecision, UpdateError>
            do {
                result = .success(try Updater(config: config).check())
            } catch {
                result = .failure(error as? UpdateError ?? .network(error.localizedDescription))
            }
            DispatchQueue.main.async {
                self?.finishCheck(result, userInitiated: userInitiated, config: config)
            }
        }
    }

    private func finishCheck(_ result: Result<UpdateDecision, UpdateError>, userInitiated: Bool,
                             config: UpdateConfig) {
        // The next automatic check is a day after this one, whoever started it.
        schedule(after: UpdateConfig.checkInterval)
        switch result {
        case .success(.available(let feed)):
            state = .available(feed)
            if userInitiated { offerInstall(feed) }
        case .success(.upToDate):
            state = .idle
            if userInitiated {
                app.showAlert(title: "You’re up to date",
                              message: "Clacktile \(config.currentVersion) (\(config.currentBuild)) is the newest version.",
                              style: .informational)
            }
        case .success(.requiresNewerSystem(let feed)):
            state = .idle
            if userInitiated {
                app.showAlert(title: "Clacktile \(feed.version) needs a newer macOS",
                              message: "It requires macOS \(feed.minimumSystemVersion ?? "?") or later. You can keep using this version.",
                              style: .informational)
            }
        case .failure(let error):
            state = .idle
            if userInitiated {
                app.showAlert(title: "Couldn’t check for updates",
                              message: error.localizedDescription, style: .warning)
            }
        }
    }

    /// Beta updates were switched on or off: forget an update found on the
    /// other feed and look again on the new one.
    func channelChanged() {
        switch state {
        case .installing: return
        case .available: state = .idle
        case .idle, .checking: break
        }
        if case .idle = state { check(userInitiated: false) }
    }

    /// Shows what the update brings (its notes) and asks before installing.
    func offerInstall(_ feed: UpdateFeed) {
        var message = "You have \(UpdateConfig.forRunningApp().currentVersion). Clacktile will quit, update and reopen in a few seconds."
        if let notes = feed.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            let short = notes.count > 600 ? String(notes.prefix(599)) + "…" : notes
            message = short + "\n\n" + message
        }
        let response = app.showAlert(title: "Clacktile \(feed.version) is available", message: message,
                                     style: .informational, buttons: ["Install & Relaunch", "Later"])
        if response == .alertFirstButtonReturn {
            install()
        }
    }

    // MARK: Installing

    /// Download, verify, stage, hand over to the helper, quit.
    func install() {
        guard case .available(let feed) = state else { return }
        let target = Bundle.main.bundleURL
        if let problem = BundleInstaller.installProblem(target: target) {
            app.showAlert(title: "Can’t install the update here", message: problem, style: .warning)
            return
        }
        state = .installing(feed, status: "Downloading update…")
        let config = UpdateConfig.forRunningApp()
        queue.async { [weak self] in
            do {
                let staged = try Updater(config: config).prepare(feed) { phase in
                    DispatchQueue.main.async { self?.setPhase(phase, feed: feed) }
                }
                let plan = try BundleInstaller.prepareInstall(staged, target: target,
                                                              cacheDirectory: config.cacheDirectory)
                DispatchQueue.main.async { self?.handOver(plan, feed: feed) }
            } catch {
                let e = error as? UpdateError ?? .installFailed(error.localizedDescription)
                DispatchQueue.main.async { self?.installFailed(e, feed: feed) }
            }
        }
    }

    private func setPhase(_ phase: UpdatePhase, feed: UpdateFeed) {
        guard case .installing = state else { return }
        switch phase {
        case .downloading: state = .installing(feed, status: "Downloading update…")
        case .verifying: state = .installing(feed, status: "Verifying update…")
        case .unpacking: state = .installing(feed, status: "Preparing update…")
        }
    }

    private func handOver(_ plan: InstallPlan, feed: UpdateFeed) {
        do {
            try BundleInstaller.launchHelper(plan, waitingFor: getpid())
        } catch {
            try? FileManager.default.removeItem(at: plan.staged)
            installFailed(error as? UpdateError ?? .installFailed(error.localizedDescription), feed: feed)
            return
        }
        state = .installing(feed, status: "Relaunching…")
        NSApp.terminate(nil)
    }

    private func installFailed(_ error: UpdateError, feed: UpdateFeed) {
        state = .available(feed)
        app.showAlert(title: "Couldn’t install Clacktile \(feed.version)",
                      message: "\(error.localizedDescription)\n\nYour current version keeps working.",
                      style: .warning)
    }
}
