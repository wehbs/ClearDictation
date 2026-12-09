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

public final class SharedKeychain: Sendable {
    public static let shared = SharedKeychain()

    private enum Account: String {
        case openAI = "openai"
        case anthropic
        case gemini
        case legacyGroq = "groq"
    }

    private struct LockState {
        var useAccessGroup: Bool
        var purgedLegacyGroq: Bool = false
    }

    private let service: String
    private let accessGroup: String?
    /// Tracks whether `accessGroup` should be included; flipped to `false` once `errSecMissingEntitlement`
    /// is observed so unsigned simulator/test builds avoid doubled Keychain IPCs.
    private let stateLock: OSAllocatedUnfairLock<LockState>

    public init(service: String = ClearDictationConstants.keychainService, accessGroup: String? = nil) {
        self.service = service
        let resolved = Self.resolveAccessGroup(explicit: accessGroup)
        self.accessGroup = resolved
        self.stateLock = OSAllocatedUnfairLock(initialState: LockState(useAccessGroup: resolved != nil))
    }

    public func loadKeys() -> APIKeys {
        stateLock.withLock { state in
            purgeLegacyGroqOnce(&state)
            if state.useAccessGroup {
                let (keys, status) = copyAllKeys(includeAccessGroup: true)
                if status == errSecSuccess || status == errSecItemNotFound {
                    return keys
                }
                if status == errSecMissingEntitlement {
                    state.useAccessGroup = false
                } else if status == errSecParam {
                    return loadKeysPerAccount(includeAccessGroup: true, useAccessGroup: &state.useAccessGroup)
                } else {
                    return APIKeys()
                }
            }
            let (fallbackKeys, fallbackStatus) = copyAllKeys(includeAccessGroup: false)
            if fallbackStatus == errSecSuccess || fallbackStatus == errSecItemNotFound {
                return fallbackKeys
            }
            if fallbackStatus == errSecParam {
                return loadKeysPerAccount(includeAccessGroup: false, useAccessGroup: &state.useAccessGroup)
            }
            return APIKeys()
        }
    }

    public func saveKeys(_ keys: APIKeys) throws {
        try stateLock.withLock { state in
            purgeLegacyGroqOnce(&state)
            try saveValueUnlocked(keys.openAI, for: .openAI, useAccessGroup: &state.useAccessGroup)
            try saveValueUnlocked(keys.anthropic, for: .anthropic, useAccessGroup: &state.useAccessGroup)
            try saveValueUnlocked(keys.gemini, for: .gemini, useAccessGroup: &state.useAccessGroup)
        }
    }

    private func purgeLegacyGroqOnce(_ state: inout LockState) {
        guard !state.purgedLegacyGroq else { return }
        state.purgedLegacyGroq = true
        try? deleteValueUnlocked(for: .legacyGroq, useAccessGroup: &state.useAccessGroup)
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

    private func baseQuery(for account: Account?, includeAccessGroup: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let account {
            query[kSecAttrAccount as String] = account.rawValue
        }
        if includeAccessGroup, let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private func copyAllKeys(includeAccessGroup: Bool) -> (APIKeys, OSStatus) {
        var query = baseQuery(for: nil, includeAccessGroup: includeAccessGroup)
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            return (APIKeys(), status)
        }

        var keys = APIKeys()
        for item in items {
            guard let accountRaw = item[kSecAttrAccount as String] as? String,
                  let account = Account(rawValue: accountRaw),
                  let data = item[kSecValueData as String] as? Data,
                  let value = String(data: data, encoding: .utf8)
            else {
                continue
            }
            switch account {
            case .openAI: keys.openAI = value
            case .anthropic: keys.anthropic = value
            case .gemini: keys.gemini = value
            case .legacyGroq: break
            }
        }
        return (keys, errSecSuccess)
    }

    private func loadKeysPerAccount(includeAccessGroup: Bool, useAccessGroup: inout Bool) -> APIKeys {
        APIKeys(
            openAI: loadSingleAccount(.openAI, includeAccessGroup: includeAccessGroup, useAccessGroup: &useAccessGroup) ?? "",
            anthropic: loadSingleAccount(.anthropic, includeAccessGroup: includeAccessGroup, useAccessGroup: &useAccessGroup) ?? "",
            gemini: loadSingleAccount(.gemini, includeAccessGroup: includeAccessGroup, useAccessGroup: &useAccessGroup) ?? ""
        )
    }

    private func loadSingleAccount(_ account: Account, includeAccessGroup: Bool, useAccessGroup: inout Bool) -> String? {
        if includeAccessGroup && useAccessGroup {
            let (value, status) = copyMatching(for: account, includeAccessGroup: true)
            if status == errSecSuccess {
                return value
            }
            if status == errSecMissingEntitlement {
                useAccessGroup = false
            } else {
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

    private func saveValueUnlocked(_ rawValue: String, for account: Account, useAccessGroup: inout Bool) throws {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try deleteValueUnlocked(for: account, useAccessGroup: &useAccessGroup)
            return
        }

        let data = Data(trimmed.utf8)

        if useAccessGroup {
            let status = upsert(data: data, for: account, includeAccessGroup: true)
            if status == errSecSuccess {
                return
            }
            if status == errSecMissingEntitlement {
                useAccessGroup = false
            } else {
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
            // Cross-process race (app + keyboard): another process inserted first; update it now.
            return SecItemUpdate(searchQuery as CFDictionary, updateAttributes as CFDictionary)
        }
        return addStatus
    }

    private func deleteValueUnlocked(for account: Account, useAccessGroup: inout Bool) throws {
        if useAccessGroup {
            let status = SecItemDelete(baseQuery(for: account, includeAccessGroup: true) as CFDictionary)
            if status == errSecSuccess || status == errSecItemNotFound {
                return
            }
            if status == errSecMissingEntitlement {
                useAccessGroup = false
            } else {
                throw SharedKeychainError.unexpectedStatus(status)
            }
        }

        let fallbackStatus = SecItemDelete(baseQuery(for: account, includeAccessGroup: false) as CFDictionary)
        guard fallbackStatus == errSecSuccess || fallbackStatus == errSecItemNotFound else {
            throw SharedKeychainError.unexpectedStatus(fallbackStatus)
        }
    }
}
