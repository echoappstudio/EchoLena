import CryptoKit
import Foundation
import Security

/// The saved clipboard history, sealed with a key that lives in the Keychain.
///
/// The stored form is a small envelope: the magic `EHLE`, a format byte, then the AES-GCM sealed
/// box (nonce, ciphertext, tag). The magic and the format byte make plain text, or a format from a
/// future version, fail loudly instead of being mistaken for an encrypted history.
enum HistoryVault {
    static let magic = Data([0x45, 0x48, 0x4C, 0x45]) // "EHLE"
    static let formatVersion: UInt8 = 1
    static let keyByteCount = 32

    enum VaultError: Error, Equatable {
        case cannotOpen
        case notSealed
        case unsupportedFormat(UInt8)
    }

    /// A new random 256-bit key.
    static func newKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    static func seal(_ plaintext: Data, using key: Data) throws -> Data {
        guard key.count == keyByteCount else { throw VaultError.cannotOpen }
        let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key))
        guard let combined = box.combined else { throw VaultError.cannotOpen }
        return magic + Data([formatVersion]) + combined
    }

    static func open(_ sealed: Data, using key: Data) throws -> Data {
        guard sealed.count > magic.count, sealed.prefix(magic.count) == magic else {
            throw VaultError.notSealed
        }
        let format = sealed[sealed.startIndex + magic.count]
        guard format == formatVersion else { throw VaultError.unsupportedFormat(format) }
        guard key.count == keyByteCount else { throw VaultError.cannotOpen }
        let box = try AES.GCM.SealedBox(combined: Data(sealed.dropFirst(magic.count + 1)))
        return try AES.GCM.open(box, using: SymmetricKey(data: key))
    }

    /// The envelope's format version, or nil when the data isn't a sealed history at all.
    static func envelopeFormatVersion(of data: Data) -> UInt8? {
        guard data.count > magic.count, data.prefix(magic.count) == magic else { return nil }
        return data[data.startIndex + magic.count]
    }
}

/// How this copy of EchoLena is signed.
enum AppSigning {
    /// kSecCodeSignatureAdhoc: sealed without a signing identity. It isn't imported into Swift.
    private static let adHocFlag: UInt32 = 0x0002

    /// The decision on its own, so it can be tested without signing anything.
    static func isTestBuild(flags: UInt32, hasCertificates: Bool) -> Bool {
        !hasCertificates || flags & adHocFlag != 0
    }

    /// True for an ad-hoc or unsigned build. Self-signed CI builds and Developer ID releases
    /// carry a certificate, so they count as signed.
    static var isTestBuild: Bool {
        guard let information = signingInformation else { return true }
        let flags = (information[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let certificates = information[kSecCodeInfoCertificates as String] as? [Any]
        return isTestBuild(flags: flags, hasCertificates: !(certificates ?? []).isEmpty)
    }

    private static var signingInformation: [String: Any]? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let dictionary = information as? [String: Any] else { return nil }
        return dictionary
    }
}

/// Where this copy of the app keeps the saved history and its key.
///
/// An ad-hoc build (dist/EchoLena.app, CI's pull-request build) gets its own preferences suite
/// and Keychain item, so opening a test build can never convert or overwrite the real history
/// or touch the real key. A signed build (CI's self-signed one, a Developer ID release) keeps
/// the real ones.
enum HistoryLocation {
    static let testSuiteName = "com.echoapps.echolena.adhoc"
    static let testKeychainService = "com.echoapps.echolena.adhoc"

    static var defaults: UserDefaults { defaults(isTestBuild: AppSigning.isTestBuild) }
    static var keyStore: HistoryKeyStore { keyStore(isTestBuild: AppSigning.isTestBuild) }

    static func defaults(isTestBuild: Bool) -> UserDefaults {
        isTestBuild ? UserDefaults(suiteName: testSuiteName)! : .standard
    }

