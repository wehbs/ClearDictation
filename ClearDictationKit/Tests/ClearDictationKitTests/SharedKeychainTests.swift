import Foundation
import Security
import Testing
@testable import ClearDictationKit

private func hasKeychainEntitlement() -> Bool {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "wehbellc.ClearDictation.tests.probe.\(UUID().uuidString)",
        kSecAttrAccount as String: "probe",
        kSecReturnData as String: true,
    ]
    var result: AnyObject?
    return SecItemCopyMatching(query as CFDictionary, &result) != errSecMissingEntitlement
}

@Suite(
    "SharedKeychain",
    .enabled(
        if: hasKeychainEntitlement(),
        "Unhosted iOS Simulator SwiftPM test runner lacks Keychain entitlement (-34018); covered by macOS swift test"
    )
)
struct SharedKeychainTests {
    @Test("Saves, loads, updates, and deletes API keys cleanly")
    func saveLoadUpdateDelete() throws {
        let service = "wehbellc.ClearDictation.tests.\(UUID().uuidString)"
        let keychain = SharedKeychain(service: service)
        defer { try? keychain.saveKeys(APIKeys()) }

        #expect(keychain.loadKeys() == APIKeys())

        let initial = APIKeys(
            openAI: "sk_test_openai",
            anthropic: "sk_ant_test",
            gemini: "AIza_test"
        )
        try keychain.saveKeys(initial)
        #expect(keychain.loadKeys() == initial)

        // Update one key and clear another.
        let updated = APIKeys(
            openAI: "sk_updated_openai",
            anthropic: "",
            gemini: "AIza_test"
        )
        try keychain.saveKeys(updated)
        #expect(keychain.loadKeys() == updated)
    }

    @Test("Falls back cleanly without kSecAttrAccessGroup when access group entitlement is missing")
    func missingEntitlementFallback() throws {
        let service = "wehbellc.ClearDictation.tests.fallback.\(UUID().uuidString)"
        let keychain = SharedKeychain(
            service: service,
            accessGroup: "UNENTITLED.wehbellc.ClearDictation.test"
        )
        defer { try? keychain.saveKeys(APIKeys()) }

        let keys = APIKeys(openAI: "sk_fallback", anthropic: "sk_ant_fallback")
        try keychain.saveKeys(keys)
        #expect(keychain.loadKeys() == keys)
    }

    @Test("Trims whitespace keys and serializes concurrent saves without race errors")
    func trimsWhitespaceAndSerializesConcurrentWrites() async throws {
        let service = "wehbellc.ClearDictation.tests.concurrent.\(UUID().uuidString)"
        let keychain = SharedKeychain(service: service)
        defer { try? keychain.saveKeys(APIKeys()) }

        try keychain.saveKeys(APIKeys(openAI: "  sk_trimmed \n", anthropic: "   ", gemini: "AIza_ok"))
        #expect(keychain.loadKeys() == APIKeys(openAI: "sk_trimmed", anthropic: "", gemini: "AIza_ok"))

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<8 {
                group.addTask {
                    try keychain.saveKeys(APIKeys(openAI: "sk_iter_\(i)", anthropic: i.isMultiple(of: 2) ? "sk_ant_\(i)" : ""))
                    _ = keychain.loadKeys()
                }
            }
            try await group.waitForAll()
        }

        let finalKeys = keychain.loadKeys()
        #expect(finalKeys.openAI.hasPrefix("sk_iter_"))
    }

    @Test("Purges legacy groq Keychain entry automatically on first load")
    func purgesLegacyGroqKey() {
        let service = "wehbellc.ClearDictation.tests.legacyGroq.\(UUID().uuidString)"
        let groqAddQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "groq",
            kSecValueData as String: Data("gsk_legacy_key".utf8),
        ]
        let addStatus = SecItemAdd(groqAddQuery as CFDictionary, nil)
        #expect(addStatus == errSecSuccess)

        let keychain = SharedKeychain(service: service)
        _ = keychain.loadKeys()

        let checkQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "groq",
            kSecReturnData as String: true,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(checkQuery as CFDictionary, &result)
        #expect(status == errSecItemNotFound)
    }
}
