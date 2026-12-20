import Foundation
import Security

var failures = 0

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        failures += 1
        fputs("FAIL: \(message)\n", stderr)
    }
}

private func testDeleteRemovesPinnedAndRecentItems() {
    var history = ClipboardHistory(maxRecentItems: 20)
    history.record("Pinned one", at: Date(timeIntervalSince1970: 1))
    history.record("Recent one", at: Date(timeIntervalSince1970: 2))
    let pinnedID = history.entries.first { $0.text == "Pinned one" }!.id
    history.togglePin(id: pinnedID)

    history.remove(id: pinnedID)
    expect(history.entries.map(\.text) == ["Recent one"], "deleting a pinned entry should remove only that entry")

    let recentID = history.entries[0].id
    history.remove(id: recentID)
    expect(history.entries.isEmpty, "deleting the last recent entry should leave the history empty")
}

private func testRecordingIgnoresBlankTextAndDeduplicates() {
    var history = ClipboardHistory(maxRecentItems: 20)
    let firstDate = Date(timeIntervalSince1970: 100)
    let secondDate = Date(timeIntervalSince1970: 200)

    history.record("   ", at: firstDate)
    expect(history.entries.isEmpty, "blank clipboard values should be ignored")

    history.record("Alpha", at: firstDate)
    history.record("Beta", at: secondDate)
    history.record("Alpha", at: secondDate)

    expect(history.entries.map(\.text) == ["Alpha", "Beta"], "a duplicate should move to the top instead of creating a second row")
    expect(history.entries.first?.createdAt == secondDate, "a repeated item should receive the newest timestamp")
}

private func testRecentLimitDoesNotEvictPinnedItems() {
    var history = ClipboardHistory(maxRecentItems: 2)
    history.record("Pinned", at: Date(timeIntervalSince1970: 1))
    let pinnedID = history.entries[0].id
    history.togglePin(id: pinnedID)

    history.record("One", at: Date(timeIntervalSince1970: 2))
    history.record("Two", at: Date(timeIntervalSince1970: 3))
    history.record("Three", at: Date(timeIntervalSince1970: 4))

    expect(history.entries.contains(where: { $0.id == pinnedID && $0.isPinned }), "pinned entries should be protected from eviction")
    expect(history.entries.filter { !$0.isPinned }.map(\.text) == ["Three", "Two"], "only the newest configured number of recent items should remain")
}

private func testSearchIsCaseInsensitiveAndPinFirst() {
    var history = ClipboardHistory(maxRecentItems: 20)
    history.record("Project ALPHA", at: Date(timeIntervalSince1970: 1))
    history.record("beta notes", at: Date(timeIntervalSince1970: 2))
    history.record("alpha checklist", at: Date(timeIntervalSince1970: 3))
    let projectID = history.entries.first(where: { $0.text == "Project ALPHA" })!.id
    history.togglePin(id: projectID)

    let results = history.filteredEntries(matching: "alpha")
    expect(results.map(\.text) == ["Project ALPHA", "alpha checklist"], "search should ignore case and show pinned matches first")
}

private func testSensitiveClipboardSourcesAreSkipped() {
    for type in ClipboardPrivacy.skipTypes {
        expect(
            ClipboardPrivacy.shouldSkip(types: [type], frontmostBundleIdentifier: nil),
            "pasteboard type \(type) should be skipped"
        )
    }

    expect(
        !ClipboardPrivacy.shouldSkip(types: ["public.utf8-plain-text"], frontmostBundleIdentifier: nil),
        "ordinary text should not be skipped"
    )
    expect(
        ClipboardPrivacy.shouldSkip(
            types: ["public.utf8-plain-text", "org.nspasteboard.ConcealedType"],
            frontmostBundleIdentifier: nil
        ),
        "ordinary text with a concealed marker should be skipped"
    )
    expect(
        ClipboardPrivacy.shouldSkip(types: [], frontmostBundleIdentifier: "com.apple.Passwords"),
        "Passwords app copies should be skipped"
    )
    expect(
        ClipboardPrivacy.shouldSkip(types: [], frontmostBundleIdentifier: "com.apple.keychainaccess"),
        "Keychain Access copies should be skipped"
    )
    expect(
        !ClipboardPrivacy.shouldSkip(types: [], frontmostBundleIdentifier: "com.apple.TextEdit"),
        "ordinary app copies should not be skipped by bundle ID"
    )
}

