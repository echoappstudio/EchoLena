import AppKit
import Foundation

@MainActor
protocol EchoLenaViewControllerDelegate: AnyObject {
    func echoLenaViewController(_ controller: EchoLenaViewController, copy entry: ClipboardEntry)
    func echoLenaViewController(_ controller: EchoLenaViewController, togglePin entry: ClipboardEntry)
    func echoLenaViewController(_ controller: EchoLenaViewController, delete entry: ClipboardEntry)
    func echoLenaViewControllerClearRecent(_ controller: EchoLenaViewController)
    func echoLenaViewController(_ controller: EchoLenaViewController, setRecordingPaused paused: Bool)
    func echoLenaViewController(_ controller: EchoLenaViewController, setRecentLimit limit: Int)
    func echoLenaViewControllerQuit(_ controller: EchoLenaViewController)
    func echoLenaViewControllerCheckForUpdates(_ controller: EchoLenaViewController)
    func echoLenaViewController(_ controller: EchoLenaViewController, setSkin skin: ShelfSkin)
    func echoLenaViewController(_ controller: EchoLenaViewController, setAppearance appearance: ShelfAppearance)
    func echoLenaViewController(_ controller: EchoLenaViewController, setShowSourceIcons show: Bool)
    func echoLenaViewController(_ controller: EchoLenaViewController, setAppIconFollowsSkin follows: Bool)
}

/// Puts the skin's icon on the app itself, as seen in Finder, Launchpad and Spotlight (a menu-bar
/// app has no Dock icon). It is the same custom icon Get Info can paste on an app. An update
/// replaces the whole app, which brings back the app's own icon, so this runs at every launch.
@MainActor
enum FinderIcon {
    /// The skin last put on the app, so a launch with nothing to change writes nothing.
    static let shownKey = "EchoLenaFinderIconShownV1"

