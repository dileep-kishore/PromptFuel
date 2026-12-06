import Foundation
#if canImport(Security)
import LocalAuthentication
import Security

public enum BillingCredentials {
    static let service = "io.github.dileep-kishore.PromptFuel.billing.v1"
    private enum KeychainAccess { case idle, silent, interactive }
    private static let keychainLock = NSCondition()
    private static var keychainAccess = KeychainAccess.idle

    public static func save(_ key: String, for provider: BillingID) throws {
        let secret = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValid(secret) else {
            throw SourceFailure.unavailable("Enter a valid API credential without spaces or control characters.")
        }
        try withoutInteraction {
            let selector = query(provider)
            let data = Data(secret.utf8)
            var insert = selector
            insert[kSecValueData as String] = data
            insert[kSecAttrLabel as String] = "PromptFuel · " + provider.label
            let status = SecItemAdd(insert as CFDictionary, nil)
            if status == errSecDuplicateItem {
                // Legacy Keychain ACLs can allow a write to an item this build cannot read.
                guard try readData(provider) != nil else {
                    throw SourceFailure.unavailable("The saved key changed during setup. Try saving again.")
                }
                try check(SecItemUpdate(selector as CFDictionary, [kSecValueData as String: data] as CFDictionary))
            } else {
                try check(status)
            }
            guard try readData(provider) == data else {
                throw SourceFailure.unavailable("PromptFuel could not verify the saved key. Check its access in Keychain Access.")
            }
        }
    }

    public static func remove(_ provider: BillingID) throws {
        try withoutInteraction {
            let status = SecItemDelete(query(provider) as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
        }
    }

    static func load(_ provider: BillingID) throws -> String? {
        try withoutInteraction {
            guard let data = try readData(provider) else { return nil }
            guard let value = String(data: data, encoding: .utf8), isValid(value) else {
                throw SourceFailure.identityChanged("Saved billing credential is invalid. Replace it in API settings.")
            }
            return value
        }
    }

    private static func readData(_ provider: BillingID) throws -> Data? {
        var selector = query(provider)
        selector[kSecMatchLimit as String] = kSecMatchLimitOne
        selector[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(selector as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        if status == errSecAuthFailed || status == errSecInteractionNotAllowed {
            throw SourceFailure.unavailable("Unlock your login keychain. If PromptFuel was rebuilt, check access for ‘PromptFuel · " + provider.label + "’ in Keychain Access.")
        }
        try check(status)
        guard let data = result as? Data else {
            throw SourceFailure.unavailable("Keychain returned an unreadable billing item.")
        }
        return data
    }

    static func query(_ provider: BillingID) -> [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecAttrAccount as String: provider.rawValue, kSecUseAuthenticationContext as String: context]
    }

    // Legacy file-keychain ACLs can still prompt even with a noninteractive LAContext.
    static func withoutInteraction<T>(_ operation: () throws -> T) throws -> T {
        try withInteraction(false, operation)
    }

    static func withInteraction<T>(_ allowed: Bool, _ operation: () throws -> T) throws -> T {
        keychainLock.lock()
        while keychainAccess == .silent { keychainLock.wait() }
        guard keychainAccess == .idle else {
            keychainLock.unlock()
            throw SourceFailure.credentialBusy
        }
        keychainAccess = allowed ? .interactive : .silent
        keychainLock.unlock()
        defer {
            keychainLock.lock()
            keychainAccess = .idle
            keychainLock.broadcast()
            keychainLock.unlock()
        }
        var previous = DarwinBoolean(false)
        try check(SecKeychainGetUserInteractionAllowed(&previous))
        try check(SecKeychainSetUserInteractionAllowed(allowed))
        defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return try operation()
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw SourceFailure.unavailable("PromptFuel could not access its billing item in Keychain (\(status)). Check your login keychain and saved credential.")
        }
    }
}
#endif

extension BillingCredentials {
    static func isValid(_ key: String) -> Bool {
        (1...4096).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }
}