private func testClearRecentKeepsPinsAndArchiveRoundTrips() throws {
    var history = ClipboardHistory(maxRecentItems: 20)
    history.record("Keep me", at: Date(timeIntervalSince1970: 1))
    let pinnedID = history.entries[0].id
    history.togglePin(id: pinnedID)
    history.record("Remove me", at: Date(timeIntervalSince1970: 2))

    history.clearRecent()
    expect(history.entries.map(\.text) == ["Keep me"], "clearing recent history should preserve pinned entries")

    let data = try history.encoded()
    let restored = try ClipboardHistory.decode(data: data, maxRecentItems: 20)
    expect(restored.entries == history.entries, "encoded clipboard history should restore exactly")
}

private func testRecentLimitCanBeChangedAndOnlyOfferedChoicesAreKept() {
    var history = ClipboardHistory(maxRecentItems: 100)
    for index in 1...60 {
        history.record("Item \(index)", at: Date(timeIntervalSince1970: TimeInterval(index)))
    }
    let pinnedID = history.entries.last!.id
    history.togglePin(id: pinnedID)
    expect(history.recentEntries.count == 59, "a 100-item shelf keeps all 59 recent items")

    history.setMaxRecentItems(20)
    expect(history.maxRecentItems == 20, "the limit can be lowered")
    expect(history.recentEntries.count == 20, "lowering the limit keeps only the newest 20 recent items")
    expect(history.recentEntries.first?.text == "Item 60", "the newest recent item stays at the top")
    expect(history.pinnedEntries.map(\.id) == [pinnedID], "pinned items are never removed by the limit")

    expect(ClipboardHistory.recentLimitOptions == [20, 50, 100], "the shelf offers 20, 50 and 100")
    expect(ClipboardHistory.validRecentLimit(50) == 50, "an offered stored limit is used")
    expect(ClipboardHistory.validRecentLimit(0) == 20, "a missing stored limit falls back to 20")
    expect(ClipboardHistory.validRecentLimit(7) == 20, "an unknown stored limit falls back to 20")
}

private func testTimeAndSummaryText() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let locale = Locale(identifier: "en_US")
    let now = Date(timeIntervalSince1970: 1_780_000_000) // a fixed afternoon (UTC)
    func copied(_ secondsAgo: TimeInterval) -> String {
        ClipboardTimeText.copied(now.addingTimeInterval(-secondsAgo), now: now, calendar: calendar, locale: locale)
    }
    expect(copied(5) == "Copied just now", "under a minute reads just now")
    expect(copied(-30) == "Copied just now", "a clock that's slightly ahead reads just now")
    expect(copied(60) == "Copied 1 minute ago", "one minute is singular")
    expect(copied(8 * 60) == "Copied 8 minutes ago", "minutes are counted")
    expect(copied(2 * 3600) == "Copied 2 hours ago", "earlier today counts hours")
    expect(copied(26 * 3600) == "Copied yesterday", "the day before reads yesterday")
    expect(copied(5 * 86400).hasPrefix("Copied ") && !copied(5 * 86400).contains("ago"), "older items show their date")

    func pinned(_ secondsAgo: TimeInterval) -> String {
        ClipboardTimeText.pinned(now.addingTimeInterval(-secondsAgo), now: now, calendar: calendar, locale: locale)
    }
    expect(pinned(600) == "Pinned · Today", "pinned today")
    expect(pinned(26 * 3600) == "Pinned · Yesterday", "pinned yesterday")
    expect(pinned(5 * 86400).hasPrefix("Pinned · ") && pinned(5 * 86400) != "Pinned · Today", "older pins show their date")

    expect(ClipboardSummaryText.counts(recent: 4, pinned: 2) == "4 recent · 2 pinned", "footer counts both")
    expect(ClipboardSummaryText.counts(recent: 4, pinned: 0) == "4 recent", "footer leaves out zero pins")
}

private func testUpdateInstallPolicyWaitsOnlyWhileTheShelfIsOpen() {
    expect(UpdateInstallPolicy.canInstallNow(isBusy: false), "an update installs right away when the shelf is closed")
    expect(!UpdateInstallPolicy.canInstallNow(isBusy: true), "an update waits while the shelf is open")
    expect(UpdateInstallPolicy.retryInterval == 15, "the waiting installer checks every 15 seconds")
}

