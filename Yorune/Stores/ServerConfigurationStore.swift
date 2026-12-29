import Combine
import Foundation
#if os(iOS)
import Security
#endif

@MainActor
final class ServerConfigurationStore: ObservableObject {
    private enum Keys {
        static let serverURL = "navidrome.serverURL"
        static let fallbackURL = "navidrome.fallbackURL"
        static let username = "navidrome.username"
        static let password = "navidrome.password"
    }

    private let defaults: UserDefaults
    private let usesKeychain: Bool

    @Published private(set) var configuration: ServerConfiguration?

    init(
        defaults: UserDefaults = .standard,
        usesKeychain: Bool? = nil
    ) {
        self.defaults = defaults
#if os(iOS)
        // Only enable Keychain for the real `.standard` defaults; isolated test suites keep in-suite storage.
        self.usesKeychain = usesKeychain ?? (defaults === UserDefaults.standard)
#else
        // macOS uses local Apple Development signing + Sparkle updates without a provisioned
        // Data Protection Keychain; keep credentials in the app sandbox preferences to avoid
        // repeated macOS login Keychain prompts after rebuilds/updates (commit 6d188e6).
        self.usesKeychain = usesKeychain ?? false
#endif
        self.configuration = loadConfiguration()
    }

    func save(_ configuration: ServerConfiguration) throws {
        guard let normalized = configuration.normalized else {
            throw ServerConfigurationError.invalid
        }

        try persistPassword(normalized.password)
        defaults.set(normalized.serverURL, forKey: Keys.serverURL)
        defaults.set(normalized.username, forKey: Keys.username)
        if let fallbackURL = normalized.fallbackURL {
            defaults.set(fallbackURL, forKey: Keys.fallbackURL)
        } else {
            defaults.removeObject(forKey: Keys.fallbackURL)
        }

        self.configuration = normalized
    }

    func clear() {
        defaults.removeObject(forKey: Keys.serverURL)
        defaults.removeObject(forKey: Keys.fallbackURL)
        defaults.removeObject(forKey: Keys.username)
        defaults.removeObject(forKey: Keys.password)
#if os(iOS)
        if usesKeychain {
            IOSCredentialKeychain.delete()
        }
#endif
        self.configuration = nil
    }

    private func loadConfiguration() -> ServerConfiguration? {
        guard let serverURL = defaults.string(forKey: Keys.serverURL),
              let username = defaults.string(forKey: Keys.username) else {
            return nil
        }

        let fallbackURL = defaults.string(forKey: Keys.fallbackURL)
        guard let password = loadPassword() else {
            return nil
        }

        return ServerConfiguration(
            serverURL: serverURL,
            username: username,
            password: password,
            fallbackURL: fallbackURL
        ).normalized
    }

    private func loadPassword() -> String? {
#if os(iOS)
        if usesKeychain {
            if let stored = IOSCredentialKeychain.read() {
                if defaults.object(forKey: Keys.password) != nil {
                    defaults.removeObject(forKey: Keys.password)
                }
                return stored
            }
            // One-time transparent migration from legacy UserDefaults storage into Keychain.
            if let legacy = defaults.string(forKey: Keys.password), !legacy.isEmpty {
                if (try? IOSCredentialKeychain.save(legacy)) != nil {
                    defaults.removeObject(forKey: Keys.password)
                }
                return legacy
            }
            return nil
        }
#endif
        return defaults.string(forKey: Keys.password)
    }

    private func persistPassword(_ password: String) throws {
#if os(iOS)
        if usesKeychain {
            try IOSCredentialKeychain.save(password)
            defaults.removeObject(forKey: Keys.password)
            return
        }
#endif
        defaults.set(password, forKey: Keys.password)
    }
}

#if os(iOS)
private enum IOSCredentialKeychain {
    private static let service = "com.eli.Yorune.iOS.navidrome"
    private static let account = "default"

    static func read() -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecMatchLimit: kSecMatchLimitOne,
            kSecReturnData: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ password: String) throws {
        let data = Data(password.utf8)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var item = query
            item[kSecValueData] = data
            item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw ServerConfigurationError.keychainFailure(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw ServerConfigurationError.keychainFailure(updateStatus)
        }
    }

    static func delete() {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
#endif

enum ServerConfigurationError: Error, LocalizedError {
    case invalid
    case keychainFailure(Int32)

    var errorDescription: String? {
        switch self {
        case .invalid:
            String(localized: "The server address or credentials are invalid.")
        case .keychainFailure:
            String(localized: "Unable to save server credentials securely.")
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .invalid:
            String(localized: "Enter a complete address beginning with http:// or https://.")
        case .keychainFailure:
            String(localized: "Unlock the device and try saving again.")
        }
    }
}
