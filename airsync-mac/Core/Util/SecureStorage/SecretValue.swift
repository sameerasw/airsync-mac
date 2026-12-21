import Foundation

/// Pairing secrets (the encryption key, the BLE auth token): kept in the Keychain, and moved there from
/// UserDefaults the first time they are read. A value stays in UserDefaults if the Keychain will not take it.
enum SecretValue {
    static func read(_ key: String) -> String? {
        if let value = KeychainStorage.string(for: key) { return value }
        guard let legacy = UserDefaults.standard.string(forKey: key) else { return nil }
        write(legacy, for: key)
        return legacy
    }

    static func write(_ value: String, for key: String) {
        KeychainStorage.set(value, for: key)
        if KeychainStorage.string(for: key) == value {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(value, forKey: key)
        }
    }

    static func remove(_ key: String) {
        KeychainStorage.remove(for: key)
        UserDefaults.standard.removeObject(forKey: key)
    }
}