private func testUpdateSettingsAreInInfoPlist() {
    let plistURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/Info.plist")
    guard let data = try? Data(contentsOf: plistURL),
          let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
        expect(false, "Resources/Info.plist should be a readable property list")
        return
    }

    expect(info["CFBundleIdentifier"] as? String == "com.echoapps.echolena", "the bundle identifier is EchoLena's")
    expect(
        info["SUFeedURL"] as? String == "https://github.com/echoappstudio/EchoLena/releases/latest/download/appcast.xml",
        "updates should come from the latest GitHub release feed"
    )
    expect(info["SUEnableAutomaticChecks"] as? Bool == true, "automatic checks should be on")
    expect(info["SUAutomaticallyUpdate"] as? Bool == true, "automatic installs should be on")
    expect(info["SUScheduledCheckInterval"] as? Int == 3600, "the feed should be checked hourly")
    expect(info["SURequireSignedFeed"] as? Bool == true, "the feed must be signed")
    expect(info["SUVerifyUpdateBeforeExtraction"] as? Bool == true, "updates must be verified before they are unpacked")
    expect(info["SUAllowsAutomaticUpdates"] == nil, "SUAllowsAutomaticUpdates must not be set")
    let publicKey = info["SUPublicEDKey"] as? String ?? ""
    expect(Data(base64Encoded: publicKey)?.count == 32, "SUPublicEDKey should be a base64 Ed25519 public key")
    expect(Int(info["CFBundleVersion"] as? String ?? "") != nil, "Sparkle compares whole-number builds")
}

private func testSourceAppIsRememberedAndOldItemsStillLoad() throws {
    var history = ClipboardHistory(maxRecentItems: 20)
    history.record("From Safari", at: Date(timeIntervalSince1970: 1), sourceApp: "com.apple.Safari")
    history.record("From nowhere", at: Date(timeIntervalSince1970: 2))
    expect(history.entries.first(where: { $0.text == "From Safari" })?.sourceApp == "com.apple.Safari", "a copy remembers the app it came from")
    expect(history.entries.first(where: { $0.text == "From nowhere" })?.sourceApp == nil, "a copy with no known source stays without one")

    history.record("From Safari", at: Date(timeIntervalSince1970: 3))
    expect(
        history.entries.first(where: { $0.text == "From Safari" })?.sourceApp == "com.apple.Safari",
        "copying an item again from the shelf keeps the app it first came from"
    )
    history.record("From Safari", at: Date(timeIntervalSince1970: 4), sourceApp: "com.apple.Notes")
    expect(
        history.entries.first(where: { $0.text == "From Safari" })?.sourceApp == "com.apple.Notes",
        "copying the same text from another app credits the newer app"
    )

    let restored = try ClipboardHistory.decode(data: history.encoded(), maxRecentItems: 20)
    expect(restored.entries == history.entries, "the source app survives saving and loading")

    // History saved by an earlier version has no sourceApp at all.
    let oldJSON = """
    [{"id":"7B1E4E0A-3C54-4A52-9B52-0B7A55E4C0A1","text":"Old item","isPinned":true,"createdAt":700000000}]
    """
    let old = try ClipboardHistory.decode(data: Data(oldJSON.utf8), maxRecentItems: 20)
    expect(old.entries.count == 1 && old.entries[0].text == "Old item", "history from an earlier version still loads")
    expect(old.entries[0].isPinned && old.entries[0].sourceApp == nil, "an older item keeps its pin and has no source app")
}

private func testLinksAreRecognised() {
    expect(ClipboardEntry(text: "https://github.com").looksLikeLink, "a web address is a link")
    expect(ClipboardEntry(text: "  http://example.com/a?b=1  ").looksLikeLink, "spaces around a web address are ignored")
    expect(!ClipboardEntry(text: "see https://github.com now").looksLikeLink, "a sentence with a link in it is text")
    expect(!ClipboardEntry(text: "github.com").looksLikeLink, "a bare domain is text")
    expect(!ClipboardEntry(text: "ftp://example.com").looksLikeLink, "only web addresses count as links")
    expect(!ClipboardEntry(text: "Please send the notes.").looksLikeLink, "plain text is not a link")
}

