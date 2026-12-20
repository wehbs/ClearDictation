import AuthenticationServices
import CryptoKit
import Network

struct ChatGPTSignInError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ChatGPTAuthorization {
    static let resource = "https://api.openai.com/v1"
    static let registration = "dynamic_agent_client"
    let clientID: String?
    let host: String
    var loginHint: String? = nil
    var usePrivateSession = false
    let state = random()
    let nonce = random()
    let verifier = random()

    private static func random() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64URL }
    }

    func url(redirect: String) -> URL {
        var parts = URLComponents(string: "https://auth.openai.com/api/accounts/authorize")!
        var fields = [
            "client_id": clientID ?? Self.registration, "ext_agent_host_id": host,
            "response_type": "code", "redirect_uri": redirect, "resource": Self.resource,
            "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct",
            "state": state, "nonce": nonce, "code_challenge_method": "S256",
            "code_challenge": Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        ]
        if clientID == nil { fields["agent_name_hint"] = "Clear Dictation" }
        if clientID != nil, let loginHint { fields["login_hint"] = loginHint }
        parts.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        // A literal plus in an email must survive form-style query decoding.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url!
    }

    struct Grant {
        let code: String
        let clientID: String
        let redirect: String
    }

    // Ignore unrelated requests, including browser preflights and incorrect state.
    func grant(request: String, port: UInt16) throws -> Grant? {
        let lines = request.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        let address = "127.0.0.1:\(port)"
        guard parts.count == 3, parts[0] == "GET", parts[1].hasPrefix("/auth/callback?"),
              lines.dropFirst().filter({ $0.lowercased().hasPrefix("host:") }).map({ $0.lowercased() }) == ["host: \(address)"],
              let items = URLComponents(string: String(parts[1]))?.queryItems,
              Set(items.map(\.name)).count == items.count else { return nil }
        func value(_ key: String) -> String? { items.first { $0.name == key }?.value }
        guard value("state") == state else { return nil }
        if items.contains(where: { $0.name == "error" }) {
            throw ChatGPTSignInError("ChatGPT didn’t authorize cleanup. Check your plan permissions and try again.")
        }
        guard let code = value("code"), !code.isEmpty,
              let issued = value("client_id") ?? clientID, !issued.isEmpty, issued != Self.registration,
              clientID == nil || issued == clientID else {
            throw ChatGPTSignInError("The sign-in callback was missing a valid registration or code.")
        }
        return Grant(code: code, clientID: issued, redirect: "http://\(address)/auth/callback")
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// OpenAI's dynamic registration requires HTTP loopback. Keep the app foregrounded
/// with the system authentication sheet and dismiss it when our listener finishes.
@MainActor
final class ChatGPTBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var listener: NWListener?
    private var session: ASWebAuthenticationSession?
    private var pending: CheckedContinuation<ChatGPTAuthorization.Grant, Error>?
    private var timeout: Task<Void, Never>?
    private var connections: [NWConnection] = []
    private let window: UIWindow

    init(window: UIWindow) { self.window = window }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }

    static func makeListener() throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        return try NWListener(using: parameters)
    }

    func signIn(_ auth: ChatGPTAuthorization) async throws -> ChatGPTAuthorization.Grant {
        try await waitForCallback(auth) { [self] url in
            let browser = ASWebAuthenticationSession(url: url, callback: .customScheme("cleardictation")) { [weak self] _, _ in
                Task { @MainActor in self?.finish(.failure(CancellationError())) }
            }
            browser.prefersEphemeralWebBrowserSession = auth.usePrivateSession
            browser.presentationContextProvider = self
            self.session = browser
            if !browser.start() { self.finish(.failure(ChatGPTSignInError("Couldn’t open the sign-in sheet."))) }
        }
    }

    func waitForCallback(_ auth: ChatGPTAuthorization, present: @escaping @MainActor (URL) -> Void) async throws -> ChatGPTAuthorization.Grant {
        let listener = try Self.makeListener()
        self.listener = listener
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                listener.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor in
                        guard let self, self.pending != nil else { return }
                        switch state {
                        case .ready:
                            guard let port = self.listener?.port?.rawValue, self.session == nil else { return }
                            let url = auth.url(redirect: "http://127.0.0.1:\(port)/auth/callback")
                            present(url)
                        case .failed:
                            self.finish(.failure(ChatGPTSignInError("Couldn’t start the local callback listener.")))
                        default: break
                        }
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    Task { @MainActor in
                        guard let self, self.pending != nil, self.connections.count < 12,
                              case let .hostPort(.ipv4(address), _) = connection.endpoint,
                              address.rawValue == IPv4Address.loopback.rawValue else { connection.cancel(); return }
                        self.connections.append(connection)
                        connection.start(queue: .main)
                        self.receive(connection, auth: auth, buffer: Data())
                    }
                }
                listener.start(queue: .main)
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(300)) } catch { return }
                    self?.finish(.failure(ChatGPTSignInError("No sign-in callback arrived within five minutes.")))
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    private func receive(_ connection: NWConnection, auth: ChatGPTAuthorization, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] chunk, _, done, error in
            Task { @MainActor in
                guard let self, let port = self.listener?.port?.rawValue else { return }
                let data = buffer + (chunk ?? Data())
                if error == nil, data.count <= 16384 {
                    if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                        let request = String(decoding: data[..<end.lowerBound], as: UTF8.self)
                        do {
                            if let grant = try auth.grant(request: request, port: port) {
                                self.finish(.success(grant))
                                return
                            }
                        } catch { self.finish(.failure(error)); return }
                    } else if !done {
                        self.receive(connection, auth: auth, buffer: data)
                        return
                    }
                }
                connection.cancel()
                self.connections.removeAll { $0 === connection }
            }
        }
    }

    private func finish(_ result: Result<ChatGPTAuthorization.Grant, Error>) {
        guard let continuation = pending else { return }
        pending = nil
        timeout?.cancel()
        listener?.cancel()
        listener = nil
        for connection in connections { connection.cancel() }
        connections.removeAll()
        session?.cancel()
        session = nil
        continuation.resume(with: result)
    }
}
