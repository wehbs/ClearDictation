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
        case priority, fast
        var id: Self { self }
    }

    struct Measurement {
        let text: String
        let served: String?
        let firstText: Duration?
        let total: Duration

        var servedName: String {
            switch served {
            case "default": "Standard (default)"
            case "priority": "priority"
            case "fast": "fast"
            case "ultrafast": "ultrafast"
            case "auto": "auto"
            case "flex": "flex"
            case "scale": "scale"
            case nil: "Unreported"
            default: "Unknown"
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
            throw Self.sampleFailure(data, status: status)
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
                throw ChatGPTTrial.sampleFailure(payload, status: nil)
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

    // Sign-in, token exchange and account errors never enter the copied benchmark.
    private static func failure(_ data: Data, status: Int?) -> TrialFailure {
        let body = String(decoding: data, as: UTF8.self)
        if body.contains("invalid_grant") { return TrialFailure("The sign-in code expired or was rejected. Try again.") }
        if status == 429 || body.contains("subscription_sharing_usage_limit_exceeded") {
            return TrialFailure("Usage limit reached. Check your limits in ChatGPT.")
        }
        if body.contains("subscription_sharing_usage_unavailable") {
            return TrialFailure("ChatGPT plan usage is unavailable for this account.")
        }
        return TrialFailure(status.map { "OpenAI returned HTTP \($0)." } ?? "OpenAI couldn’t complete the request.")
    }

    static func sampleFailure(_ data: Data, status: Int?) -> TrialFailure {
        let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let response = event["response"] as? [String: Any]
        let detail = event["detail"]
        let error = event["error"] as? [String: Any] ?? response?["error"] as? [String: Any]
            ?? detail as? [String: Any] ?? (detail as? [[String: Any]])?.first ?? event
        let code = error["code"] as? String
        let type = error["type"] as? String
        let parameter = error["param"] as? String ?? (error["loc"] as? [String])?.last
        let message = error["message"] as? String ?? error["msg"] as? String
            ?? error["detail"] as? String ?? event["error"] as? String
        var fields = [status.map { "HTTP \($0)" } ?? "Stream error"]
        // Only copy known identifiers. Arbitrary server fields can contain user data.
        let identifiers: Set<String> = [
            "subscription_sharing_unsupported_capability", "subscription_sharing_usage_limit_exceeded",
            "subscription_sharing_usage_unavailable", "invalid_request_error", "invalid_value",
            "unsupported_value", "unsupported_parameter", "unknown_parameter", "invalid_parameter",
            "invalid_service_tier", "unsupported_service_tier", "invalid_enum_value", "literal_error",
            "model_not_found", "permission_denied", "rate_limit_exceeded", "insufficient_quota",
            "server_error", "invalid_type", "invalid_request", "bad_request", "value_error"
        ]
        if let code, identifiers.contains(code) { fields.append(code) }
        if let type, type != code, identifiers.contains(type) { fields.append(type) }
        if let parameter, ["service_tier", "reasoning.effort", "reasoning", "model", "input", "stream", "store"].contains(parameter) {
            fields.append(parameter)
        }
        let reason: String
        if status == 429 || code == "subscription_sharing_usage_limit_exceeded" {
            reason = "Usage limit reached. Check your limits in ChatGPT."
        } else if code == "subscription_sharing_usage_unavailable" {
            reason = "ChatGPT plan usage is unavailable for this account."
        } else if let summary = diagnosticWords(message ?? (event.isEmpty ? String(decoding: data, as: UTF8.self) : "")) {
            reason = summary
        } else if parameter == "service_tier" {
            reason = "OpenAI rejected this speed for this model and plan."
        } else if parameter == "reasoning" || parameter == "reasoning.effort" {
            reason = "OpenAI rejected low reasoning effort."
        } else if code == "subscription_sharing_unsupported_capability" {
            reason = "Your ChatGPT plan rejected a requested feature."
        } else {
            reason = "No shareable error detail."
        }
        return TrialFailure(fields.joined(separator: " · ") + "\n" + reason)
    }

    // Reconstruct a bounded explanation from diagnostic vocabulary, never the raw body.
    // This also handles plain-text and detail-only 400s with no code or parameter.
    private static func diagnosticWords(_ message: String) -> String? {
        let vocabulary = Set("""
        a an and are as at be by can cannot could do does for from in is it may must no not of on one only or
        please should the this to use using was with you your allowed available enabled supported expected
        supports unsupported unavailable disabled invalid unknown rejected required valid permitted provided
        accepted unrecognized missing extra forbidden input value values option options parameter parameters
        request requests error field argument type literal string enum include includes instead got received
        model models gpt-6.2-sol reasoning effort low tier tiers service service_tier speed default standard fast
        priority ultrafast flex scale auto plan account subscription sharing usage api key chatgpt oauth access
        mode codex responses endpoint token limit reached feature capability currently when try again
        """.split(whereSeparator: \.isWhitespace).map(String.init))
        let separators = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-.@")).inverted
        var words: [String] = []
        for part in message.lowercased().components(separatedBy: separators) where !part.isEmpty {
            let word = part.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !word.isEmpty else { continue }
            if vocabulary.contains(word) { words.append(word) }
            else if words.last != "…" { words.append("…") }
            if words.count == 40 { break }
        }
        guard words.contains(where: { $0 != "…" }) else { return nil }
        return words.joined(separator: " ")
    }
}
