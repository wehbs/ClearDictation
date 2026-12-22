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
    #endif
}
