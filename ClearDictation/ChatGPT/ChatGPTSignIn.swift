import ClearDictationKit
import CryptoKit
import UIKit

@MainActor
enum ChatGPTSignIn {
    // Reuse the issuer's per-account registration and installation ID from TestFlight.
    private static let defaults = UserDefaults.standard
    private static let hostKey = "trial.host"
    private static let registrationKey = "trial.registration"

    static var hasPreviousRegistration: Bool {
        defaults.dictionary(forKey: registrationKey)?["client"] != nil
    }

    static func connect(newAccount: Bool) async throws {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow else {
            throw ChatGPTSignInError("No active window for sign-in.")
        }
        let host = defaults.string(forKey: hostKey) ?? "urn:uuid:\(UUID().uuidString.lowercased())"
        defaults.set(host, forKey: hostKey)
        let previous = newAccount ? nil : defaults.dictionary(forKey: registrationKey) as? [String: String]
        let auth = ChatGPTAuthorization(clientID: previous?["client"], host: host)
        let grant = try await ChatGPTBrowser(window: window).signIn(auth)
        let store = ChatGPTSessionStore.shared
        let tokens = try await store.exchange(clientID: grant.clientID, code: grant.code,
                                              redirect: grant.redirect, verifier: auth.verifier)
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        do {
            guard let jwt = tokens.id_token else { throw ChatGPTIdentity.invalid }
            let keyURL = URL(string: "https://auth.openai.com/.well-known/jwks.json")!
            let data = try await fetch(URLRequest(url: keyURL), session: session)
            let keys = try JSONDecoder().decode(ChatGPTIdentity.KeySet.self, from: data)
            let identity = try ChatGPTIdentity.verify(jwt, keys: keys, clientID: grant.clientID, nonce: auth.nonce)
            let subject = Data(SHA256.hash(data: Data(identity.subject.utf8))).base64URL
            guard previous == nil || previous?["subject"] == subject else { throw ChatGPTIdentity.invalid }
            guard tokens.permitsCleanup else {
                throw ChatGPTSignInError("Allow Clear Dictation to use your ChatGPT plan to enable cleanup.")
            }
            var request = URLRequest(url: URL(string: "\(ChatGPTAuthorization.resource)/models")!)
            request.setValue("Bearer \(tokens.access_token)", forHTTPHeaderField: "Authorization")
            let models = try await fetch(request, session: session)
            try checkCatalog(models)
            try Task.checkCancellation()
            try store.connect(tokens, clientID: grant.clientID, account: identity.email ?? "ChatGPT")
            defaults.set(["subject": subject, "client": grant.clientID], forKey: registrationKey)
        } catch {
            _ = await Task { await store.revoke(tokens, clientID: grant.clientID) }.value
            throw error
        }
    }

    static func checkCatalog(_ data: Data) throws {
        struct Catalog: Decodable {
            struct Model: Decodable { let slug, visibility: String }
            let models: [Model]
        }
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        guard catalog.models.contains(where: {
            $0.visibility == "list" && $0.slug == OpenAIResponsesClient.fastCleanupModel
        }) else {
            throw ChatGPTSignInError("GPT-6.2 Sol isn’t available on this ChatGPT account.")
        }
    }

    private static func fetch(_ request: URLRequest, session: URLSession) async throws -> Data {
        var request = request
        request.timeoutInterval = 15
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw ChatGPTSignInError("Couldn’t verify ChatGPT access. Check your plan and try again.")
        }
        return data
    }
}
