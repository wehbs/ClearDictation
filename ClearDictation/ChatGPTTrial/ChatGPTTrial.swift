import ClearDictationKit
import CryptoKit
import Foundation

struct ChatGPTTrial {
    static let sample = "hey alex um can we move lunch to thursday actually make that friday at noon"
    private let session = URLSession(configuration: .ephemeral)

    struct Tokens: Decodable {
        let access_token, id_token, scope: String
        let refresh_token: String?
    }
    struct Model: Decodable {
        let slug, display_name, visibility: String
    }
    struct Catalog: Decodable { let models: [Model] }

    static func form(_ fields: [String: String]) -> Data {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return Data(fields.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: safe)!)" }
            .joined(separator: "&").utf8)
    }

    private func post(_ path: String, fields: [String: String]) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://auth.openai.com/api/accounts/oauth/\(path)")!)
        request.httpMethod = "POST"
        request.httpBody = Self.form(fields)
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        return request
    }

    func exchange(_ grant: ChatGPTAuthorization.Grant, verifier: String) async throws -> Tokens {
        let request = post("token", fields: [
            "client_id": grant.clientID, "code": grant.code, "redirect_uri": grant.redirect,
            "grant_type": "authorization_code", "code_verifier": verifier, "resource": ChatGPTAuthorization.resource
        ])
        return try await JSONDecoder().decode(Tokens.self, from: send(request))
    }

    func verify(_ tokens: Tokens, clientID: String, nonce: String) async throws -> String {
        let request = URLRequest(url: URL(string: "https://auth.openai.com/.well-known/jwks.json")!)
        let keys = try await JSONDecoder().decode(ChatGPTIdentity.KeySet.self, from: send(request))
        let subject = try ChatGPTIdentity.verify(tokens.id_token, keys: keys, clientID: clientID, nonce: nonce)
        return Data(SHA256.hash(data: Data(subject.utf8))).base64URL
    }

    func end(_ tokens: Tokens, clientID: String) async -> Bool {
        guard let refresh = tokens.refresh_token else { return true }
        var request = post("revoke", fields: ["token": refresh, "token_type_hint": "refresh_token", "client_id": clientID])
        request.timeoutInterval = 6
        // Finish revocation even if the user has left this page.
        return await Task { (try? await send(request)) != nil }.value
    }

    private func api(_ path: String, token: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(ChatGPTAuthorization.resource)/\(path)")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        return request
    }

    func models(_ tokens: Tokens) async throws -> [Model] {
        guard tokens.scope.split(separator: " ").contains("chatgpt.tokens.use.direct"), !tokens.access_token.isEmpty else {
            throw TrialFailure("Sign-in succeeded, but ChatGPT plan usage wasn’t granted. Enable it in ChatGPT and try again.")
        }
        let data = try await send(api("models", token: tokens.access_token))
        let models = try JSONDecoder().decode(Catalog.self, from: data).models.filter { $0.visibility == "list" }
        guard !models.isEmpty else { throw TrialFailure("OpenAI returned no selectable models for this plan.") }
        return models
    }

    static func body(model: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "model": model, "store": false, "stream": true,
            "instructions": ClearDictationConstants.openAISystemPrompt,
            "input": [["role": "user", "content": "<transcript>\n\(sample)\n</transcript>"]]
        ] as [String: Any])
    }

    func clean(_ tokens: Tokens, model: String) async throws -> String {
        var request = api("responses", token: tokens.access_token)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Self.body(model: model)
        return try await Self.completedText(send(request))
    }

    // A plan limit can arrive after the first text. Only display a completed sample.
    static func completedText(_ data: Data) throws -> String {
        var text = ""
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) where line.hasPrefix("data:") {
            let payload = Data(line.dropFirst(5).utf8)
            guard let event = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { continue }
            switch event["type"] as? String {
            case "response.output_text.delta":
                text += event["delta"] as? String ?? ""
            case "response.completed":
                if text.isEmpty, let response = event["response"] as? [String: Any],
                   let output = response["output"] as? [[String: Any]] {
                    text = output.flatMap { $0["content"] as? [[String: Any]] ?? [] }
                        .filter { $0["type"] as? String == "output_text" }.compactMap { $0["text"] as? String }.joined()
                }
                let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !result.isEmpty else { throw TrialFailure("OpenAI returned an empty response.") }
                return result
            case "response.failed", "response.incomplete", "error":
                throw failure(payload, status: nil)
            default: continue
            }
        }
        throw TrialFailure("The stream ended before OpenAI confirmed completion.")
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        guard status == 200 else { throw Self.failure(data, status: status) }
        return data
    }

    private static func failure(_ data: Data, status: Int?) -> TrialFailure {
        // Keep auth codes, account details and server messages out of diagnostics.
        let body = String(decoding: data, as: UTF8.self)
        if body.contains("subscription_sharing_usage_limit_exceeded") || status == 429 {
            return TrialFailure("Usage limit reached. Check your limits in ChatGPT.")
        }
        if body.contains("subscription_sharing_usage_unavailable") {
            return TrialFailure("ChatGPT plan usage is unavailable for this account.")
        }
        if body.contains("invalid_grant") { return TrialFailure("The sign-in code expired or was rejected. Try again.") }
        return TrialFailure(status.map { "OpenAI returned HTTP \($0)." } ?? "OpenAI couldn’t complete the sample.")
    }
}