    static func keyStore(isTestBuild: Bool) -> HistoryKeyStore {
        isTestBuild ? HistoryKeyStore(service: testKeychainService) : HistoryKeyStore()
    }
}

/// Where the history key lives: one generic password item in the user's Keychain. The service and
/// account names carry no version number, so the same key is found after every app update.
struct HistoryKeyStore {
    static let service = "com.echoapps.echolena"
    static let account = "EchoLenaHistoryKeyV1"

    enum Lookup: Equatable {
        case found(Data)
        case missing
        case failed(OSStatus)
    }

    let service: String
    let account: String

    init(service: String = HistoryKeyStore.service, account: String = HistoryKeyStore.account) {
        self.service = service
        self.account = account
    }

    private var baseQuery: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
    }

    func lookup() -> Lookup {
        var query = baseQuery
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, data.count == HistoryVault.keyByteCount else {
                return .failed(errSecDecode)
            }
            return .found(data)
        case errSecItemNotFound:
            return .missing
        default:
            return .failed(status)
        }
    }

    /// Adds a new key. Only called when the Keychain says the item doesn't exist; any other error
    /// is reported unchanged so the caller can leave the saved history alone.
    func create() -> Lookup {
        let key = HistoryVault.newKey()
        var attributes = baseQuery
        attributes[kSecValueData] = key
        attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        switch status {
        case errSecSuccess:
            return .found(key)
        case errSecDuplicateItem:
            return lookup()
        default:
            return .failed(status)
        }
    }

    /// The key, made once if it doesn't exist yet. A locked or refused Keychain is reported as is.
    func resolve() -> Lookup {
        switch lookup() {
        case .missing: return create()
        case let result: return result
        }
    }

    func remove() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

/// Whether the history key can be used right now.
enum HistoryKeyState: Equatable {
    case available(Data)
    case unavailable

    init(_ lookup: HistoryKeyStore.Lookup) {
        switch lookup {
        case .found(let key): self = .available(key)
        case .missing, .failed: self = .unavailable
        }
    }
}

/// What is saved in the preferences file: the history, and copies kept aside when one can't be read.
struct SavedHistory: Equatable {
    static let legacyKey = "EchoLenaHistoryV1"
    static let encryptedKey = "EchoLenaHistoryV2"
    /// Copies of history that couldn't be read, oldest first. Nothing ever replaces one.
    static let backupsKey = "EchoLenaHistoryBackupsV1"

    var legacyPlainText: Data?
    var encrypted: Data?
    var backups: [Data]

    static func load(from defaults: UserDefaults) -> SavedHistory {
        SavedHistory(
            legacyPlainText: defaults.data(forKey: legacyKey),
            encrypted: defaults.data(forKey: encryptedKey),
            backups: defaults.array(forKey: backupsKey) as? [Data] ?? []
        )
    }

    /// The key state the planner works from. A missing key is made first, the one Keychain answer
    /// that allows it; any other error leaves the key and the saved history alone.
    static func keyState(from store: HistoryKeyStore = HistoryKeyStore()) -> HistoryKeyState {
        HistoryKeyState(store.resolve())
    }

    /// Applies a plan's changes in order. A backup is appended to the list already on disk, so an
    /// earlier backup is never replaced. A migration writes the sealed copy, reads it back and
    /// only removes the plain text when every item and field matches.
    static func apply(_ changes: [HistoryStorageChange], to defaults: UserDefaults, key: Data? = nil) {
        for change in changes {
            switch change {
            case .migrate(let legacy, let sealed):
                guard let key else { continue }
                defaults.set(sealed, forKey: encryptedKey)
                guard let stored = defaults.data(forKey: encryptedKey),
                      stored == sealed,
                      let opened = try? HistoryVault.open(stored, using: key),
                      opened == legacy,
                      HistoryVault.sameItems(legacy, opened) else {
                    // The unverified copy must not win on the next launch.
                    defaults.removeObject(forKey: encryptedKey)
                    continue
                }
                defaults.removeObject(forKey: legacyKey)
            case .removeEncrypted:
                defaults.removeObject(forKey: encryptedKey)
            case .removeLegacy:
                defaults.removeObject(forKey: legacyKey)
            case .appendBackup(let data):
                var backups = defaults.array(forKey: backupsKey) as? [Data] ?? []
                backups.append(data)
                defaults.set(backups, forKey: backupsKey)
            }
        }
    }
}

