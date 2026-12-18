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

    enum Speed: String, CaseIterable, Identifiable {
        case standard = "default", fast, ultrafast
        var id: Self { self }
        var name: String { self == .standard ? "Standard" : rawValue.capitalized }
    }

    struct Measurement {
        let text: String
        let served: String?
        let firstText: Duration?
        let total: Duration

        var servedName: String {
            switch served {
            case "default": "Standard (default)"
            case "priority": "Fast (priority)"
            case let value?: value
            case nil: "Unreported"
            }
        }

        var timing: String {
            func milliseconds(_ duration: Duration) -> String {
                let parts = duration.components
                return "\(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000) ms"
            }
            return "First text \(firstText.map(milliseconds) ?? "—")  ·  Total \(milliseconds(total))"
        }
    }

    static let model = "gpt-6.2-sol"

    static func body(speed: Speed) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "model": model, "store": false, "stream": true,
            "service_tier": speed.rawValue, "reasoning": ["effort": "low"],
            "instructions": ClearDictationConstants.openAISystemPrompt,
            "input": [["role": "user", "content": "<transcript>\n\(sample)\n</transcript>"]]
        ] as [String: Any], options: .sortedKeys)
    }

    func clean(_ tokens: Tokens, speed: Speed) async throws -> Measurement {
        var request = api("responses", token: tokens.access_token)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try Self.body(speed: speed)
        var stream = SampleStream()
        let start = ContinuousClock.now
        let (bytes, response) = try await session.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        guard status == 200 else {
            var data = Data()
            for try await byte in bytes.prefix(8192) { data.append(byte) }
            throw Self.failure(data, status: status)
        }
        for try await line in bytes.lines {
            try Task.checkCancellation()
            if let sample = try stream.consume(line, elapsed: start.duration(to: .now)) {
                return sample
            }
        }
        throw TrialFailure("The stream ended before OpenAI confirmed completion.")
    }

    // Time the first nonempty text delta, but only accept a terminal success.
    struct SampleStream {
        private var text = ""
        private var firstText: Duration?

        mutating func consume(_ line: String, elapsed: Duration) throws -> Measurement? {
            guard line.hasPrefix("data:") else { return nil }
            let payload = Data(line.dropFirst(5).utf8)
            guard let event = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return nil }
            switch event["type"] as? String {
            case "response.output_text.delta":
                if let delta = event["delta"] as? String, !delta.isEmpty {
                    if firstText == nil { firstText = elapsed }
                    text += delta
                }
            case "response.completed":
                let response = event["response"] as? [String: Any]
                if text.isEmpty, let output = response?["output"] as? [[String: Any]] {
                    text = output.flatMap { $0["content"] as? [[String: Any]] ?? [] }
                        .filter { $0["type"] as? String == "output_text" }.compactMap { $0["text"] as? String }.joined()
                }
                let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !result.isEmpty else { throw TrialFailure("OpenAI returned an empty response.") }
                return Measurement(text: result, served: response?["service_tier"] as? String,
                                   firstText: firstText, total: elapsed)
            case "response.failed", "response.incomplete", "error":
                throw ChatGPTTrial.failure(payload, status: nil)
            default: break
            }
            return nil
        }
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        guard status == 200 else { throw Self.failure(data, status: status) }
        return data
    }

    static func failure(_ data: Data, status: Int?) -> TrialFailure {
        // Keep auth codes, account details and server messages out of diagnostics.
        let body = String(decoding: data, as: UTF8.self)
        if body.contains("subscription_sharing_usage_limit_exceeded") || status == 429 {
            return TrialFailure("Usage limit reached. Check your limits in ChatGPT.")
        }
        if body.contains("subscription_sharing_usage_unavailable") {
            return TrialFailure("ChatGPT plan usage is unavailable for this account.")
        }
        if let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let response = event["response"] as? [String: Any]
            let error = event["error"] as? [String: Any] ?? response?["error"] as? [String: Any] ?? event
            let code = error["code"] as? String
            let parameter = error["param"] as? String
            if parameter == "service_tier" {
                return TrialFailure("OpenAI rejected this speed for this model and plan.")
            }
            if parameter == "reasoning" || parameter == "reasoning.effort" {
                return TrialFailure("OpenAI rejected low reasoning effort.")
            }
            if code == "subscription_sharing_unsupported_capability" {
                return TrialFailure("Your ChatGPT plan rejected a requested feature. OpenAI didn’t specify which.")
            }
        }
        if body.contains("invalid_grant") { return TrialFailure("The sign-in code expired or was rejected. Try again.") }
        return TrialFailure(status.map { "OpenAI returned HTTP \($0)." } ?? "OpenAI couldn’t complete the sample.")
    }
}
