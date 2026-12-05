import Foundation
import Security

enum KeychainStore {
    private static let service = "com.samsungremote.du8000.token"
    private static let fallbackPrefix = "samsung_remote_token_fallback_"

    static func saveToken(_ token: String, for key: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !key.isEmpty, let data = trimmed.data(using: .utf8) else { return }

        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: key
        ]

        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            UserDefaults.standard.set(trimmed, forKey: fallbackPrefix + key)
            return
        }

        if updateStatus == errSecItemNotFound {
            var insertQuery = baseQuery
            insertQuery[kSecValueData] = data
            insertQuery[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            _ = SecItemAdd(insertQuery as CFDictionary, nil)
        }

        // Keep a synchronized local fallback for unsigned/sideloaded IPA environments.
        UserDefaults.standard.set(trimmed, forKey: fallbackPrefix + key)
    }

    static func saveToken(_ token: String, for device: TVDevice) {
        saveToken(token, for: device.id.uuidString)
        if let tvUUID = device.tvUUID, !tvUUID.isEmpty {
            saveToken(token, for: "uuid_" + tvUUID)
        }
        saveToken(token, for: "ip_" + device.ipAddress)
    }

    static func loadToken(for key: String) -> String? {
        guard !key.isEmpty else { return nil }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: key,
            kSecReturnData: kCFBooleanTrue as Any,
            kSecMatchLimit: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess,
           let data = item as? Data,
           let token = String(data: data, encoding: .utf8),
           !token.isEmpty {
            return token
        }

        return UserDefaults.standard.string(forKey: fallbackPrefix + key)
    }

    static func loadToken(for device: TVDevice) -> String? {
        if let token = loadToken(for: device.id.uuidString), !token.isEmpty {
            return token
        }
        if let tvUUID = device.tvUUID, !tvUUID.isEmpty,
           let token = loadToken(for: "uuid_" + tvUUID), !token.isEmpty {
            return token
        }
        return loadToken(for: "ip_" + device.ipAddress)
    }

    static func deleteToken(for key: String) {
        guard !key.isEmpty else { return }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: key
        ]
        SecItemDelete(query as CFDictionary)
        UserDefaults.standard.removeObject(forKey: fallbackPrefix + key)
    }

    static func deleteToken(for device: TVDevice) {
        deleteToken(for: device.id.uuidString)
        if let tvUUID = device.tvUUID, !tvUUID.isEmpty {
            deleteToken(for: "uuid_" + tvUUID)
        }
        deleteToken(for: "ip_" + device.ipAddress)
    }
}
