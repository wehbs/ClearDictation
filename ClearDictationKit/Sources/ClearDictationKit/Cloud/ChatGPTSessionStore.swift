import Darwin
import Foundation

public enum ChatGPTIssue: String, Codable, Sendable {
    case signIn, usageLimit, unavailable

    public var message: String {
        switch self {
        case .signIn: "Sign in to ChatGPT in Clear Dictation Settings."
        case .usageLimit: "ChatGPT limit reached. Review usage in Clear Dictation Settings."
        case .unavailable: "Check ChatGPT plan access in Clear Dictation Settings."
        }
    }
}

/// One active registration on this iPhone. The app and extension share one atomic
/// Keychain item, separate from the API key. The lock file never contains secrets.
public struct ChatGPTSessionStore: Sendable {
    public struct Status: Equatable, Sendable {
        public let clientID: String?
        public let account: String?
        public let issue: ChatGPTIssue?
    }

    public struct Tokens: Codable, Sendable {
        public let access_token: String
        public let refresh_token: String
        public let expires_in: Int
        public let scope: String?
        public let id_token: String?

        public var permitsCleanup: Bool {
            let granted = Set((scope ?? "").split(separator: " "))
            return granted.contains("chatgpt.tokens.use.direct") && granted.contains("resource.invoke")
        }
    }

    struct Record: Codable, Sendable {
        var version = UUID()
        let clientID: String
        let account: String
        var tokens: Tokens
        var expiry: Date
        var issue: ChatGPTIssue?
        var refreshingUntil: Date?
    }

