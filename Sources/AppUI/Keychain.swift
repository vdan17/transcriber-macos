import Foundation
import Security
import Core

struct KeychainError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? {
        let text = SecCopyErrorMessageString(status, nil) as String? ?? loc("code \(status)", "код \(status)")
        return loc("Could not access the Keychain: \(text)", "Не удалось обратиться к Связке ключей: \(text)")
    }
}

enum KeyReadResult: Equatable {
    case found(String)
    case notFound
    /// The user said "no" to (or failed) the macOS password prompt.
    case denied
    case failure(OSStatus)
}

struct KeychainAccessError: LocalizedError {
    let result: KeyReadResult
    var errorDescription: String? {
        switch result {
        case .failure(let code):
            return loc("Could not read the key from the Keychain (code \(code)).", "Не удалось прочитать ключ из Связки ключей (код \(code)).")
        default:
            return loc("No access to the key in the Keychain. Click “Always Allow” when macOS asks for the password.", "Нет доступа к ключу в Связке ключей. Нажмите «Всегда разрешать», когда macOS спросит пароль.")
        }
    }
}

/// API keys live in the macOS Keychain: class generic password, service "local.transcriber.app",
/// account = provider raw value.
enum KeychainStore {
    static let service = "local.transcriber.app"

    private static func query(_ provider: ProviderID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: provider.rawValue]
    }

    /// Cheap check that does not read the secret itself (so it never triggers a password prompt).
    static func exists(_ provider: ProviderID) -> Bool {
        var q = query(provider)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess
    }

    /// Reads the key. May block while macOS shows a password prompt: call it off the main thread.
    static func read(_ provider: ProviderID) -> KeyReadResult {
        var q = query(provider)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        switch status {
        case errSecSuccess:
            guard let data = out as? Data, let s = String(data: data, encoding: .utf8) else { return .notFound }
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? .notFound : .found(trimmed)
        case errSecItemNotFound:
            return .notFound
        case errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed:
            return .denied
        default:
            return .failure(status)
        }
    }

    static func save(_ key: String, for provider: ProviderID) throws {
        let data = Data(key.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        let update = SecItemUpdate(query(provider) as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError(status: update) }
        var add = query(provider)
        add[kSecValueData as String] = data
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    static func delete(_ provider: ProviderID) throws {
        let status = SecItemDelete(query(provider) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

/// Observable "is there a key" state, shared by the main window banner and the Settings window.
/// Also remembers the last 4 characters of each saved key, so Settings can show "····abcd"
/// without reading the secret (which could bring up a password prompt).
@MainActor
final class KeyStatus: ObservableObject {
    static let shared = KeyStatus()

    @Published private(set) var saved: [ProviderID: Bool] = [:]
    @Published private(set) var tails: [ProviderID: String] = [:]

    init() {
        refresh()
        for p in ProviderID.allCases {
            if let t = UserDefaults.standard.string(forKey: Self.tailKey(p)) { tails[p] = t }
        }
    }

    private static func tailKey(_ p: ProviderID) -> String { "keyTail.\(p.rawValue)" }

    func refresh() {
        for p in ProviderID.allCases { saved[p] = KeychainStore.exists(p) }
    }

    func hasKey(_ p: ProviderID) -> Bool { saved[p] ?? false }

    /// Last 4 characters of the saved key, if we know them (keys saved by older versions: unknown).
    func tail(_ p: ProviderID) -> String? { hasKey(p) ? tails[p] : nil }

    func save(_ key: String, for p: ProviderID) throws {
        try KeychainStore.save(key, for: p)
        let tail = String(key.trimmingCharacters(in: .whitespacesAndNewlines).suffix(4))
        UserDefaults.standard.set(tail, forKey: Self.tailKey(p))
        tails[p] = tail
        refresh()
    }

    func remove(_ p: ProviderID) throws {
        try KeychainStore.delete(p)
        UserDefaults.standard.removeObject(forKey: Self.tailKey(p))
        tails[p] = nil
        refresh()
    }
}