    /// Shows the skin's icon, or the app's own icon for nil. Returns false if the app couldn't
    /// change it (for example an app it may not write to); the app's own icon then stays.
    @discardableResult
    static func show(_ skin: ShelfSkin?, defaults: UserDefaults = .standard) -> Bool {
        let appPath = Bundle.main.bundlePath
        let hasCustomIcon = FileManager.default.fileExists(atPath: appPath + "/Icon\r")
        guard let skin else {
            defaults.removeObject(forKey: shownKey)
            return !hasCustomIcon || NSWorkspace.shared.setIcon(nil, forFile: appPath, options: [])
        }
        if hasCustomIcon, defaults.string(forKey: shownKey) == skin.rawValue { return true }
        guard let url = Bundle.main.url(forResource: "icon-\(skin.rawValue)", withExtension: "png", subdirectory: "SkinIcons"),
              let image = NSImage(contentsOf: url),
              NSWorkspace.shared.setIcon(image, forFile: appPath, options: []) else {
            return false
        }
        defaults.set(skin.rawValue, forKey: shownKey)
        return true
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, EchoLenaViewControllerDelegate {
    private let keyStore = HistoryLocation.keyStore
    private let historyDefaults = HistoryLocation.defaults
    private var historyKey: Data?
    /// Set when the saved history couldn't be read safely (Keychain unavailable): this run must
    /// not save over it. The next launch tries again.
    private var historySavingBlocked = false
    private let pausedKey = "EchoLenaRecordingPausedV1"
    private let recentLimitKey = "EchoLenaRecentLimitV1"
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var shelfController: EchoLenaViewController!
    private var history = ClipboardHistory(maxRecentItems: ClipboardHistory.defaultRecentLimit)
    private var monitorTimer: Timer?
    private var pasteboardChangeCount = 0
    private var isRecordingPaused = false
    private var updates: UpdateController!
    private var preferences = ShelfPreferences.load()

    nonisolated override init() {
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        history = ClipboardHistory(maxRecentItems: storedRecentLimit)
        loadHistory()
        isRecordingPaused = UserDefaults.standard.bool(forKey: pausedKey)

        shelfController = EchoLenaViewController()
        popover = NSPopover()
        shelfController.delegate = self
        shelfController.update(history: history, recordingPaused: isRecordingPaused)
        updates = UpdateController { [weak self] in self?.popover.isShown ?? false }
        shelfController.setUpdates(updates)
        popover.behavior = .transient
        popover.animates = true
        applyPreferences()
        popover.contentSize = NSSize(width: ShelfStyle.width, height: ShelfStyle.height)
        popover.contentViewController = shelfController

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        updateStatusItemAppearance()
        FinderIcon.show(preferences.customIconSkin)

        let pasteboard = NSPasteboard.general
        pasteboardChangeCount = pasteboard.changeCount
        let timer = Timer(timeInterval: 0.5, target: self, selector: #selector(checkPasteboard), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        monitorTimer = timer

        updates.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitorTimer?.invalidate()
        saveHistory()
    }

    private func updateStatusItemAppearance() {
        guard let button = statusItem.button else { return }
        let description = isRecordingPaused ? "EchoLena — recording paused" : "EchoLena"
        button.image = MenuBarGlyph.image(paused: isRecordingPaused, description: description)
        button.toolTip = description
    }

    /// Whether the shelf draws dark: the Appearance choice, or the Mac's own setting when Automatic.
    private var shelfIsDark: Bool {
        switch preferences.appearance {
        case .dark:
            return true
        case .light:
            return false
        case .auto:
            return NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
    }

    /// Pushes the skin, the light or dark look and the source-icon switch to the shelf and popover.
    private func applyPreferences() {
        let dark = shelfIsDark
        popover.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        shelfController.update(preferences: preferences, isDark: dark)
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(sender)
            return
        }
        shelfController.update(history: history, recordingPaused: isRecordingPaused)
        applyPreferences()
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    @objc private func checkPasteboard() {
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != pasteboardChangeCount else { return }
        pasteboardChangeCount = pasteboard.changeCount

        guard !isRecordingPaused else { return }

        let types = Set(pasteboard.types?.map { $0.rawValue } ?? [])
        // The app in front when the copy is noticed is taken as its source (checked twice a second).
        let frontmostBundleIdentifier = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if ClipboardPrivacy.shouldSkip(
            types: types,
            frontmostBundleIdentifier: frontmostBundleIdentifier
        ) {
            pasteboardChangeCount = pasteboard.changeCount
            return
        }

        guard let text = pasteboard.string(forType: .string) else { return }

        history.record(text, sourceApp: frontmostBundleIdentifier)
        saveHistory()
        shelfController.update(history: history, recordingPaused: isRecordingPaused)
    }

    func echoLenaViewController(_ controller: EchoLenaViewController, copy entry: ClipboardEntry) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(entry.text, forType: .string)
        pasteboardChangeCount = pasteboard.changeCount

        history.record(entry.text)
        saveHistory()
        shelfController.update(history: history, recordingPaused: isRecordingPaused)
        popover.performClose(nil)
    }

    func echoLenaViewController(_ controller: EchoLenaViewController, togglePin entry: ClipboardEntry) {
        history.togglePin(id: entry.id)
        saveHistory()
        shelfController.update(history: history, recordingPaused: isRecordingPaused)
    }

    func echoLenaViewController(_ controller: EchoLenaViewController, delete entry: ClipboardEntry) {
        history.remove(id: entry.id)
        saveHistory()
        shelfController.update(history: history, recordingPaused: isRecordingPaused)
    }

    func echoLenaViewControllerClearRecent(_ controller: EchoLenaViewController) {
        guard history.entries.contains(where: { !$0.isPinned }) else { return }

        let alert = NSAlert()
        alert.messageText = "Clear recent clipboard items?"
        alert.informativeText = "Pinned items will stay on your shelf."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Clear Recent")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        history.clearRecent()
        saveHistory()
        shelfController.update(history: history, recordingPaused: isRecordingPaused)
    }

    func echoLenaViewController(_ controller: EchoLenaViewController, setRecordingPaused paused: Bool) {
        isRecordingPaused = paused
        UserDefaults.standard.set(paused, forKey: pausedKey)
        updateStatusItemAppearance()
        shelfController.updateRecordingPaused(paused)
    }

    func echoLenaViewController(_ controller: EchoLenaViewController, setRecentLimit limit: Int) {
        let limit = ClipboardHistory.validRecentLimit(limit)
        UserDefaults.standard.set(limit, forKey: recentLimitKey)
        history.setMaxRecentItems(limit)
        saveHistory()
        shelfController.update(history: history, recordingPaused: isRecordingPaused)
    }

    func echoLenaViewControllerQuit(_ controller: EchoLenaViewController) {
        NSApp.terminate(nil)
    }

    func echoLenaViewControllerCheckForUpdates(_ controller: EchoLenaViewController) {
        popover.performClose(nil)
        updates.checkForUpdates()
    }

    func echoLenaViewController(_ controller: EchoLenaViewController, setSkin skin: ShelfSkin) {
        preferences.skin = skin
        preferences.save()
        applyPreferences()
        FinderIcon.show(preferences.customIconSkin)
    }

    func echoLenaViewController(_ controller: EchoLenaViewController, setAppearance appearance: ShelfAppearance) {
        preferences.appearance = appearance
        preferences.save()
        applyPreferences()
    }

    func echoLenaViewController(_ controller: EchoLenaViewController, setShowSourceIcons show: Bool) {
        preferences.showSourceIcons = show
        preferences.save()
        applyPreferences()
    }

    func echoLenaViewController(_ controller: EchoLenaViewController, setAppIconFollowsSkin follows: Bool) {
        preferences.appIconFollowsSkin = follows
        preferences.save()
        applyPreferences()
        FinderIcon.show(preferences.customIconSkin)
    }

    /// How many recent items to keep: 20, 50 or 100 (chosen in the ⋯ menu).
    private var storedRecentLimit: Int {
        ClipboardHistory.validRecentLimit(UserDefaults.standard.integer(forKey: recentLimitKey))
    }

    private func loadHistory() {
        let key = SavedHistory.keyState(from: keyStore)
        if case .available(let data) = key {
            historyKey = data
        }
        let plan = HistoryVault.planLoad(saved: SavedHistory.load(from: historyDefaults), key: key)
        SavedHistory.apply(plan.changes, to: historyDefaults, key: historyKey)
        historySavingBlocked = plan.savingBlocked
        guard let data = plan.history,
              let restored = try? ClipboardHistory.decode(data: data, maxRecentItems: storedRecentLimit) else {
            return
        }
        history = restored
    }

    private func saveHistory() {
        guard !historySavingBlocked, let key = historyKey,
              let data = try? history.encoded(),
              let sealed = try? HistoryVault.seal(data, using: key) else { return }
        historyDefaults.set(sealed, forKey: SavedHistory.encryptedKey)
    }
}

private func runSelfTest() -> Int32 {
    var history = ClipboardHistory(maxRecentItems: 2)
    history.record("One")
    history.record("Two")
    history.record("Three")
    guard history.entries.map(\.text) == ["Three", "Two"] else {
        fputs("Self-test failed: clipboard history limit\n", stderr)
        return 1
    }
    guard Bundle.main.bundleIdentifier == "com.echoapps.echolena" else {
        fputs("Self-test failed: bundle identifier\n", stderr)
        return 1
    }
    guard Bundle.main.url(forResource: "AppIcon", withExtension: "icns") != nil else {
        fputs("Self-test failed: app icon resource\n", stderr)
        return 1
    }
    guard let frameworks = Bundle.main.privateFrameworksURL,
          FileManager.default.fileExists(atPath: frameworks.appendingPathComponent("Sparkle.framework").path) else {
        fputs("Self-test failed: Sparkle framework\n", stderr)
        return 1
    }
    guard Bundle.main.url(forResource: "Assets", withExtension: "car") != nil,
          Bundle.main.object(forInfoDictionaryKey: "CFBundleIconName") as? String == "AppIcon" else {
        fputs("Self-test failed: macOS 26 app icon (Assets.car)\n", stderr)
        return 1
    }
    guard ClipboardPrivacy.shouldSkip(
        types: ["org.nspasteboard.ConcealedType"],
        frontmostBundleIdentifier: nil
    ) else {
        fputs("Self-test failed: concealed pasteboard type\n", stderr)
        return 1
    }
    guard ClipboardPrivacy.shouldSkip(
        types: [],
        frontmostBundleIdentifier: "com.apple.Passwords"
    ) && ClipboardPrivacy.shouldSkip(
        types: [],
        frontmostBundleIdentifier: "com.apple.keychainaccess"
    ) else {
        fputs("Self-test failed: password app bundle identifiers\n", stderr)
        return 1
    }
    guard ShelfSkin.allCases.count == 6, ShelfSkin.builtInIcon == .signature, ShelfSkin.from(stored: "nonsense") == .signature,
          ShelfPreferences().showSourceIcons, ShelfPreferences().appIconFollowsSkin else {
        fputs("Self-test failed: skins and look defaults\n", stderr)
        return 1
    }
    let historyKey = HistoryVault.newKey()
    let sample = Data("EchoLena history".utf8)
    guard let sealed = try? HistoryVault.seal(sample, using: historyKey),
          sealed != sample,
          (try? HistoryVault.open(sealed, using: historyKey)) == sample,
          (try? HistoryVault.open(sealed, using: HistoryVault.newKey())) == nil,
          (try? HistoryVault.open(sealed.dropLast(), using: historyKey)) == nil else {
        fputs("Self-test failed: history encryption\n", stderr)
        return 1
    }
    for skin in ShelfSkin.allCases where skin != ShelfSkin.builtInIcon {
        guard let url = Bundle.main.url(forResource: "icon-\(skin.rawValue)", withExtension: "png", subdirectory: "SkinIcons"),
              let data = try? Data(contentsOf: url), data.starts(with: [0x89, 0x50, 0x4E, 0x47]), data.count > 10_000 else {
            fputs("Self-test failed: Finder icon for the \(skin.title) skin\n", stderr)
            return 1
        }
    }
    print("EchoLena bundle self-test passed.")
    return 0
}

if CommandLine.arguments.contains("--self-test") {
    exit(runSelfTest())
}

// Used by Scripts/finder-icon-test.sh: shows a skin's icon (or "none" for the app's own) on this
// copy of the app through the same code the app uses, then exits.
if let index = CommandLine.arguments.firstIndex(of: "--show-finder-icon"), index + 1 < CommandLine.arguments.count {
    let name = CommandLine.arguments[index + 1]
    let skin = name == "none" ? nil : ShelfSkin(rawValue: name)
    guard name == "none" || skin != nil else {
        fputs("Unknown skin \(name)\n", stderr)
        exit(2)
    }
    exit(MainActor.assumeIsolated { FinderIcon.show(skin) } ? 0 : 1)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
