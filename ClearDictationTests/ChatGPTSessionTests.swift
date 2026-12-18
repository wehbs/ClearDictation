import Foundation
import os
import Testing
@testable import ClearDictationKit

private final class PlanProtocol: URLProtocol, @unchecked Sendable {
    struct State {
        var replies: [(Int, String)] = []
        var requests: [URLRequest] = []
    }
    static let state = OSAllocatedUnfairLock(initialState: State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.state.withLock { state in
            state.requests.append(request)
            return state.replies.isEmpty ? (500, "") : state.replies.removeFirst()
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: nil,
            headerFields: ["Content-Type": reply.1.hasPrefix("data:") ? "text/event-stream" : "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct ChatGPTSessionTests {
    private final class Fixture: Sendable {
        let session: URLSession
        let store: ChatGPTSessionStore
        let plan, api: SharedKeychain
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        init(seconds: Int = 3600, replies: [(Int, String)]) throws {
            PlanProtocol.state.withLock { $0 = PlanProtocol.State(replies: replies) }
            let service = "test.clear.\(UUID())"
            plan = SharedKeychain(service: service, account: "chatgpt.session")
            api = SharedKeychain(service: service)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [PlanProtocol.self]
            session = URLSession(configuration: config)
            store = ChatGPTSessionStore(keychain: plan, lockURL: file, session: session)
            try api.saveOpenAIAPIKey("api-key")
            try store.connect(.init(access_token: "plan", refresh_token: "refresh", expires_in: seconds,
                                    scope: "resource.invoke chatgpt.tokens.use.direct", id_token: nil),
                              clientID: "client", account: "tester")
        }

        deinit {
            session.invalidateAndCancel()
            try? plan.deleteValue()
            try? api.deleteOpenAIAPIKey()
            try? FileManager.default.removeItem(at: file)
        }

        func clean() async throws -> String {
            var config = DictationConfig.default
            config.provider = .chatGPT
            return try await OpenAIResponsesClient.cleanTextStreaming(
                "hi there", config: config, apiKey: "api-key", session: session, chatGPTStore: store
            ).text
        }
    }

    @Test func sharedRefreshAndSignOut() async throws {
        let f = try Fixture(seconds: 1, replies: [
            (200, #"{"access_token":"new","refresh_token":"rotated","expires_in":3600}"#), (200, "")
        ])
        let keyboard = ChatGPTSessionStore(keychain: f.plan, lockURL: f.file, session: f.session)
        async let first = f.store.accessToken()
        async let second = keyboard.accessToken()
        let values = try await [first, second]
        #expect(values == ["new", "new"])
        #expect(f.plan.loadValue()?.contains("rotated") == true)
        try keyboard.pause(.signIn, for: "plan")
        #expect(f.store.status.issue == nil)
        #expect(try await f.store.signOut())
        #expect(keyboard.status.account == nil)
        #expect(f.api.loadOpenAIAPIKey() == "api-key")
        #expect(PlanProtocol.state.withLock { $0.requests.map { $0.url?.lastPathComponent } } == ["token", "revoke"])
        await #expect(throws: OpenAIClientError.chatGPT(.signIn)) { _ = try await f.clean() }
    }

    @Test func refreshFailureRecovery() async throws {
        let f = try Fixture(seconds: 1, replies: [(503, "{}"), (400, #"{"error":"invalid_grant"}"#)])
        await #expect(throws: OpenAIClientError.self) { _ = try await f.store.accessToken() }
        #expect(f.store.status.account == "tester")
        await #expect(throws: OpenAIClientError.chatGPT(.signIn)) { _ = try await f.store.accessToken() }
        #expect(f.store.status.account == nil)
    }

    @Test func streamingAndPlanLimits() async throws {
        let delta = "data: " + #"{"type":"response.output_text.delta","delta":"Hi there."}"# + "\n\n"
        let done = "data: " + #"{"type":"response.completed","response":{}}"# + "\n\n"
        let f = try Fixture(replies: [
            (429, #"{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}"#),
            (200, delta), (200, delta + done)
        ])
        await #expect(throws: OpenAIClientError.chatGPT(.usageLimit)) { _ = try await f.clean() }
        #expect(f.store.status.issue == .usageLimit)
        await #expect(throws: OpenAIClientError.chatGPT(.usageLimit)) { _ = try await f.clean() }
        try f.store.resumeUsage()
        await #expect(throws: OpenAIClientError.streamError("ChatGPT stream interrupted.")) { _ = try await f.clean() }
        #expect(try await f.clean() == "Hi there.")
        let requests = PlanProtocol.state.withLock { $0.requests }
        #expect(requests.count == 3)
        for request in requests {
            #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer plan")
        }
    }

    @Test func standardTextBody() throws {
        var config = DictationConfig.default
        config.provider = .chatGPT
        config.customInstructions = "Spell out all months"
        let data = try OpenAIResponsesClient.buildTextCleanupBody(transcript: "hello", config: config)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["model"] as? String == "gpt-6.2-sol")
        #expect(body["service_tier"] as? String == "default")
        #expect((body["reasoning"] as? [String: String])?["effort"] == "low")
        #expect(body["store"] as? Bool == false)
        #expect(body["stream"] as? Bool == true)
        #expect(body["prompt_cache_options"] == nil)
        #expect((body["instructions"] as? String)?.contains(config.customInstructions) == true)
        #expect((body["input"] as? [[String: String]])?.first?["content"]?.contains("hello") == true)
    }
}