    public static let shared = ChatGPTSessionStore(
        keychain: SharedKeychain(service: ClearDictationConstants.keychainService, account: "chatgpt.session"),
        lockURL: FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ClearDictationConstants.appGroupID)?
            .appendingPathComponent("chatgpt.lock")
    )

    private let keychain: SharedKeychain
    private let lockURL: URL?
    private let session: URLSession

    init(keychain: SharedKeychain, lockURL: URL?, session: URLSession = URLSession(configuration: .ephemeral)) {
        self.keychain = keychain
        self.lockURL = lockURL
        self.session = session
    }

    private func read() -> Record? {
        guard let value = keychain.loadValue() else { return nil }
        return try? JSONDecoder().decode(Record.self, from: Data(value.utf8))
    }

    private func write(_ record: Record) throws {
        try keychain.saveValue(String(decoding: JSONEncoder().encode(record), as: UTF8.self))
    }

    public var status: Status {
        guard let record = read() else { return Status(clientID: nil, account: nil, issue: .signIn) }
        return Status(clientID: record.clientID, account: record.account, issue: record.issue)
    }

    // Hold the OS lock only for the read/modify/write, never across suspension.
    private func locked<T>(_ operation: () throws -> T) throws -> T {
        guard let lockURL else { throw OpenAIClientError.chatGPT(.signIn) }
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw OpenAIClientError.chatGPT(.signIn) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw OpenAIClientError.timedOut }
        }
        defer { flock(fd, LOCK_UN) }
        return try operation()
    }

    public func connect(_ tokens: Tokens, clientID: String, account: String) throws {
        guard tokens.permitsCleanup, !tokens.access_token.isEmpty, !tokens.refresh_token.isEmpty,
              tokens.expires_in > 0, !clientID.isEmpty else { throw OpenAIClientError.chatGPT(.unavailable) }
        try locked {
            try write(Record(clientID: clientID, account: account, tokens: tokens,
                             expiry: Date().addingTimeInterval(Double(tokens.expires_in))))
        }
    }

    public func resumeUsage() throws {
        try locked {
            guard var record = read(), record.issue == .usageLimit else { return }
            record.issue = nil
            try write(record)
        }
    }

    func pause(_ issue: ChatGPTIssue, for token: String) throws {
        try locked {
            guard var record = read(), record.tokens.access_token == token else { return }
            record.issue = issue
            try write(record)
        }
    }

    func accessToken() async throws -> String {
        try await resolveAccessToken(replacing: nil)
    }

    func refreshAccessToken(replacing staleToken: String) async throws -> String {
        try await resolveAccessToken(replacing: staleToken)
    }

    private func resolveAccessToken(replacing staleToken: String?) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let claim: Record? = try locked {
                guard var record = read() else { throw OpenAIClientError.chatGPT(.signIn) }
                if let issue = record.issue { throw OpenAIClientError.chatGPT(issue) }
                if let until = record.refreshingUntil, until > Date() { return nil }
                let mustRefresh = staleToken.map { record.tokens.access_token == $0 } ?? false
                if !mustRefresh, record.expiry.timeIntervalSinceNow > 60 {
                    record.refreshingUntil = nil
                    return record
                }
                // Recover a lease if iOS terminates the owner mid-refresh.
                record.version = UUID()
                record.refreshingUntil = Date().addingTimeInterval(20)
                try write(record)
                return record
            }
            guard let claim else {
                try await Task.sleep(for: .milliseconds(100))
                continue
            }
            if claim.refreshingUntil == nil { return claim.tokens.access_token }
            // Complete token rotation even if a recording is canceled.
            let token = try await Task { try await renew(claim) }.value
            try Task.checkCancellation()
            return token
        }
        throw OpenAIClientError.timedOut
    }

    private struct RefreshResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        let expires_in: Int
        let scope: String?
        let id_token: String?
    }

    private func renew(_ claim: Record) async throws -> String {
        do {
            let data = try await post("token", fields: [
                "client_id": claim.clientID, "grant_type": "refresh_token",
                "refresh_token": claim.tokens.refresh_token, "resource": "https://api.openai.com/v1"
            ])
            let updated = try JSONDecoder().decode(RefreshResponse.self, from: data)
            let tokens = Tokens(access_token: updated.access_token,
                                refresh_token: updated.refresh_token ?? claim.tokens.refresh_token,
                                expires_in: updated.expires_in, scope: updated.scope ?? claim.tokens.scope,
                                id_token: updated.id_token ?? claim.tokens.id_token)
            guard tokens.permitsCleanup, !tokens.access_token.isEmpty, !tokens.refresh_token.isEmpty,
                  tokens.expires_in > 0 else { throw OpenAIClientError.chatGPT(.signIn) }
            return try locked {
                guard var current = read(), current.version == claim.version else {
                    throw OpenAIClientError.chatGPT(.signIn)
                }
                current.tokens = tokens
                current.expiry = Date().addingTimeInterval(Double(tokens.expires_in))
                current.refreshingUntil = nil
                try write(current)
                if let issue = current.issue { throw OpenAIClientError.chatGPT(issue) }
                return tokens.access_token
            }
        } catch {
            try locked {
                guard var current = read(), current.version == claim.version else { return }
                if error as? OpenAIClientError == .chatGPT(.signIn) {
                    try keychain.deleteValue()
                } else {
                    current.refreshingUntil = nil
                    try write(current)
                }
            }
            throw error
        }
    }

    public func signOut() async throws -> Bool {
        // Wait briefly for any rotation so revocation uses the newest refresh token.
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            let record: Record? = try locked {
                guard let current = read() else { try keychain.deleteValue(); return nil }
                if let until = current.refreshingUntil, until > Date(), ContinuousClock.now < deadline {
                    return current
                }
                try keychain.deleteValue()
                var removed = current
                removed.refreshingUntil = nil
                return removed
            }
            guard let record else { return true }
            if record.refreshingUntil == nil {
                return await revoke(record.tokens, clientID: record.clientID)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    public func revoke(_ tokens: Tokens, clientID: String) async -> Bool {
        let fields = ["client_id": clientID, "token": tokens.refresh_token, "token_type_hint": "refresh_token"]
        for attempt in 0...1 {
            do {
                _ = try await post("revoke", fields: fields)
                return true
            } catch {
                guard attempt == 0, !Task.isCancelled else { break }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
        return false
    }

    public func exchange(clientID: String, code: String, redirect: String, verifier: String) async throws -> Tokens {
        let data = try await post("token", fields: [
            "client_id": clientID, "code": code, "redirect_uri": redirect, "grant_type": "authorization_code",
            "code_verifier": verifier, "resource": "https://api.openai.com/v1"
        ])
        return try JSONDecoder().decode(Tokens.self, from: data)
    }

    private func post(_ path: String, fields: [String: String]) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://auth.openai.com/api/accounts/oauth/\(path)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = path == "revoke" ? 4 : 8
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        request.httpBody = Data(fields.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: safe)!)" }
            .joined(separator: "&").utf8)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let code = json?["error"] as? String ?? (json?["error"] as? [String: Any])?["code"] as? String
                ?? json?["code"] as? String
            let terminal = ["invalid_grant", "invalid_refresh_token", "invalid_token", "token_expired",
                            "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused",
                            "invalid_client", "unauthorized_client"]
            if let code, terminal.contains(code) { throw OpenAIClientError.chatGPT(.signIn) }
            throw OpenAIClientError.networkError("Couldn’t reach ChatGPT. Try again.")
        }
        return data
    }
}
