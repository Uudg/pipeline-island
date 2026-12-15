import Foundation
import Security

/// GitLab tokens are scoped to a validated API origin.
public enum Keychain {
    private static let service = "com.pipelineisland.app"
    // Older builds stored all tokens under a single account, even for custom hosts.
    private static let legacyAccount = "gitlab.com"
    private static let legacyServices = [service, "com.dan.pipeline-island"]

    public enum KeychainError: Error, LocalizedError, Sendable {
        case decodingFailed
        case readFailed(OSStatus)
        case writeFailed(OSStatus)
        case deleteFailed(OSStatus)

        public var errorDescription: String? {
            switch self {
            case .decodingFailed:
                return "The Keychain token could not be decoded as UTF-8."
            case .readFailed(let status):
                return "Keychain read failed (OSStatus \(status))."
            case .writeFailed(let status):
                return "Keychain write failed (OSStatus \(status))."
            case .deleteFailed(let status):
                return "Keychain delete failed (OSStatus \(status))."
            }
        }
    }

    public static func load(for host: GitLabHost) throws -> String? {
        try load(service: service, account: host.origin)
    }

    public static func store(_ token: String, for host: GitLabHost) throws {
        let attributes = [kSecValueData as String: Data(token.utf8)]
        // Signed builds can use the data-protection keychain. Ad-hoc builds fall
        // back to the file-based keychain when signing entitlements are missing.
        for dataProtection in [true, false] {
            let query = baseQuery(service: service, account: host.origin, dataProtection: dataProtection)
            let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            switch updateStatus {
            case errSecSuccess:
                return
            case errSecMissingEntitlement where dataProtection:
                continue
            case errSecItemNotFound:
                break
            default:
                throw KeychainError.writeFailed(updateStatus)
            }

            var item = query
            item[kSecValueData as String] = attributes[kSecValueData as String]
            if dataProtection {
                item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            }
            var status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            }
            if status == errSecMissingEntitlement && dataProtection { continue }
            guard status == errSecSuccess else { throw KeychainError.writeFailed(status) }
            return
        }
    }

    public static func delete(for host: GitLabHost) throws {
        try delete(services: [service], account: host.origin)
    }

    /// Returns an unscoped token for an explicitly confirmed import.
    public static func loadLegacy() throws -> String? {
        for service in legacyServices {
            if let token = try load(service: service, account: legacyAccount) {
                return token
            }
        }
        return nil
    }

    public static func deleteLegacy() throws {
        try delete(services: legacyServices, account: legacyAccount)
    }

    private static func baseQuery(service: String, account: String, dataProtection: Bool) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: dataProtection,
        ]
    }

    private static func load(service: String, account: String) throws -> String? {
        for dataProtection in [true, false] {
            var query = baseQuery(service: service, account: account, dataProtection: dataProtection)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne

            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound || (dataProtection && status == errSecMissingEntitlement) { continue }
            guard status == errSecSuccess else { throw KeychainError.readFailed(status) }
            guard let data = result as? Data, let token = String(data: data, encoding: .utf8) else {
                throw KeychainError.decodingFailed
            }
            return token
        }
        return nil
    }

    private static func delete(services: [String], account: String) throws {
        var failure: OSStatus?
        for service in services {
            for dataProtection in [true, false] {
                let query = baseQuery(service: service, account: account, dataProtection: dataProtection)
                let status = SecItemDelete(query as CFDictionary)
                if status == errSecSuccess || status == errSecItemNotFound
                    || (dataProtection && status == errSecMissingEntitlement) { continue }
                failure = failure ?? status
            }
        }
        if let failure { throw KeychainError.deleteFailed(failure) }
    }
}
