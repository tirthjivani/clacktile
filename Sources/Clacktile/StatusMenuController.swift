// The menu-bar item and its menu.
//
// Few options on purpose:
//
//   Clacktile   On · Creamy
//   Grant Input Monitoring… / Relaunch Clacktile     (only while needed)
//   ✓ Sounds On                               ⌘E
//   🔈 ───────●──── 🔊
//   Bluetooth output adds ~150 ms delay             (only on Bluetooth)
//   ──────────
//   ✓ Creamy / Thocky / … (the built-in presets)
//   Custom Sounds ▸   (user packs, Open Sounds Folder…, one help line)
//   ──────────
//   Launch at Login
//   Check for Updates…   →   Install Update 1.0.1 & Relaunch (bold)
//   Downloading update…                             (only while installing)
//   ──────────
//   About Clacktile
//   Quit Clacktile                             ⌘Q
//
// The NSMenu is built exactly once. Opening it only flips titles, states and
// visibility in menuNeedsUpdate(_:); the one part that is ever rebuilt is the
// custom-pack list, and only when PackLibrary.scan() returns something
// different (scanned when the Custom Sounds submenu opens). That keeps menu
// opens cheap and avoids churning NSMenuItem objects, in line with the
// flat-footprint requirement.

import AppKit
import ClacktileCore