private func testTimeTextNamesTheSourceApp() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let locale = Locale(identifier: "en_US")
    let now = Date(timeIntervalSince1970: 1_780_000_000)
    let eightMinutesAgo = now.addingTimeInterval(-8 * 60)
    expect(
        ClipboardTimeText.copied(eightMinutesAgo, now: now, calendar: calendar, locale: locale, app: "Safari") == "Safari · Copied 8 minutes ago",
        "a recent item names its app before the time"
    )
    expect(
        ClipboardTimeText.pinned(now.addingTimeInterval(-600), now: now, calendar: calendar, locale: locale, app: "Mail") == "Pinned · Mail · Today",
        "a pinned item names its app between Pinned and the day"
    )
    expect(
        ClipboardTimeText.pinned(now.addingTimeInterval(-26 * 3600), now: now, calendar: calendar, locale: locale, app: "Mail") == "Pinned · Mail · Yesterday",
        "a pinned item from yesterday names its app too"
    )
}

private func makeSavedHistory() throws -> ClipboardHistory {
    var history = ClipboardHistory(maxRecentItems: 20)
    history.record("Pinned note", at: Date(timeIntervalSince1970: 1_000), sourceApp: "com.apple.Safari")
    let pinnedID = history.entries[0].id
    history.togglePin(id: pinnedID)
    history.record("Recent note", at: Date(timeIntervalSince1970: 2_000), sourceApp: "com.apple.Mail")
    history.record("Another recent", at: Date(timeIntervalSince1970: 3_000))
    return history
}

private func testHistoryVaultRoundTripAndFailures() {
    let key = HistoryVault.newKey()
    expect(key.count == HistoryVault.keyByteCount, "a history key is 256 bits")
    let plain = Data("EchoLena history".utf8)
    guard let sealed = try? HistoryVault.seal(plain, using: key) else {
        expect(false, "sealing a history should work")
        return
    }
    expect(sealed != plain, "the sealed history is not the plain text")
    expect((try? HistoryVault.open(sealed, using: key)) == plain, "the right key opens the history")
    expect((try? HistoryVault.open(sealed, using: HistoryVault.newKey())) == nil, "another key cannot open the history")

    var damaged = sealed
    damaged[damaged.count - 1] ^= 0xFF
    expect((try? HistoryVault.open(damaged, using: key)) == nil, "a changed byte makes the history unreadable")
    expect((try? HistoryVault.open(Data(sealed.dropLast(5)), using: key)) == nil, "a cut-off history is unreadable")
    expect((try? HistoryVault.open(plain, using: key)) == nil, "plain text is not mistaken for a sealed history")
    expect((try? HistoryVault.open(sealed, using: Data())) == nil, "an empty key cannot open the history")
}

private func testTestBuildsUseTheirOwnHistoryLocation() {
    expect(AppSigning.isTestBuild, "this ad-hoc test binary counts as a test build")
    expect(AppSigning.isTestBuild(flags: 0x0002, hasCertificates: false), "an ad-hoc signature is a test build")
    expect(AppSigning.isTestBuild(flags: 0x20002, hasCertificates: false), "a linker-signed binary is a test build")
    expect(AppSigning.isTestBuild(flags: 0, hasCertificates: false), "an unsigned binary is a test build")
    expect(!AppSigning.isTestBuild(flags: 0, hasCertificates: true), "a signed build keeps the real history")

    expect(HistoryLocation.defaults(isTestBuild: true) !== UserDefaults.standard, "a test build gets its own preferences")
    expect(HistoryLocation.defaults(isTestBuild: false) === UserDefaults.standard, "a signed build uses the real preferences")
    expect(HistoryLocation.keyStore(isTestBuild: true).service != HistoryKeyStore.service, "a test build gets its own Keychain service")
    expect(HistoryLocation.keyStore(isTestBuild: false).service == HistoryKeyStore.service, "a signed build uses the real Keychain service")
}

