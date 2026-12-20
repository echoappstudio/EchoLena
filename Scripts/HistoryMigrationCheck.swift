import Foundation

// Checks the saved-history conversion against a COPY of the real history, in a scratch
// preferences domain and with a scratch Keychain item. The real history is only read (by the
// caller) and the real Keychain item is never touched. Nothing here prints item text.

var failures = 0

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        failures += 1
        fputs("FAIL: \(message)\n", stderr)
    }
}

@main
struct HistoryMigrationCheck {
    static func main() {
        // The copied history comes in on stdin, so it never shows up in the process list.
        let input = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let legacy = Data(base64Encoded: input) else {
            fputs("usage: HistoryMigrationCheck < base64 history\n", stderr)
            exit(2)
        }

        let suite = "com.echoapps.echolena.migration-check"
        let service = "com.echoapps.echolena.migration-check"
        let defaults = UserDefaults(suiteName: suite)!
        let store = HistoryKeyStore(service: service, account: HistoryKeyStore.account)
        defaults.removePersistentDomain(forName: suite)
        store.remove()
        defer {
            defaults.removePersistentDomain(forName: suite)
            store.remove()
        }

        guard let original = try? ClipboardHistory.decode(data: legacy, maxRecentItems: 100) else {
            fputs("FAIL: the copied history doesn't decode\n", stderr)
            exit(1)
        }

        // The Keychain part runs on its own item, so an ad-hoc test build can't touch the real key.
        check(HistoryKeyStore.service != service, "the check uses its own Keychain item")
        let firstKey = store.resolve()
        guard case .found(let key) = firstKey else {
            fputs("FAIL: a scratch Keychain item should be created\n", stderr)
            exit(1)
        }
        check(store.lookup() == .found(key), "the scratch key is read back")
        check(HistoryKeyState(store.lookup()) == .available(key), "a found key is available")
        store.remove()
        check(store.lookup() == .missing, "removing the scratch item leaves no key")

        // First launch after the update: the plain-text copy is converted.
        defaults.set(legacy, forKey: SavedHistory.legacyKey)
        let keyState = SavedHistory.keyState(from: store)
        guard case .available(let newKey) = keyState else {
            fputs("FAIL: a missing key should be made\n", stderr)
            exit(1)
        }
        let plan = HistoryVault.planLoad(saved: SavedHistory.load(from: defaults), key: keyState)
        check(plan.history == legacy, "the old history is shown while it is converted")
        check(!plan.savingBlocked, "a made key doesn't block saving")
        SavedHistory.apply(plan.changes, to: defaults, key: newKey)
        check(defaults.data(forKey: SavedHistory.legacyKey) == nil, "the plain text is removed after the check")
        guard let sealed = defaults.data(forKey: SavedHistory.encryptedKey) else {
            fputs("FAIL: no encrypted history was saved\n", stderr)
            exit(1)
        }
        guard let opened = try? HistoryVault.open(sealed, using: newKey),
              let restored = try? ClipboardHistory.decode(data: opened, maxRecentItems: 100) else {
            fputs("FAIL: the encrypted history doesn't open\n", stderr)
            exit(1)
        }
        check(restored.entries == original.entries, "every item and field survived the conversion")
        print("\(restored.entries.count) copied items survived the conversion")

        // Second launch: nothing to do.
        let second = HistoryVault.planLoad(saved: SavedHistory.load(from: defaults), key: .available(newKey))
        check(second.history == legacy, "the next launch reads the encrypted history")
        check(second.changes.isEmpty, "the next launch writes nothing")

        // The key is gone (a new one was made): the unreadable copy is backed up, not lost.
        let earlierBackup = Data("earlier backup".utf8)
        defaults.set([earlierBackup], forKey: SavedHistory.backupsKey)
        let missingKey = HistoryVault.planLoad(saved: SavedHistory.load(from: defaults), key: .available(HistoryVault.newKey()))
        check(missingKey.changes == [.appendBackup(sealed), .removeEncrypted], "a new key keeps the old history as a backup")
        SavedHistory.apply(missingKey.changes, to: defaults)
        check(
            defaults.array(forKey: SavedHistory.backupsKey) as? [Data] == [earlierBackup, sealed],
            "an earlier backup is never replaced"
        )

        // A damaged encrypted copy: backed up too, and the app can save again.
        var damaged = sealed
        damaged[damaged.count - 1] ^= 0xFF
        defaults.set(damaged, forKey: SavedHistory.encryptedKey)
        let damagedPlan = HistoryVault.planLoad(saved: SavedHistory.load(from: defaults), key: .available(newKey))
        check(damagedPlan.changes == [.appendBackup(damaged), .removeEncrypted], "damaged history is backed up first")
        SavedHistory.apply(damagedPlan.changes, to: defaults)
        check(
            defaults.array(forKey: SavedHistory.backupsKey) as? [Data] == [earlierBackup, sealed, damaged],
            "both unreadable copies are kept, oldest first"
        )

        // A Keychain that can't be read: nothing at all is changed or saved.
        defaults.set(damaged, forKey: SavedHistory.encryptedKey)
        let before = SavedHistory.load(from: defaults)
        let unavailable = HistoryVault.planLoad(saved: before, key: .unavailable)
        check(unavailable.savingBlocked, "an unavailable key blocks saving")
        check(unavailable.changes.isEmpty, "an unavailable key changes nothing")
        SavedHistory.apply(unavailable.changes, to: defaults)
        check(SavedHistory.load(from: defaults) == before, "the saved history is untouched")

        if failures > 0 {
            fputs("\(failures) saved-history check(s) failed.\n", stderr)
            exit(1)
        }
        print("All saved-history checks passed.")
    }
}
