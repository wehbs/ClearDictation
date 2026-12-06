import Foundation
import Security

public enum SharedKeychainError: LocalizedError, Equatable, Sendable {
    case unexpectedStatus(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "Keychain error (\(status)): \(message)"
            }
            return "Keychain error (\(status))."
        }
    }
}

public final class SharedKeychain: Sendable {
    public static let shared = SharedKeychain()

    private enum Account: String {
        case groq
        case openAI = "openai"
        case anthropic
        case gemini
    }

    private let service: String
    private let accessGroup: String?

    public init(service: String = ClearDictationConstants.keychainService, accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = Self.resolveAccessGroup(explicit: accessGroup)
    }

    public func loadKeys() -> APIKeys {
        APIKeys(
            groq: loadValue(for: .groq) ?? "",
            openAI: loadValue(for: .openAI) ?? "",
            anthropic: loadValue(for: .anthropic) ?? "",
            gemini: loadValue(for: .gemini) ?? ""
        )
    }

    public func saveKeys(_ keys: APIKeys) throws {
        try saveValue(keys.groq, for: .groq)
        try saveValue(keys.openAI, for: .openAI)
        try saveValue(keys.anthropic, for: .anthropic)
        try saveValue(keys.gemini, for: .gemini)
    }

    // MARK: - Private Helpers

    private static func resolveAccessGroup(explicit: String?) -> String? {
        if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }

        if let infoGroup = Bundle.main.object(forInfoDictionaryKey: "KeychainAccessGroup") as? String {
            let trimmed = infoGroup.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !trimmed.contains("$(") {
                return trimmed
            }
        }

        if let prefix = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String {
            let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !trimmed.contains("$(") {
                return "\(trimmed)wehbellc.ClearDictation"
            }
        }

        #if os(iOS)
        return "2JRPLKN666.wehbellc.ClearDictation"
        #else
        return nil
        #endif
    }

    private func baseQuery(for account: Account, includeAccessGroup: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.rawValue,
        ]
        if includeAccessGroup, let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private func loadValue(for account: Account) -> String? {
        if accessGroup != nil {
            let (value, status) = copyMatching(for: account, includeAccessGroup: true)
            if status == errSecSuccess {
                return value
            }
            if status != errSecMissingEntitlement {
                return nil
            }
        }
        let (fallbackValue, fallbackStatus) = copyMatching(for: account, includeAccessGroup: false)
        return fallbackStatus == errSecSuccess ? fallbackValue : nil
    }

    private func copyMatching(for account: Account, includeAccessGroup: Bool) -> (String?, OSStatus) {
        var query = baseQuery(for: account, includeAccessGroup: includeAccessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return (nil, status)
        }
        return (String(data: data, encoding: .utf8), status)
    }

    private func saveValue(_ rawValue: String, for account: Account) throws {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try deleteValue(for: account)
            return
        }

        let data = Data(trimmed.utf8)

        if accessGroup != nil {
            let status = upsert(data: data, for: account, includeAccessGroup: true)
            if status == errSecSuccess {
                return
            }
            if status != errSecMissingEntitlement {
                throw SharedKeychainError.unexpectedStatus(status)
            }
        }

        let fallbackStatus = upsert(data: data, for: account, includeAccessGroup: false)
        guard fallbackStatus == errSecSuccess else {
            throw SharedKeychainError.unexpectedStatus(fallbackStatus)
        }
    }

    private func upsert(data: Data, for account: Account, includeAccessGroup: Bool) -> OSStatus {
        let searchQuery = baseQuery(for: account, includeAccessGroup: includeAccessGroup)
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
        ]

        let updateStatus = SecItemUpdate(searchQuery as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return errSecSuccess
        }
        if updateStatus != errSecItemNotFound {
            return updateStatus
        }

        var addQuery = searchQuery
        addQuery[kSecValueData as String] = data
        #if os(iOS)
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        #endif
        return SecItemAdd(addQuery as CFDictionary, nil)
    }

    private func deleteValue(for account: Account) throws {
        if accessGroup != nil {
            let status = SecItemDelete(baseQuery(for: account, includeAccessGroup: true) as CFDictionary)
            if status == errSecSuccess || status == errSecItemNotFound {
                return
            }
            if status != errSecMissingEntitlement {
                throw SharedKeychainError.unexpectedStatus(status)
            }
        }

        let fallbackStatus = SecItemDelete(baseQuery(for: account, includeAccessGroup: false) as CFDictionary)
        guard fallbackStatus == errSecSuccess || fallbackStatus == errSecItemNotFound else {
            throw SharedKeychainError.unexpectedStatus(fallbackStatus)
        }
    }
}