private func testHistoryMigrationKeepsEveryItem() throws {
    let original = try makeSavedHistory()
    let legacy = try original.encoded()
    let key = HistoryVault.newKey()

    let plan = HistoryVault.planLoad(
        saved: SavedHistory(legacyPlainText: legacy, encrypted: nil, backups: []),
        key: .available(key)
    )
    expect(plan.history == legacy, "the plain-text history is shown while it is converted")
    expect(!plan.savingBlocked, "a usable key does not block saving")
    expect(HistoryKeyStore.service == "com.echoapps.echolena", "the Keychain item is named after the app, not a version, so an update finds the same key")

    guard plan.changes.count == 1, case .migrate(let plain, let sealed) = plan.changes[0], plain == legacy else {
        expect(false, "migration should save the sealed copy and remove the plain text only after a read-back")
        return
    }
    let opened = try HistoryVault.open(sealed, using: key)
    expect(opened == legacy, "the sealed copy opens to exactly the old history")
    let restored = try ClipboardHistory.decode(data: opened, maxRecentItems: 20)
    expect(restored.entries == original.entries, "every item and field survives migration")

    let suite = "com.echoapps.echolena.coretests"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(legacy, forKey: SavedHistory.legacyKey)
    SavedHistory.apply(plan.changes, to: defaults, key: key)
    expect(defaults.data(forKey: SavedHistory.legacyKey) == nil, "the plain text is removed only after the sealed copy reads back")
    expect(defaults.data(forKey: SavedHistory.encryptedKey) == sealed, "the sealed copy is saved")

    defaults.set(legacy, forKey: SavedHistory.legacyKey)
    SavedHistory.apply([.migrate(legacy: legacy, sealed: sealed)], to: defaults, key: HistoryVault.newKey())
    expect(defaults.data(forKey: SavedHistory.legacyKey) == legacy, "a copy that doesn't read back keeps the plain text")
    expect(defaults.data(forKey: SavedHistory.encryptedKey) == nil, "the unverified copy is removed")

    let secondLaunch = HistoryVault.planLoad(
        saved: SavedHistory(legacyPlainText: nil, encrypted: sealed, backups: []),
        key: .available(key)
    )
    expect(secondLaunch.history == legacy, "the next launch reads the sealed history")
    expect(secondLaunch.changes.isEmpty, "nothing is written again when the history is already sealed")

    let leftover = HistoryVault.planLoad(
        saved: SavedHistory(legacyPlainText: legacy, encrypted: sealed, backups: []),
        key: .available(key)
    )
    expect(leftover.changes == [.removeLegacy], "a matching plain-text copy left by a crash is removed")
}

private func testHistoryKeyUnavailableLeavesSavedDataAlone() throws {
    let history = try makeSavedHistory()
    let plain = try history.encoded()
    let key = HistoryVault.newKey()
    let sealed = try HistoryVault.seal(plain, using: key)
    let saved = SavedHistory(legacyPlainText: plain, encrypted: sealed, backups: [Data("older backup".utf8)])

    let plan = HistoryVault.planLoad(saved: saved, key: .unavailable)
    expect(plan.savingBlocked, "an unavailable key blocks saving for the run")
    expect(plan.changes.isEmpty, "an unavailable key changes nothing on disk")
    expect(plan.history == plain, "the plain-text history is still shown")

    expect(HistoryKeyState(.failed(errSecAuthFailed)) == .unavailable, "a Keychain error is not a missing key")
    expect(HistoryKeyState(.failed(errSecInteractionNotAllowed)) == .unavailable, "a locked Keychain is not a missing key")
    expect(HistoryKeyState(.missing) == .unavailable, "without a key nothing can be decrypted")
    expect(HistoryKeyState(.found(key)) == .available(key), "a found key is used")
}

