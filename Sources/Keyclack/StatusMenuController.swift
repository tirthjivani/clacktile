// The menu-bar item and its menu.
//
// The NSMenu is built exactly once. Opening it only flips titles, states
// and visibility in menuNeedsUpdate(_:); the one part that is ever rebuilt
// is the custom-pack list, and only when PackLibrary.scan() returns
// something different. That keeps menu opens cheap and avoids churning
// NSMenuItem objects, in line with the flat-footprint requirement.

import AppKit
import KeyclackCore

@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    private unowned let app: AppDelegate
    private let statusItem: NSStatusItem
    private let menu = NSMenu()

    // Items updated on every open.
    private var headerItem: NSMenuItem!
    private var permissionInfoItem: NSMenuItem!
    private var grantPermissionItem: NSMenuItem!
    private var relaunchItem: NSMenuItem!
    private var permissionSeparator: NSMenuItem!
    private var loadErrorItem: NSMenuItem!
    private var engineErrorItem: NSMenuItem!
    private var errorSeparator: NSMenuItem!
    private var enabledItem: NSMenuItem!
    private var volumeView: VolumeSliderView!
    private var builtInItems: [NSMenuItem] = []
    private var packItems: [NSMenuItem] = []
    /// Pack items are inserted directly above this item.
    private var openPacksFolderItem: NSMenuItem!
    private var stereoWidthItems: [NSMenuItem] = []
    private var pitchVariationItems: [NSMenuItem] = []
    private var volumeVariationItems: [NSMenuItem] = []
    private var keyUpItem: NSMenuItem!
    private var repeatItem: NSMenuItem!
    private var bufferItems: [NSMenuItem] = []
    private var latencyInfoItem: NSMenuItem!
    private var bluetoothInfoItem: NSMenuItem!
    private var loginItem: NSMenuItem!

    /// Packs currently represented in the menu (to detect scan changes).
    private var menuPacks: [PackInfo]?

    private static let stereoWidthPresets: [(String, Float)] =
        [("Off", 0), ("Narrow", 0.35), ("Wide", 0.65), ("Full", 1.0)]
    private static let variationPresets: [(String, Float)] =
        [("Off", 0), ("Subtle", 0.3), ("Natural", 0.6), ("Loose", 1.0)]
    private static let bufferPresets: [(String, UInt32)] =
        [("64 frames (lowest latency)", 64), ("128 frames", 128),
         ("256 frames", 256), ("512 frames (power saving)", 512)]

    init(app: AppDelegate) {
        self.app = app
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        statusItem.behavior = .terminationOnRemoval
        statusItem.button?.toolTip = "Keyclack"
        menu.delegate = self
        // States and enabled flags are managed explicitly; autoenabling would
        // run validation for every item on every open.
        menu.autoenablesItems = false
        buildMenu()
        statusItem.menu = menu
        refreshStatusItem()
    }

    /// Updates the menu-bar icon. Called by the app on every state change
    /// (the menu itself is refreshed lazily when it opens).
    func refreshStatusItem() {
        guard let button = statusItem.button else { return }
        let icon: StatusIcon
        if !app.isEnabled {
            icon = .disabled
        } else if app.needsInputPermission || app.engineErrorMessage != nil {
            icon = .attention
        } else {
            icon = .normal
        }
        button.image = icon.image
        button.appearsDisabled = !app.isEnabled
        button.toolTip = "Keyclack — " + stateText
    }

    // MARK: - Building (once)

    private func buildMenu() {
        headerItem = NSMenuItem(title: "Keyclack", action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        // Permission block (visible only while the keyboard tap is down).
        permissionInfoItem = infoItem("Keyclack can’t hear your keyboard yet.")
        permissionInfoItem.image = symbol("exclamationmark.triangle")
        menu.addItem(permissionInfoItem)
        grantPermissionItem = actionItem("Grant Input Monitoring…", #selector(grantPermission))
        grantPermissionItem.toolTip = "Opens System Settings > Privacy & Security > Input Monitoring. Turn Keyclack on there."
        menu.addItem(grantPermissionItem)
        relaunchItem = actionItem("Relaunch Keyclack", #selector(relaunch))
        relaunchItem.toolTip = "If sounds don’t start within a few seconds of granting access, a relaunch makes macOS apply it."
        menu.addItem(relaunchItem)
        permissionSeparator = .separator()
        menu.addItem(permissionSeparator)

        // Error block (visible only when there is something to report).
        loadErrorItem = infoItem("")
        loadErrorItem.image = symbol("exclamationmark.triangle")
        menu.addItem(loadErrorItem)
        engineErrorItem = infoItem("")
        engineErrorItem.image = symbol("speaker.slash")
        menu.addItem(engineErrorItem)
        errorSeparator = .separator()
        menu.addItem(errorSeparator)

        enabledItem = actionItem("Enable Sounds", #selector(toggleEnabled), key: "e")
        menu.addItem(enabledItem)

        volumeView = VolumeSliderView()
        volumeView.onChange = { [unowned self] v in self.app.volumeChanged(v) }
        volumeView.onCommit = { [unowned self] v in self.app.volumeCommitted(v) }
        let volumeItem = NSMenuItem()
        volumeItem.view = volumeView
        menu.addItem(volumeItem)

        menu.addItem(.separator())
        menu.addItem(sectionHeader("Switches"))
        for profile in BuiltInProfiles.all {
            let item = actionItem(profile.name, #selector(selectSource(_:)))
            item.attributedTitle = titleWithDetail(profile.name, detail: profile.kind)
            item.toolTip = profile.blurb
            item.representedObject = SoundSource.builtIn(profile.id).storageKey
            builtInItems.append(item)
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(sectionHeader("Custom Packs"))
        openPacksFolderItem = actionItem("Open Packs Folder…", #selector(openPacksFolder))
        menu.addItem(openPacksFolderItem)
        menu.addItem(actionItem("Reload Packs", #selector(reloadPacks)))
        menu.addItem(actionItem("How to Add Packs…", #selector(showPackHelp)))
        rebuildPackItems(app.packs)

        menu.addItem(.separator())
        menu.addItem(buildSoundMenuItem())
        menu.addItem(buildLatencyMenuItem())
        loginItem = actionItem("Launch at Login", #selector(toggleLaunchAtLogin))
        menu.addItem(loginItem)

        menu.addItem(.separator())
        menu.addItem(actionItem("About Keyclack", #selector(showAbout)))
        menu.addItem(actionItem("Quit Keyclack", #selector(quit), key: "q"))
    }

    private func buildSoundMenuItem() -> NSMenuItem {
        let sub = NSMenu(title: "Sound")
        sub.autoenablesItems = false

        sub.addItem(sectionHeader("Stereo Width"))
        stereoWidthItems = Self.stereoWidthPresets.map { presetItem($0.0, $0.1, #selector(setStereoWidth(_:))) }
        stereoWidthItems.forEach(sub.addItem)

        sub.addItem(.separator())
        sub.addItem(sectionHeader("Pitch Variation"))
        pitchVariationItems = Self.variationPresets.map { presetItem($0.0, $0.1, #selector(setPitchVariation(_:))) }
        pitchVariationItems.forEach(sub.addItem)

        sub.addItem(.separator())
        sub.addItem(sectionHeader("Volume Variation"))
        volumeVariationItems = Self.variationPresets.map { presetItem($0.0, $0.1, #selector(setVolumeVariation(_:))) }
        volumeVariationItems.forEach(sub.addItem)

        sub.addItem(.separator())
        keyUpItem = actionItem("Key-Up Sounds", #selector(toggleKeyUp))
        keyUpItem.toolTip = "Play the softer release sound when a key comes back up."
        sub.addItem(keyUpItem)
        repeatItem = actionItem("Play on Key Repeat", #selector(toggleRepeat))
        repeatItem.toolTip = "Click for every auto-repeat while a key is held down."
        sub.addItem(repeatItem)

        let item = NSMenuItem(title: "Sound", action: nil, keyEquivalent: "")
        item.submenu = sub
        return item
    }

    private func buildLatencyMenuItem() -> NSMenuItem {
        let sub = NSMenu(title: "Latency")
        sub.autoenablesItems = false
        sub.addItem(sectionHeader("Audio Buffer"))
        bufferItems = Self.bufferPresets.map { title, frames in
            let item = actionItem(title, #selector(setBufferFrames(_:)))
            item.tag = Int(frames)
            return item
        }
        bufferItems.forEach(sub.addItem)
        sub.addItem(.separator())
        latencyInfoItem = infoItem("")
        sub.addItem(latencyInfoItem)
        bluetoothInfoItem = infoItem("Bluetooth adds ~150 ms — use wired/built-in output for instant feel")
        bluetoothInfoItem.image = symbol("exclamationmark.triangle")
        sub.addItem(bluetoothInfoItem)

        let item = NSMenuItem(title: "Latency", action: nil, keyEquivalent: "")
        item.submenu = sub
        return item
    }

    /// Replaces the pack radio items. Only runs when the scanned list differs
    /// from what the menu shows.
    private func rebuildPackItems(_ packs: [PackInfo]) {
        guard packs != menuPacks else { return }
        for item in packItems { menu.removeItem(item) }
        packItems.removeAll(keepingCapacity: true)

        if packs.isEmpty {
            packItems.append(infoItem("No packs installed"))
        } else {
            for pack in packs {
                let item = actionItem(pack.name, #selector(selectSource(_:)))
                let format = pack.format == .mechvibes ? "Mechvibes" : "Keyclack"
                item.attributedTitle = titleWithDetail(pack.name, detail: format)
                item.toolTip = (pack.url.path as NSString).abbreviatingWithTildeInPath
                item.representedObject = SoundSource.pack(pack.id).storageKey
                packItems.append(item)
            }
        }
        var index = menu.index(of: openPacksFolderItem)
        for item in packItems {
            menu.insertItem(item, at: index)
            index += 1
        }
        menuPacks = packs
    }

    // MARK: - Refreshing (every open)

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }

        headerItem.attributedTitle = headerTitle()

        let needsPermission = app.needsInputPermission
        permissionInfoItem.isHidden = !needsPermission
        grantPermissionItem.isHidden = !needsPermission
        relaunchItem.isHidden = !needsPermission
        permissionSeparator.isHidden = !needsPermission

        setInfo(loadErrorItem, app.loadErrorMessage)
        setInfo(engineErrorItem, app.engineErrorMessage)
        errorSeparator.isHidden = loadErrorItem.isHidden && engineErrorItem.isHidden

        enabledItem.state = app.isEnabled ? .on : .off
        volumeView.value = app.settings.volume

        // Packs first: a rescan may insert/remove items.
        app.rescanPacks()
        rebuildPackItems(app.packs)

        let selected = app.settings.source.storageKey
        for item in builtInItems + packItems where item.representedObject != nil {
            item.state = (item.representedObject as? String) == selected ? .on : .off
        }

        let voicing = app.settings.voicing
        markNearest(stereoWidthItems, voicing.stereoWidth, presets: Self.stereoWidthPresets)
        markNearest(pitchVariationItems, voicing.pitchVariation, presets: Self.variationPresets)
        markNearest(volumeVariationItems, voicing.volumeVariation, presets: Self.variationPresets)
        keyUpItem.state = voicing.keyUpSounds ? .on : .off
        repeatItem.state = app.settings.playOnRepeat ? .on : .off

        let frames = app.settings.bufferFrames
        for item in bufferItems { item.state = UInt32(item.tag) == frames ? .on : .off }
        refreshLatencyInfo()
        refreshLoginItem()
    }

    private var stateText: String {
        guard app.isEnabled else { return "Off" }
        if app.needsInputPermission { return "Waiting for Input Monitoring" }
        if app.engineErrorMessage != nil { return "No audio output" }
        let selectedName = app.displayName(for: app.settings.source)
        if app.isLoading { return "On — Loading \(selectedName)…" }
        return "On — " + (app.activeName ?? selectedName)
    }

    private func headerTitle() -> NSAttributedString {
        let title = NSMutableAttributedString(
            string: "Keyclack",
            attributes: [.font: NSFont.menuFont(ofSize: 0).bold(),
                         .foregroundColor: NSColor.labelColor])
        title.append(NSAttributedString(
            string: "   " + stateText,
            attributes: [.font: NSFont.menuFont(ofSize: 0),
                         .foregroundColor: NSColor.secondaryLabelColor]))
        return title
    }

    private func refreshLatencyInfo() {
        let report = app.engine.latencyReport()
        let rate = report.sampleRate / 1000
        let khz = rate == rate.rounded() ? String(format: "%.0f", rate) : String(format: "%.1f", rate)
        var text = "Output: \(report.deviceName) · \(khz) kHz · ≈ \(String(format: "%.1f", report.totalMilliseconds)) ms"
        if !app.engine.isRunning { text += " (audio off)" }
        latencyInfoItem.title = text
        latencyInfoItem.toolTip = """
            Buffer \(report.bufferFrames) + device \(report.deviceLatencyFrames) + safety \
            \(report.safetyOffsetFrames) + stream \(report.streamLatencyFrames) frames
            """
        bluetoothInfoItem.isHidden = !report.isBluetooth
    }

    private func refreshLoginItem() {
        guard LoginItem.isBundled else {
            loginItem.state = .off
            loginItem.isEnabled = false
            loginItem.title = "Launch at Login"
            loginItem.toolTip = "Available when running Keyclack.app (see scripts/build-app.sh)."
            return
        }
        loginItem.isEnabled = true
        switch LoginItem.state {
        case .enabled:
            loginItem.state = .on
            loginItem.title = "Launch at Login"
            loginItem.toolTip = nil
        case .requiresApproval:
            loginItem.state = .mixed
            loginItem.title = "Launch at Login (Needs Approval…)"
            loginItem.toolTip = "Allow Keyclack in System Settings > General > Login Items."
        case .disabled, .unavailable:
            loginItem.state = .off
            loginItem.title = "Launch at Login"
            loginItem.toolTip = nil
        }
    }

    // MARK: - Actions

    @objc private func toggleEnabled() {
        app.setEnabled(!app.isEnabled)
    }

    @objc private func selectSource(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let source = SoundSource(storageKey: key) else { return }
        app.select(source)
    }

    @objc private func openPacksFolder() { app.openPacksFolder() }
    @objc private func reloadPacks() { app.reloadPacks() }
    @objc private func showPackHelp() { app.showPackHelp() }

    @objc private func setStereoWidth(_ sender: NSMenuItem) {
        guard let v = (sender.representedObject as? NSNumber)?.floatValue else { return }
        app.updateVoicing { $0.stereoWidth = v }
    }

    @objc private func setPitchVariation(_ sender: NSMenuItem) {
        guard let v = (sender.representedObject as? NSNumber)?.floatValue else { return }
        app.updateVoicing { $0.pitchVariation = v }
    }

    @objc private func setVolumeVariation(_ sender: NSMenuItem) {
        guard let v = (sender.representedObject as? NSNumber)?.floatValue else { return }
        app.updateVoicing { $0.volumeVariation = v }
    }

    @objc private func toggleKeyUp() {
        app.updateVoicing { $0.keyUpSounds.toggle() }
    }

    @objc private func toggleRepeat() {
        app.setPlayOnRepeat(!app.settings.playOnRepeat)
    }

    @objc private func setBufferFrames(_ sender: NSMenuItem) {
        app.setBufferFrames(UInt32(sender.tag))
    }

    @objc private func toggleLaunchAtLogin() {
        switch LoginItem.state {
        case .enabled: app.setLaunchAtLogin(false)
        case .requiresApproval: app.promptLoginItemApproval()
        case .disabled, .unavailable: app.setLaunchAtLogin(true)
        }
    }

    @objc private func grantPermission() { app.grantInputMonitoring() }
    @objc private func relaunch() { app.relaunch() }
    @objc private func showAbout() { app.showAbout() }
    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - Item helpers

    private func actionItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func infoItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func presetItem(_ title: String, _ value: Float, _ action: Selector) -> NSMenuItem {
        let item = actionItem(title, action)
        item.representedObject = NSNumber(value: value)
        return item
    }

    private func sectionHeader(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) {
            return NSMenuItem.sectionHeader(title: title)
        }
        let item = infoItem(title)
        item.attributedTitle = NSAttributedString(
            string: title,
            attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.smallSystemFontSize),
                         .foregroundColor: NSColor.secondaryLabelColor])
        return item
    }

    private func titleWithDetail(_ title: String, detail: String) -> NSAttributedString {
        let s = NSMutableAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        s.append(NSAttributedString(
            string: "  " + detail,
            attributes: [.font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                         .foregroundColor: NSColor.secondaryLabelColor]))
        return s
    }

    /// Shows `message` in a disabled item, or hides the item when nil. Long
    /// messages are shortened in the title and kept whole in the tooltip.
    private func setInfo(_ item: NSMenuItem, _ message: String?) {
        guard let message, !message.isEmpty else {
            item.isHidden = true
            return
        }
        item.isHidden = false
        let limit = 72
        item.title = message.count > limit ? String(message.prefix(limit - 1)) + "…" : message
        item.toolTip = message
    }

    /// Radio-marks the preset closest to `value`, so a hand-edited or legacy
    /// value still shows a sensible selection.
    private func markNearest<T>(_ items: [NSMenuItem], _ value: Float, presets: [(T, Float)]) {
        var best = 0
        for (i, preset) in presets.enumerated() where abs(preset.1 - value) < abs(presets[best].1 - value) {
            best = i
        }
        for (i, item) in items.enumerated() { item.state = i == best ? .on : .off }
    }

    private func symbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }
}

private extension NSFont {
    func bold() -> NSFont {
        NSFontManager.shared.convert(self, toHaveTrait: .boldFontMask)
    }
}
