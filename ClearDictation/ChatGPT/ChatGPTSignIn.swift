import ClearDictationKit
import CryptoKit
import UIKit

@MainActor
enum ChatGPTSignIn {
    // Reuse the issuer's per-account registration and installation ID from TestFlight.
    private static let defaults = UserDefaults.standard
    private static let hostKey = "trial.host"
    private static let registrationKey = "trial.registration"
    private static let planConfirmationKey = "chatgpt.planConfirmationShown"

    typealias Account = ChatGPTAccounts.Account

    /// Returns `true` once after the user's very first ChatGPT sign-in so Settings can
    /// show OpenAI's one-time "You're using your ChatGPT plan" confirmation sheet.
    static func consumeFirstPlanConfirmation(defaults: UserDefaults = defaults) -> Bool {
        guard !defaults.bool(forKey: planConfirmationKey) else { return false }
        defaults.set(true, forKey: planConfirmationKey)
        return true
    }

    private static var host: String {
        if let host = defaults.string(forKey: hostKey) { return host }
        let host = "urn:uuid:\(UUID().uuidString.lowercased())"
        defaults.set(host, forKey: hostKey)
        return host
    }

    static func savedAccounts() throws -> [Account] {
        try savedAccounts(defaults: defaults, accounts: ChatGPTAccounts(host: host), status: ChatGPTSessionStore.shared.status)
    }

    // The trial saved only an identity hash. A still-active 119.4 session can
    // supply the verified email before the user signs out.
    static func savedAccounts(defaults: UserDefaults, accounts: ChatGPTAccounts,
                              status: ChatGPTSessionStore.Status) throws -> [Account] {
        if let previous = defaults.dictionary(forKey: registrationKey),
           let client = previous["client"] as? String, !client.isEmpty,
           let subject = previous["subject"] as? String, !subject.isEmpty {
            let label = status.clientID == client && status.account != "ChatGPT" ? status.account : nil
            try accounts.remember(clientID: client, subjectHash: subject, email: label)
            defaults.removeObject(forKey: registrationKey)
        }
        return try accounts.saved()
    }

    static func label(for account: Account, in accounts: [Account]) -> String {
        let label = account.email ?? String(localized: "Previously used account")
        let matches = accounts.filter { $0.email?.lowercased() == account.email?.lowercased() }
        guard matches.count > 1, let index = matches.firstIndex(where: { $0.id == account.id }) else { return label }
        return "\(label) (\(index + 1))"
    }

    enum Choice {
        case first, saved(Account), another

        func authorization(host: String) -> ChatGPTAuthorization {
            switch self {
            case .first: ChatGPTAuthorization(clientID: nil, host: host)
            case .saved(let account): ChatGPTAuthorization(clientID: account.id, host: host, loginHint: account.email)
            case .another: ChatGPTAuthorization(clientID: nil, host: host, usePrivateSession: true)
            }
        }
    }

    static func connect(_ choice: Choice) async throws {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow else {
            throw ChatGPTSignInError("No active window for sign-in.")
        }
        let auth = choice.authorization(host: host)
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
            if case .saved(let selected) = choice, selected.subjectHash != subject {
                throw ChatGPTSignInError("That sign-in belongs to a different account. Tap Use a different ChatGPT account to connect it.")
            }
            guard tokens.permitsCleanup else {
                throw ChatGPTSignInError("Allow Clear Dictation to use your ChatGPT plan to enable cleanup.")
            }
            var request = URLRequest(url: URL(string: "\(ChatGPTAuthorization.resource)/models")!)
            request.setValue("Bearer \(tokens.access_token)", forHTTPHeaderField: "Authorization")
            let models = try await fetch(request, session: session)
            try checkCatalog(models)
            try Task.checkCancellation()
            try ChatGPTAccounts(host: auth.host).remember(clientID: grant.clientID, subjectHash: subject, email: identity.email)
            try store.connect(tokens, clientID: grant.clientID, account: identity.email ?? auth.loginHint ?? "ChatGPT")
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