private func testUnreadableHistoryIsBackedUpAndBackupsAreNeverReplaced() throws {
    let history = try makeSavedHistory()
    let key = HistoryVault.newKey()
    let sealed = try HistoryVault.seal(try history.encoded(), using: key)

    var damaged = sealed
    damaged[damaged.count - 1] ^= 0xFF
    let plan = HistoryVault.planLoad(
        saved: SavedHistory(legacyPlainText: nil, encrypted: damaged, backups: [Data("first backup".utf8)]),
        key: .available(key)
    )
    expect(plan.history == nil, "damaged history shows an empty shelf")
    expect(plan.changes == [.appendBackup(damaged), .removeEncrypted], "damaged history is kept as a backup before it is removed")
    expect(!plan.savingBlocked, "the app can save again after the damaged copy is set aside")

    let missingKeyPlan = HistoryVault.planLoad(
        saved: SavedHistory(legacyPlainText: nil, encrypted: sealed, backups: []),
        key: .available(HistoryVault.newKey())
    )
    expect(
        missingKeyPlan.changes == [.appendBackup(sealed), .removeEncrypted],
        "a key that doesn't open the history keeps it as a backup instead of losing it"
    )

    let notAHistory = try HistoryVault.seal(Data("not a history".utf8), using: key)
    let undecodable = HistoryVault.planLoad(
        saved: SavedHistory(legacyPlainText: nil, encrypted: notAHistory, backups: []),
        key: .available(key)
    )
    expect(
        undecodable.changes == [.appendBackup(notAHistory), .removeEncrypted],
        "a history that decrypts but doesn't decode is backed up before it is replaced"
    )

    var newer = sealed
    newer[newer.startIndex + HistoryVault.magic.count] = HistoryVault.formatVersion + 1
    let newerPlan = HistoryVault.planLoad(
        saved: SavedHistory(legacyPlainText: try history.encoded(), encrypted: newer, backups: []),
        key: .available(key)
    )
    expect(newerPlan.changes.isEmpty, "a newer format is left in place")
    expect(newerPlan.savingBlocked, "a newer format blocks saving for the run")

    let notHistory = Data("not a history".utf8)
    let legacyPlan = HistoryVault.planLoad(
        saved: SavedHistory(legacyPlainText: notHistory, encrypted: nil, backups: []),
        key: .available(key)
    )
    expect(
        legacyPlan.changes == [.appendBackup(notHistory), .removeLegacy],
        "unreadable plain text is kept as a backup too"
    )

    let suite = "com.echoapps.echolena.coretests"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set([Data("first backup".utf8)], forKey: SavedHistory.backupsKey)
    SavedHistory.apply(plan.changes, to: defaults)
    expect(
        defaults.array(forKey: SavedHistory.backupsKey) as? [Data] == [Data("first backup".utf8), damaged],
        "an earlier backup is kept and the unreadable copy is added after it"
    )
    expect(defaults.data(forKey: SavedHistory.encryptedKey) == nil, "the unreadable copy is gone from the live slot")
}

@main
struct CoreTestRunner {
    static func main() {
        testRecordingIgnoresBlankTextAndDeduplicates()
        testRecentLimitDoesNotEvictPinnedItems()
        testSearchIsCaseInsensitiveAndPinFirst()
        testSensitiveClipboardSourcesAreSkipped()
        testRecentLimitCanBeChangedAndOnlyOfferedChoicesAreKept()
        testTimeAndSummaryText()
        testUpdateInstallPolicyWaitsOnlyWhileTheShelfIsOpen()
        testUpdateSettingsAreInInfoPlist()
        testHistoryVaultRoundTripAndFailures()
        testTestBuildsUseTheirOwnHistoryLocation()
        do {
            try testHistoryKeyUnavailableLeavesSavedDataAlone()
            try testUnreadableHistoryIsBackedUpAndBackupsAreNeverReplaced()
        } catch {
            failures += 1
            fputs("FAIL: saved history tests threw \(error)\n", stderr)
        }
        testLinksAreRecognised()
        testTimeTextNamesTheSourceApp()
        testSkinPalettesAreReadable()
        testSkinsAndLookSettings()
        testFinderIconSkin()
        do {
            try testSourceAppIsRememberedAndOldItemsStillLoad()
        } catch {
            failures += 1
            fputs("FAIL: source app round trip threw \(error)\n", stderr)
        }
        do {
            try testHistoryMigrationKeepsEveryItem()
        } catch {
            failures += 1
            fputs("FAIL: history migration threw \(error)\n", stderr)
        }
        do {
            try testClearRecentKeepsPinsAndArchiveRoundTrips()
        } catch {
            failures += 1
            fputs("FAIL: archive round trip threw \(error)\n", stderr)
        }
        testDeleteRemovesPinnedAndRecentItems()

        if failures > 0 {
            fputs("\(failures) core test(s) failed.\n", stderr)
            exit(1)
        }
        print("All EchoLena core tests passed.")
    }
}
