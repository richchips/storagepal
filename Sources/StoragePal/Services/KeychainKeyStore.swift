import CryptoKit
import Foundation
import Security

enum KeychainKeyError: LocalizedError, Equatable {
    case notFound
    case accessDenied(OSStatus)
    case corrupted
    case keyMissingForExistingData
    case saveFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .notFound:
            "No encryption key was found in your Keychain."
        case .accessDenied(let status):
            "macOS didn't let Storage Pal read its encryption key (error \(status)). If a Keychain prompt appeared, choose Always Allow and try again. Nothing was changed."
        case .corrupted:
            "The encryption key in your Keychain is damaged, so your encrypted files were left untouched."
        case .keyMissingForExistingData:
            "The key for your existing encrypted files isn't in this Mac's Keychain, so they can't be opened. Storage Pal won't replace it with a new key, so nothing is overwritten. If you moved to a new Mac, use the old Mac to export these files."
        case .saveFailed(let status):
            "Storage Pal couldn't save a new encryption key to your Keychain (error \(status)), so nothing was encrypted with it."
        }
    }
}

/// Loads and creates 256-bit symmetric keys in the login Keychain.
///
/// The rule that keeps encrypted data recoverable: a new key is only created when no
/// existing ciphertext depends on the old one, and a new key is only used once it has been
/// saved. Any other Keychain failure is reported to the caller, never papered over with a
/// throwaway key.
struct KeychainKeyStore: Sendable {
    let service: String
    let account: String

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    func loadKey() -> Result<SymmetricKey, KeychainKeyError> {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, data.count == 32 else { return .failure(.corrupted) }
            return .success(SymmetricKey(data: data))
        case errSecItemNotFound:
            return .failure(.notFound)
        default:
            return .failure(.accessDenied(status))
        }
    }

    /// Returns the saved key, or creates and saves one only when doing so can't strand data.
    func loadOrCreateKey(hasExistingCiphertext: Bool) -> Result<SymmetricKey, KeychainKeyError> {
        switch loadKey() {
        case .success(let key):
            return .success(key)
        case .failure(let error):
            guard Self.mayCreateKey(after: error, hasExistingCiphertext: hasExistingCiphertext) else {
                return .failure(error == .notFound ? .keyMissingForExistingData : error)
            }

            let key = SymmetricKey(size: .bits256)
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

            let status = SecItemAdd(addQuery as CFDictionary, nil)
            guard status == errSecSuccess else { return .failure(.saveFailed(status)) }
            return .success(key)
        }
    }

    /// A new key may only replace a key that has never existed, and only when nothing was
    /// encrypted with a previous one. Access errors, damage or prompts never qualify.
    static func mayCreateKey(after error: KeychainKeyError, hasExistingCiphertext: Bool) -> Bool {
        error == .notFound && !hasExistingCiphertext
    }
}