/// A change to make to the saved history, applied in order.
enum HistoryStorageChange: Equatable {
    /// Save the sealed copy, read it back, and remove the plain text only if it matches.
    case migrate(legacy: Data, sealed: Data)
    case removeEncrypted
    case removeLegacy
    case appendBackup(Data)
}

/// What to show at launch and what to change on disk.
struct HistoryLoadPlan: Equatable {
    /// The plain-text history JSON to load; nil for an empty shelf.
    var history: Data?
    var changes: [HistoryStorageChange]
    /// True when the saved history couldn't be read safely, so this run must not save over it.
    var savingBlocked: Bool
}

extension HistoryVault {
    /// Decides what to do with what is saved at launch. It only reads: the caller applies
    /// `changes` in order.
    ///
    /// - A readable encrypted history wins; a leftover plain-text copy is removed only when it
    ///   holds the same items.
    /// - Anything that can't be read is copied into the backups list first. Damaged data is then
    ///   removed so the app can save again.
    /// - An envelope from a newer EchoLena is left alone and saving is blocked, so an older
    ///   version can't destroy a history it doesn't understand.
    /// - With the key unavailable (Keychain locked, refused or another error) nothing is changed
    ///   or saved: the app shows whatever plain text is there and tries again on the next launch.
    static func planLoad(saved: SavedHistory, key: HistoryKeyState) -> HistoryLoadPlan {
        guard case .available(let keyData) = key else {
            return HistoryLoadPlan(history: readableHistory(saved.legacyPlainText), changes: [], savingBlocked: true)
        }

        if let encrypted = saved.encrypted,
           let version = envelopeFormatVersion(of: encrypted), version > formatVersion {
            return HistoryLoadPlan(history: readableHistory(saved.legacyPlainText), changes: [], savingBlocked: true)
        }

        var changes: [HistoryStorageChange] = []
        var history: Data?

        if let encrypted = saved.encrypted {
            if let plain = try? open(encrypted, using: keyData),
               (try? ClipboardHistory.decode(data: plain)) != nil {
                history = plain
                if let legacy = saved.legacyPlainText, sameItems(legacy, plain) {
                    changes.append(.removeLegacy)
                }
            } else {
                changes += [.appendBackup(encrypted), .removeEncrypted]
            }
        }

        if history == nil, let legacy = saved.legacyPlainText {
            if let items = try? ClipboardHistory.decode(data: legacy) {
                history = legacy
                // The plain text stays unless the sealed copy can be read back exactly.
                if let sealed = try? seal(legacy, using: keyData),
                   let opened = try? open(sealed, using: keyData),
                   opened == legacy,
                   let openedItems = try? ClipboardHistory.decode(data: opened),
                   openedItems.entries == items.entries {
                    changes.append(.migrate(legacy: legacy, sealed: sealed))
                }
            } else {
                changes += [.appendBackup(legacy), .removeLegacy]
            }
        }

        return HistoryLoadPlan(history: history, changes: changes, savingBlocked: false)
    }

    private static func readableHistory(_ data: Data?) -> Data? {
        guard let data, (try? ClipboardHistory.decode(data: data)) != nil else { return nil }
        return data
    }

    static func sameItems(_ first: Data, _ second: Data) -> Bool {
        guard let a = try? ClipboardHistory.decode(data: first),
              let b = try? ClipboardHistory.decode(data: second) else { return false }
        return a.entries == b.entries
    }
}
