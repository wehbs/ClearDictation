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

/// Shared on-device Keychain storage for credentials across
/// `ClearDictation` and `ClearDictationKeyboard`.
public final class SharedKeychain: Sendable {
    public static let shared = SharedKeychain()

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
        self.init(service: service, accessGroup: accessGroup, account: "openai")
    }

    init(service: String, accessGroup: String? = nil, account: String) {
        self.account = account
        self.service = service
        let resolved = Self.resolveAccessGroup(explicit: accessGroup)
        self.accessGroup = resolved
        self.stateLock = OSAllocatedUnfairLock(initialState: LockState(useAccessGroup: resolved != nil))
    }

    public func loadOpenAIAPIKey() -> String? { loadValue() }

    func loadValue() -> String? { try? readValue() }

    // Preserve read errors for callers that will write back a modified collection.
    func readValue() throws -> String? {
        try stateLock.withLock { state in
            if state.useAccessGroup {
                let (value, status) = copyMatching(includeAccessGroup: true)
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
            let (fallbackValue, fallbackStatus) = copyMatching(includeAccessGroup: false)
            if fallbackStatus == errSecItemNotFound { return nil }
            guard fallbackStatus == errSecSuccess else { throw SharedKeychainError.unexpectedStatus(fallbackStatus) }
            return fallbackValue
        }
    }

    public func hasOpenAIAPIKey() -> Bool {
        guard let key = loadOpenAIAPIKey() else { return false }
        return !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func saveOpenAIAPIKey(_ rawValue: String) throws { try saveValue(rawValue) }

    func saveValue(_ rawValue: String) throws {
        try stateLock.withLock { state in
            let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                try deleteUnlocked(useAccessGroup: &state.useAccessGroup)
                return
            }

            let data = Data(trimmed.utf8)
            if state.useAccessGroup {
                let status = upsert(data: data, includeAccessGroup: true)
                if status == errSecSuccess {
                    return
                }
                if status == errSecMissingEntitlement {
                    state.useAccessGroup = false
                } else {
                    throw SharedKeychainError.unexpectedStatus(status)
                }
            }

            let fallbackStatus = upsert(data: data, includeAccessGroup: false)
            guard fallbackStatus == errSecSuccess else {
                throw SharedKeychainError.unexpectedStatus(fallbackStatus)
            }
        }
    }

    public func deleteOpenAIAPIKey() throws { try deleteValue() }

    func deleteValue() throws {
        try stateLock.withLock { state in
            try deleteUnlocked(useAccessGroup: &state.useAccessGroup)
        }
    }

    // MARK: - Private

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

    private func baseQuery(includeAccessGroup: Bool) -> [String: Any] {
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

    private func copyMatching(includeAccessGroup: Bool) -> (String?, OSStatus) {
        var query = baseQuery(includeAccessGroup: includeAccessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return (nil, status)
        }
        return (String(data: data, encoding: .utf8), status)
    }

    private func upsert(data: Data, includeAccessGroup: Bool) -> OSStatus {
        let searchQuery = baseQuery(includeAccessGroup: includeAccessGroup)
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

    private func deleteUnlocked(useAccessGroup: inout Bool) throws {
        if useAccessGroup {
            let status = SecItemDelete(baseQuery(includeAccessGroup: true) as CFDictionary)
            if status == errSecSuccess || status == errSecItemNotFound {
                return
            }
            if status == errSecMissingEntitlement {
                useAccessGroup = false
            } else {
                throw SharedKeychainError.unexpectedStatus(status)
            }
        }

        let fallbackStatus = SecItemDelete(baseQuery(includeAccessGroup: false) as CFDictionary)
        guard fallbackStatus == errSecSuccess || fallbackStatus == errSecItemNotFound else {
            throw SharedKeychainError.unexpectedStatus(fallbackStatus)
        }
    }
}
