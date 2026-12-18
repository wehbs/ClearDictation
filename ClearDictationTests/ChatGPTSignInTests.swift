import CryptoKit
import Foundation
import Security
import Testing
import UIKit
@testable import ClearDictation
@testable import ClearDictationKit

struct ChatGPTSignInTests {
    @Test @MainActor
    func migrateAndReconnect() throws {
        let host = "test.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: host))
        let accounts = ChatGPTAccounts(host: host)
        defer {
            defaults.removePersistentDomain(forName: host)
            try? SharedKeychain(service: ClearDictationConstants.keychainService, account: "chatgpt.accounts.\(host)").deleteValue()
        }
        let signedOut = ChatGPTSessionStore.Status(clientID: nil, account: nil, issue: .signIn)
        #expect(try ChatGPTSignIn.savedAccounts(defaults: defaults, accounts: accounts, status: signedOut).isEmpty)
        defaults.set(["client": "first", "subject": "hash"], forKey: "trial.registration")
        let old = try ChatGPTSignIn.savedAccounts(defaults: defaults, accounts: accounts, status: signedOut)
        let previous = try #require(old.first)
        #expect(ChatGPTSignIn.label(for: previous, in: old) == "Previously used account")
        #expect(defaults.dictionary(forKey: "trial.registration") == nil)
        let auth = ChatGPTSignIn.Choice.saved(previous).authorization(host: host)
        #expect(auth.clientID == "first")
        #expect(auth.loginHint == nil)
        #expect(!auth.usePrivateSession)

        let email = "test+work@example.com"
        try accounts.remember(clientID: "first", subjectHash: "hash", email: email)
        defaults.set(["client": "second", "subject": "other"], forKey: "trial.registration")
        let active = ChatGPTSessionStore.Status(clientID: "second", account: email, issue: nil)
        let multiple = try ChatGPTSignIn.savedAccounts(defaults: defaults, accounts: accounts, status: active)
        #expect(multiple.map(\.id) == ["second", "first"])
        #expect(multiple.map(\.email) == [email, email])
        #expect(multiple.map { ChatGPTSignIn.label(for: $0, in: multiple) } == ["\(email) (1)", "\(email) (2)"])
        let recent = try #require(multiple.first)
        let returning = ChatGPTSignIn.Choice.saved(recent).authorization(host: host)
        #expect(returning.clientID == "second")
        #expect(returning.url(redirect: "http://127.0.0.1:5555/auth/callback").absoluteString.contains("login_hint=test%2Bwork"))
        #expect(throws: OpenAIClientError.chatGPT(.signIn)) {
            try accounts.remember(clientID: "second", subjectHash: "wrong", email: "changed@example.com")
        }
        try accounts.remember(clientID: "first", subjectHash: "hash", email: nil)
        let reordered = try ChatGPTAccounts(host: host).saved()
        #expect(reordered.map(\.id) == ["first", "second"])
        #expect(reordered.first?.email == email)
    }

    @Test @MainActor
    func newAccountUsesPrivateSignIn() {
        let first = ChatGPTSignIn.Choice.first.authorization(host: "host")
        let another = ChatGPTSignIn.Choice.another.authorization(host: "host")
        #expect(first.clientID == nil && !first.usePrivateSession)
        #expect(another.clientID == nil && another.usePrivateSession)
        #expect(another.loginHint == nil)
        #expect(another.state != first.state)
        #expect(another.host == first.host)
    }

    @Test @MainActor
    func firstPlanConfirmationShowsOnlyOnce() throws {
        let suite = "test.confirm.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(ChatGPTSignIn.consumeFirstPlanConfirmation(defaults: defaults))
        #expect(!ChatGPTSignIn.consumeFirstPlanConfirmation(defaults: defaults))
        #expect(!ChatGPTSignIn.consumeFirstPlanConfirmation(defaults: defaults))
    }

    @Test @MainActor
    func requiresVisibleSol() throws {
        try ChatGPTSignIn.checkCatalog(Data(#"{"models":[{"slug":"gpt-6.2-sol","visibility":"list"}]}"#.utf8))
        #expect(throws: ChatGPTSignInError.self) {
            try ChatGPTSignIn.checkCatalog(Data(#"{"models":[{"slug":"gpt-6.2-sol","visibility":"hide"}]}"#.utf8))
        }
    }

    @Test @MainActor
    func loopbackCallback() async throws {
        let auth = ChatGPTAuthorization(clientID: nil, host: "urn:uuid:\(UUID())")
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let browser = ChatGPTBrowser(window: UIWindow(windowScene: scene))
        let attempt = Task {
            try await browser.waitForCallback(auth) { url in
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
                let redirect = items.first { $0.name == "redirect_uri" }!.value!
                #expect(redirect.hasPrefix("http://127.0.0.1:"))
                #expect(items.first { $0.name == "code_challenge" }?.value == Data(SHA256.hash(data: Data(auth.verifier.utf8))).base64URL)
                #expect(items.first { $0.name == "client_id" }?.value == "dynamic_agent_client")
                let callback = URL(string: "\(redirect)?code=fake&client_id=issued&state=\(auth.state)")!
                URLSession.shared.dataTask(with: callback) { _, _, _ in }.resume()
            }
        }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(6))
            attempt.cancel()
        }
        defer { watchdog.cancel() }
        let grant = try await attempt.value
        #expect(grant.code == "fake")
        #expect(grant.clientID == "issued")
    }

    @Test func rejectsMismatchedCallbacks() throws {
        let auth = ChatGPTAuthorization(clientID: "saved", host: "host")
        func parse(_ query: String, host: String = "127.0.0.1") throws -> ChatGPTAuthorization.Grant? {
            try auth.grant(request: "GET /auth/callback?\(query) HTTP/1.1\r\nHost: \(host):1234", port: 1234)
        }
        let query = "code=a&state=\(auth.state)"
        #expect(try parse(query)?.clientID == "saved")
        #expect(try parse(query, host: "example.org") == nil)
        #expect(try parse("state=wrong&code=a") == nil)
        #expect(try parse(query + "&state=second") == nil)
        #expect(throws: ChatGPTSignInError.self) { try parse(query + "&client_id=other") }
        #expect(throws: ChatGPTSignInError.self) { try parse(query + "&error=access_denied") }
    }

    @Test func signedIdentity() throws {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary
        let key = try #require(SecKeyCreateRandomKey(attributes, nil))
        let publicKey = try #require(SecKeyCopyPublicKey(key))
        let der = try #require(SecKeyCopyExternalRepresentation(publicKey, nil)) as Data
        let jwk = ChatGPTIdentity.KeySet.Key(kid: "test", kty: "RSA", n: der.subdata(in: 9..<265).base64URL,
                                             e: "AQAB", alg: "RS256", use: "sig")
        let keys = ChatGPTIdentity.KeySet(keys: [jwk])
        let header = Data(#"{"alg":"RS256","kid":"test"}"#.utf8).base64URL
        let claims = Data(#"{"iss":"https://auth.openai.com","aud":"app","nonce":"once","sub":"user","exp":4102444800}"#.utf8).base64URL
        let input = header + "." + claims
        let signature = try #require(SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(input.utf8) as CFData, nil)) as Data
        let jwt = input + "." + signature.base64URL
        #expect(try ChatGPTIdentity.verify(jwt, keys: keys, clientID: "app", nonce: "once").subject == "user")
        #expect(throws: ChatGPTSignInError.self) { try ChatGPTIdentity.verify(jwt, keys: keys, clientID: "other", nonce: "once") }
        #expect(throws: ChatGPTSignInError.self) { try ChatGPTIdentity.verify(jwt, keys: keys, clientID: "app", nonce: "twice") }
        #expect(throws: ChatGPTSignInError.self) { try ChatGPTIdentity.verify(jwt + "AA", keys: keys, clientID: "app", nonce: "once") }
    }
}