@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    private unowned let app: AppDelegate
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let customMenu = NSMenu(title: "Custom Sounds")

    // Items updated on every open.
    private var headerItem: NSMenuItem!
    private var grantPermissionItem: NSMenuItem!
    private var relaunchItem: NSMenuItem!
    private var loadErrorItem: NSMenuItem!
    private var engineErrorItem: NSMenuItem!
    private var enabledItem: NSMenuItem!
    private var volumeView: VolumeSliderView!
    private var bluetoothItem: NSMenuItem!
    private var presetItems: [NSMenuItem] = []
    private var customItem: NSMenuItem!
    private var packItems: [NSMenuItem] = []
    /// Separator between the pack list and "Open Sounds Folder…"; hidden
    /// while there are no packs.
    private var packSeparator: NSMenuItem!
    private var loginItem: NSMenuItem!
    private var updateItem: NSMenuItem!
    private var updateStatusItem: NSMenuItem!

    /// Packs currently represented in the submenu (to detect scan changes).
    private var menuPacks: [PackInfo]?

    init(app: AppDelegate) {
        self.app = app
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        statusItem.behavior = .terminationOnRemoval
        statusItem.button?.toolTip = "Clacktile"
        menu.delegate = self
        customMenu.delegate = self
        // States and enabled flags are managed explicitly; autoenabling would
        // run validation for every item on every open.
        menu.autoenablesItems = false
        customMenu.autoenablesItems = false
        buildMenu()
        statusItem.menu = menu
        refreshStatusItem()
    }

    /// Updates the menu-bar icon (and the update items, which can change
    /// while the menu is open). Called by the app on every state change.
    func refreshStatusItem() {
        guard let button = statusItem.button else { return }
        let hasUpdate = app.updates?.availableUpdate != nil
        let icon: StatusIcon
        if !app.isEnabled {
            icon = hasUpdate ? .disabledWithUpdate : .disabled
        } else if app.needsInputPermission || app.engineErrorMessage != nil {
            icon = .attention
        } else {
            icon = hasUpdate ? .normalWithUpdate : .normal
        }
        button.image = icon.image
        button.appearsDisabled = !app.isEnabled
        var tip = "Clacktile — " + stateText
        if let update = app.updates?.availableUpdate { tip += "\nUpdate \(update.version) available" }
        button.toolTip = tip
        if updateItem != nil { refreshUpdateItems() }
    }

    // MARK: - Building (once)

    private func buildMenu() {
        headerItem = infoItem("Clacktile")
        menu.addItem(headerItem)

        // Only while the keyboard tap is down.
        grantPermissionItem = actionItem("Grant Input Monitoring…", #selector(grantPermission))
        grantPermissionItem.image = symbol("exclamationmark.triangle")
        grantPermissionItem.toolTip = "Opens System Settings > Privacy & Security > Input Monitoring. Turn Clacktile on there."
        menu.addItem(grantPermissionItem)
        relaunchItem = actionItem("Relaunch Clacktile", #selector(relaunch))
        relaunchItem.toolTip = "If sounds don’t start within a few seconds of granting access, a relaunch makes macOS apply it."
        menu.addItem(relaunchItem)

        // Only when something failed.
        loadErrorItem = infoItem("")
        loadErrorItem.image = symbol("exclamationmark.triangle")
        menu.addItem(loadErrorItem)
        engineErrorItem = infoItem("")
        engineErrorItem.image = symbol("speaker.slash")
        menu.addItem(engineErrorItem)

        enabledItem = actionItem("Sounds On", #selector(toggleEnabled), key: "e")
        menu.addItem(enabledItem)

        volumeView = VolumeSliderView()
        volumeView.onChange = { [unowned self] v in self.app.volumeChanged(v) }
        volumeView.onCommit = { [unowned self] v in self.app.volumeCommitted(v) }
        let volumeItem = NSMenuItem()
        volumeItem.view = volumeView
        menu.addItem(volumeItem)

        bluetoothItem = infoItem("Bluetooth output adds ~150 ms delay")
        bluetoothItem.image = symbol("exclamationmark.triangle")
        bluetoothItem.toolTip = "Bluetooth audio has a delay no app can remove. Built-in speakers or wired headphones feel instant."
        menu.addItem(bluetoothItem)

        menu.addItem(.separator())
        for profile in BuiltInProfiles.all {
            let item = actionItem(profile.name, #selector(selectSource(_:)))
            item.toolTip = profile.blurb
            item.representedObject = SoundSource.builtIn(profile.id).storageKey
            presetItems.append(item)
            menu.addItem(item)
        }
        // Presets made from real recordings, shipped in the bundle.
        for sound in BundledSounds.available {
            let item = actionItem(sound.name, #selector(selectSource(_:)))
            item.toolTip = sound.blurb
            item.representedObject = SoundSource.builtIn(sound.id).storageKey
            presetItems.append(item)
            menu.addItem(item)
        }

        packSeparator = .separator()
        customMenu.addItem(packSeparator)
        customMenu.addItem(actionItem("Open Sounds Folder…", #selector(openPacksFolder)))
        let help = infoItem("Drop Mechvibes or WAV packs here")
        help.toolTip = "Each pack is one folder. Mechvibes packs work as they are; see docs/SOUND_PACKS.md for the WAV layout."
        customMenu.addItem(help)
        rebuildPackItems(app.packs)
        customItem = NSMenuItem(title: "Custom Sounds", action: nil, keyEquivalent: "")
        customItem.submenu = customMenu
        menu.addItem(customItem)

        menu.addItem(.separator())
        loginItem = actionItem("Launch at Login", #selector(toggleLaunchAtLogin))
        menu.addItem(loginItem)
        updateItem = actionItem("Check for Updates…", #selector(updateClicked))
        menu.addItem(updateItem)
        updateStatusItem = infoItem("")
        menu.addItem(updateStatusItem)

        menu.addItem(.separator())
        menu.addItem(actionItem("About Clacktile", #selector(showAbout)))
        menu.addItem(actionItem("Quit Clacktile", #selector(quit), key: "q"))
    }

    /// Replaces the pack radio items in the submenu. Only runs when the
    /// scanned list differs from what the submenu shows.
    private func rebuildPackItems(_ packs: [PackInfo]) {
        guard packs != menuPacks else { return }
        for item in packItems { customMenu.removeItem(item) }
        packItems.removeAll(keepingCapacity: true)
        for (i, pack) in packs.enumerated() {
            let item = actionItem(pack.name, #selector(selectSource(_:)))
            item.toolTip = (pack.url.path as NSString).abbreviatingWithTildeInPath
            item.representedObject = SoundSource.pack(pack.id).storageKey
            packItems.append(item)
            customMenu.insertItem(item, at: i)
        }
        packSeparator.isHidden = packs.isEmpty
        menuPacks = packs
    }

    // MARK: - Refreshing (every open)

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === customMenu {
            app.rescanPacks()
            rebuildPackItems(app.packs)
            markSelection(packItems)
            return
        }
        guard menu === self.menu else { return }

        // Picks up a permission granted while the menu was closed, before
        // the header is drawn.
        app.recheckInput()

        headerItem.attributedTitle = headerTitle()

        let needsPermission = app.needsInputPermission
        grantPermissionItem.isHidden = !needsPermission
        relaunchItem.isHidden = !needsPermission

        setInfo(loadErrorItem, app.loadErrorMessage)
        setInfo(engineErrorItem, app.engineErrorMessage)

        enabledItem.state = app.isEnabled ? .on : .off
        volumeView.value = app.settings.volume
        bluetoothItem.isHidden = !app.engine.latencyReport().isBluetooth

        markSelection(presetItems)
        if case .pack = app.settings.source {
            customItem.state = .on
        } else {
            customItem.state = .off
        }
        refreshLoginItem()
        refreshUpdateItems()
    }

    private func markSelection(_ items: [NSMenuItem]) {
        let selected = app.settings.source.storageKey
        for item in items {
            item.state = (item.representedObject as? String) == selected ? .on : .off
        }
    }

    private var stateText: String {
        guard app.isEnabled else { return "Off" }
        if app.needsInputPermission { return "Needs Input Monitoring" }
        if app.engineErrorMessage != nil { return "No audio output" }
        let selectedName = app.displayName(for: app.settings.source)
        if app.isLoading { return "On · Loading \(selectedName)…" }
        return "On · " + (app.activeName ?? selectedName)
    }

    private func headerTitle() -> NSAttributedString {
        let title = NSMutableAttributedString(
            string: "Clacktile",
            attributes: [.font: NSFont.menuFont(ofSize: 0).bold(),
                         .foregroundColor: NSColor.labelColor])
        title.append(NSAttributedString(
            string: "   " + stateText,
            attributes: [.font: NSFont.menuFont(ofSize: 0),
                         .foregroundColor: NSColor.secondaryLabelColor]))
        return title
    }

    private func refreshUpdateItems() {
        guard let updates = app.updates else { return }
        switch updates.state {
        case .idle:
            setTitle(updateItem, "Check for Updates…", bold: false)
            updateItem.isEnabled = true
        case .checking:
            setTitle(updateItem, "Checking for Updates…", bold: false)
            updateItem.isEnabled = false
        case .available(let feed):
            setTitle(updateItem, "Install Update \(feed.version) & Relaunch", bold: true)
            updateItem.isEnabled = true
        case .installing(let feed, _):
            setTitle(updateItem, "Install Update \(feed.version) & Relaunch", bold: true)
            updateItem.isEnabled = false
        }
        updateItem.toolTip = updates.availableUpdate?.notes
        setInfo(updateStatusItem, updates.statusLine)
    }

    private func refreshLoginItem() {
        guard LoginItem.isBundled else {
            loginItem.state = .off
            loginItem.isEnabled = false
            loginItem.title = "Launch at Login"
            loginItem.toolTip = "Available when running Clacktile.app (see scripts/build-app.sh)."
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
            loginItem.toolTip = "Allow Clacktile in System Settings > General > Login Items."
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

    @objc private func toggleLaunchAtLogin() {
        switch LoginItem.state {
        case .enabled: app.setLaunchAtLogin(false)
        case .requiresApproval: app.promptLoginItemApproval()
        case .disabled, .unavailable: app.setLaunchAtLogin(true)
        }
    }

    @objc private func updateClicked() {
        guard let updates = app.updates else { return }
        if case .available = updates.state {
            updates.install()
        } else {
            updates.check(userInitiated: true)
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

    private func setTitle(_ item: NSMenuItem, _ title: String, bold: Bool) {
        if bold {
            item.attributedTitle = NSAttributedString(string: title,
                                                      attributes: [.font: NSFont.menuFont(ofSize: 0).bold()])
        } else {
            item.attributedTitle = nil
            item.title = title
        }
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

    private func symbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }
}

private extension NSFont {
    func bold() -> NSFont {
        NSFontManager.shared.convert(self, toHaveTrait: .boldFontMask)
    }
}
