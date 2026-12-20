import Foundation
import Security
import Testing
@testable import ClearDictationKit

@Suite("SharedKeychain")
struct SharedKeychainTests {
    @Test("Formats Keychain errors and exposes shared service and access group identifiers")
    func constantsAndErrorDescriptions() {
        #expect(ClearDictationConstants.keychainService == "wehbellc.ClearDictation.keys")
        #expect(ClearDictationConstants.keychainAccessGroupSuffix == "wehbellc.ClearDictation")
        let error = SharedKeychainError.unexpectedStatus(errSecAuthFailed)
        #expect(error.localizedDescription.contains("\(errSecAuthFailed)"))
    }

    #if os(macOS)
    @Test("Saves, loads, overwrites, trims, and deletes OpenAI API key cleanly on macOS")
    func openAIKeyLifecycle() throws {
        let service = "wehbellc.ClearDictation.tests.\(UUID().uuidString)"
        let keychain = SharedKeychain(service: service)
        defer { try? keychain.deleteOpenAIAPIKey() }

        #expect(keychain.loadOpenAIAPIKey() == nil)
        #expect(keychain.hasOpenAIAPIKey() == false)

        // Save with surrounding whitespace trims cleanly.
        try keychain.saveOpenAIAPIKey("  sk-test-first-key\n ")
        #expect(keychain.hasOpenAIAPIKey() == true)
        #expect(keychain.loadOpenAIAPIKey() == "sk-test-first-key")

        // Overwrite existing value updates in place.
        try keychain.saveOpenAIAPIKey("sk-test-second-key")
        #expect(keychain.loadOpenAIAPIKey() == "sk-test-second-key")

        // Saving blank text deletes the stored key.
        try keychain.saveOpenAIAPIKey("   \n ")
        #expect(keychain.loadOpenAIAPIKey() == nil)
        #expect(keychain.hasOpenAIAPIKey() == false)

        // Explicit delete is idempotent even when no key exists.
        try keychain.saveOpenAIAPIKey("sk-test-third-key")
        try keychain.deleteOpenAIAPIKey()
        #expect(keychain.loadOpenAIAPIKey() == nil)
        try keychain.deleteOpenAIAPIKey()
        #expect(keychain.hasOpenAIAPIKey() == false)
    }

    @Test("Saves, trims, overwrites, and deletes Gemini API key independently from OpenAI key on macOS")
    func geminiKeyLifecycleAndIsolation() throws {
        let service = "wehbellc.ClearDictation.tests.\(UUID().uuidString)"
        let keychain = SharedKeychain(service: service)
        defer {
            try? keychain.deleteOpenAIAPIKey()
            try? keychain.deleteGeminiAPIKey()
        }

        #expect(keychain.loadGeminiAPIKey() == nil)
        #expect(keychain.hasGeminiAPIKey() == false)

        try keychain.saveOpenAIAPIKey("sk-keep-me")
        try keychain.saveGeminiAPIKey("  AIza-first-key\n ")
        #expect(keychain.hasGeminiAPIKey() == true)
        #expect(keychain.loadGeminiAPIKey() == "AIza-first-key")
        #expect(keychain.loadOpenAIAPIKey() == "sk-keep-me")

        try keychain.saveGeminiAPIKey("AIza-second-key")
        #expect(keychain.loadGeminiAPIKey() == "AIza-second-key")
        #expect(keychain.loadOpenAIAPIKey() == "sk-keep-me")

        try keychain.saveGeminiAPIKey("   \n ")
        #expect(keychain.loadGeminiAPIKey() == nil)
        #expect(keychain.hasGeminiAPIKey() == false)
        #expect(keychain.loadOpenAIAPIKey() == "sk-keep-me")

        try keychain.saveGeminiAPIKey("AIza-third-key")
        try keychain.deleteGeminiAPIKey()
        #expect(keychain.loadGeminiAPIKey() == nil)
        try keychain.deleteGeminiAPIKey()
        #expect(keychain.hasGeminiAPIKey() == false)
        #expect(keychain.loadOpenAIAPIKey() == "sk-keep-me")
    }
    #endif
}
