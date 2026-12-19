import Foundation
import os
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

/// Shared on-device Keychain storage for credentials (ChatGPT sessions and optional BYOK
/// OpenAI/Gemini API keys) across `ClearDictation` and `ClearDictationKeyboard`.
public final class SharedKeychain: Sendable {
    public static let shared = SharedKeychain()

    private static let openAIAccount = "openai"
    private static let geminiAccount = "gemini"

    private let account: String

    private struct LockState {
        var useAccessGroup: Bool
    }

    private let service: String
    private let accessGroup: String?
    /// Tracks whether `accessGroup` should be included; flipped to `false` once `errSecMissingEntitlement`
    /// is observed so unsigned simulator/SwiftPM test builds avoid doubled Keychain IPCs.
    private let stateLock: OSAllocatedUnfairLock<LockState>

    public convenience init(service: String = ClearDictationConstants.keychainService, accessGroup: String? = nil) {
        self.init(service: service, accessGroup: accessGroup, account: Self.openAIAccount)
    }

    init(service: String, accessGroup: String? = nil, account: String) {
        self.account = account
        self.service = service
        let resolved = Self.resolveAccessGroup(explicit: accessGroup)
        self.accessGroup = resolved
        self.stateLock = OSAllocatedUnfairLock(initialState: LockState(useAccessGroup: resolved != nil))
    }

    public func loadOpenAIAPIKey() -> String? {
        loadKey(forAccount: Self.openAIAccount)
    }

    public func hasOpenAIAPIKey() -> Bool {
        hasKey(forAccount: Self.openAIAccount)
    }

    public func saveOpenAIAPIKey(_ rawValue: String) throws {
        try saveKey(rawValue, forAccount: Self.openAIAccount)
    }

    public func deleteOpenAIAPIKey() throws {
        try deleteKey(forAccount: Self.openAIAccount)
    }

    public func loadGeminiAPIKey() -> String? {
        loadKey(forAccount: Self.geminiAccount)
    }

    public func hasGeminiAPIKey() -> Bool {
        hasKey(forAccount: Self.geminiAccount)
    }

    public func saveGeminiAPIKey(_ rawValue: String) throws {
        try saveKey(rawValue, forAccount: Self.geminiAccount)
    }

    public func deleteGeminiAPIKey() throws {
        try deleteKey(forAccount: Self.geminiAccount)
    }

    func loadValue() -> String? {
        try? readValue()
    }

    // Preserve read errors for callers that will write back a modified collection.
    func readValue() throws -> String? {
        try readKey(forAccount: account)
    }

    func saveValue(_ rawValue: String) throws {
        try saveKey(rawValue, forAccount: account)
    }

    func deleteValue() throws {
        try deleteKey(forAccount: account)
    }

    // MARK: - Private

    private func loadKey(forAccount account: String) -> String? {
        try? readKey(forAccount: account)
    }

    private func readKey(forAccount account: String) throws -> String? {
        try stateLock.withLock { state in
            if state.useAccessGroup {
                let (value, status) = copyMatching(account: account, includeAccessGroup: true)
                if status == errSecSuccess {
                    return value
                }
                if status == errSecItemNotFound {
                    return nil
                }
                if status == errSecMissingEntitlement {
                    state.useAccessGroup = false
                } else {
                    throw SharedKeychainError.unexpectedStatus(status)
                }
            }
            let (fallbackValue, fallbackStatus) = copyMatching(account: account, includeAccessGroup: false)
            if fallbackStatus == errSecItemNotFound { return nil }
            guard fallbackStatus == errSecSuccess else { throw SharedKeychainError.unexpectedStatus(fallbackStatus) }
            return fallbackValue
        }
    }

    private func hasKey(forAccount account: String) -> Bool {
        guard let key = loadKey(forAccount: account) else { return false }
        return !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func saveKey(_ rawValue: String, forAccount account: String) throws {
        try stateLock.withLock { state in
            let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                try deleteUnlocked(account: account, useAccessGroup: &state.useAccessGroup)
                return
            }

            let data = Data(trimmed.utf8)
            if state.useAccessGroup {
                let status = upsert(data: data, account: account, includeAccessGroup: true)
                if status == errSecSuccess {
                    return
                }
                if status == errSecMissingEntitlement {
                    state.useAccessGroup = false
                } else {
                    throw SharedKeychainError.unexpectedStatus(status)
                }
            }

            let fallbackStatus = upsert(data: data, account: account, includeAccessGroup: false)
            guard fallbackStatus == errSecSuccess else {
                throw SharedKeychainError.unexpectedStatus(fallbackStatus)
            }
        }
    }

    private func deleteKey(forAccount account: String) throws {
        try stateLock.withLock { state in
            try deleteUnlocked(account: account, useAccessGroup: &state.useAccessGroup)
        }
    }

    private static func resolveAccessGroup(explicit: String?) -> String? {
        if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        guard let prefix = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String else {
            return nil
        }
        let cleaned = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !cleaned.contains("$(") else { return nil }
        return "\(cleaned)\(ClearDictationConstants.keychainAccessGroupSuffix)"
    }

    private func baseQuery(account: String, includeAccessGroup: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if includeAccessGroup, let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private func copyMatching(account: String, includeAccessGroup: Bool) -> (String?, OSStatus) {
        var query = baseQuery(account: account, includeAccessGroup: includeAccessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return (nil, status)
        }
        return (String(data: data, encoding: .utf8), status)
    }

    private func upsert(data: Data, account: String, includeAccessGroup: Bool) -> OSStatus {
        let searchQuery = baseQuery(account: account, includeAccessGroup: includeAccessGroup)
        var updateAttributes: [String: Any] = [
            kSecValueData as String: data,
        ]
        #if os(iOS)
        updateAttributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif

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
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            // Cross-process race (app + keyboard): update the item inserted concurrently.
            return SecItemUpdate(searchQuery as CFDictionary, updateAttributes as CFDictionary)
        }
        return addStatus
    }

    private func deleteUnlocked(account: String, useAccessGroup: inout Bool) throws {
        if useAccessGroup {
            let status = SecItemDelete(baseQuery(account: account, includeAccessGroup: true) as CFDictionary)
            if status == errSecSuccess || status == errSecItemNotFound {
                return
            }
            if status == errSecMissingEntitlement {
                useAccessGroup = false
            } else {
                throw SharedKeychainError.unexpectedStatus(status)
            }
        }

        let fallbackStatus = SecItemDelete(baseQuery(account: account, includeAccessGroup: false) as CFDictionary)
        guard fallbackStatus == errSecSuccess || fallbackStatus == errSecItemNotFound else {
            throw SharedKeychainError.unexpectedStatus(fallbackStatus)
        }
    }
}
