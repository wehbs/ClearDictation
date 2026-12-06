import Foundation
import Testing
@testable import ClearDictationKit

@Suite("SharedKeychain")
struct SharedKeychainTests {
    @Test("Saves, loads, updates, and deletes API keys cleanly")
    func saveLoadUpdateDelete() throws {
        let service = "wehbellc.ClearDictation.tests.\(UUID().uuidString)"
        let keychain = SharedKeychain(service: service)
        defer { try? keychain.saveKeys(APIKeys()) }

        #expect(keychain.loadKeys() == APIKeys())

        let initial = APIKeys(
            groq: "gsk_test_value",
            openAI: "sk_test_openai",
            anthropic: "sk_ant_test",
            gemini: "AIza_test"
        )
        try keychain.saveKeys(initial)
        #expect(keychain.loadKeys() == initial)

        // Update one key and clear another.
        let updated = APIKeys(
            groq: "gsk_updated_value",
            openAI: "sk_test_openai",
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

        let keys = APIKeys(groq: "gsk_fallback", openAI: "sk_fallback")
        try keychain.saveKeys(keys)
        #expect(keychain.loadKeys() == keys)
    }
}
