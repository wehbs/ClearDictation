import CryptoKit
import Foundation
import Security
import Testing
import UIKit
@testable import ClearDictation

struct ChatGPTTrialTests {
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
        #expect(throws: TrialFailure.self) { try parse(query + "&client_id=other") }
        #expect(throws: TrialFailure.self) { try parse(query + "&error=access_denied") }
    }

    @Test func comparesIdenticalRequestsExceptForSpeed() throws {
        var baseline: NSDictionary?
        #expect(ChatGPTTrial.Speed.allCases.map(\.rawValue) == ["priority", "fast"])
        for speed in ChatGPTTrial.Speed.allCases {
            let data = try ChatGPTTrial.body(speed: speed)
            var body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(body["model"] as? String == "gpt-6.2-sol")
            #expect(body["store"] as? Bool == false)
            #expect(body["stream"] as? Bool == true)
            #expect(body["reasoning"] as? [String: String] == ["effort": "low"])
            let tier = body.removeValue(forKey: "service_tier") as? String
            #expect(tier == speed.rawValue)
            if let baseline { #expect(baseline.isEqual(to: body)) }
            else { baseline = body as NSDictionary }
        }
        #expect(String(decoding: ChatGPTTrial.form(["code": "a+b&="]), as: UTF8.self) == "code=a%2Bb%26%3D")
    }

    @Test func firstTextAndTierComeFromTheStream() throws {
        var stream = ChatGPTTrial.SampleStream()
        let events = [
            #"data: {"type":"response.created","response":{"service_tier":"fast"}}"#,
            #"data: {"type":"response.output_text.delta","delta":""}"#,
            #"data: {"type":"response.output_text.delta","delta":"Fri"}"#,
            #"data: {"type":"response.output_text.delta","delta":"day."}"#
        ]
        for (i, event) in events.enumerated() {
            let partial = try stream.consume(event, elapsed: .milliseconds(i * 100))
            #expect(partial == nil)
        }
        let completed = #"data: {"type":"response.completed","response":{"service_tier":"default"}}"#
        let measurement = try #require(try stream.consume(completed, elapsed: .milliseconds(1500)))
        #expect(measurement.text == "Friday.")
        #expect(measurement.firstText == .milliseconds(200))
        #expect(measurement.total == .milliseconds(1500))
        #expect(measurement.served == "default")
        let result = SpeedResult(speed: .fast, outcome: .success(measurement))
        #expect(result.summary.contains("Requested: fast · Served: Standard (default)"))
        #expect(result.summary.contains("First text 200 ms  ·  Total 1500 ms"))
    }

    @Test func noTierOrDeltaIsNotGuessed() throws {
        var stream = ChatGPTTrial.SampleStream()
        let completed = #"data: {"type":"response.completed","response":{"output":[{"content":[{"type":"output_text","text":"Friday."}]}]}}"#
        let measurement = try #require(try stream.consume(completed, elapsed: .seconds(1)))
        #expect(measurement.servedName == "Unreported")
        #expect(measurement.firstText == nil)
        #expect(measurement.text == "Friday.")
    }

    @Test func terminalFailureDiscardsPartialText() throws {
        for type in ["response.failed", "response.incomplete", "error"] {
            var stream = ChatGPTTrial.SampleStream()
            _ = try stream.consume(#"data: {"type":"response.output_text.delta","delta":"partial"}"#, elapsed: .seconds(1))
            #expect(throws: TrialFailure.self) {
                try stream.consume("data: {\"type\":\"\(type)\"}", elapsed: .seconds(2))
            }
        }
    }

    @Test @MainActor func rejectedTierDoesNotStopComparisonOrTriggerRetries() async throws {
        let state = TrialState()
        var requests: [ChatGPTTrial.Speed] = []
        try await state.compare { speed in
            requests.append(speed)
            if speed == .priority {
                let data = Data(#"{"error":{"code":"subscription_sharing_unsupported_capability","param":"service_tier","message":"private"}}"#.utf8)
                throw ChatGPTTrial.sampleFailure(data, status: 400)
            }
            return .init(text: "Friday.", served: speed.rawValue, firstText: .milliseconds(100), total: .milliseconds(200))
        }
        #expect(requests == [.priority, .fast])
        #expect(state.results.map(\.speed) == requests)
        #expect(state.results[0].summary.contains("rejected this speed"))
        #expect(!state.results[0].summary.contains("private"))
        #expect(state.results[1].summary.contains("Requested: fast · Served: fast"))
    }

    @Test func priorityAndFastReportTheActualResponseTier() throws {
        var stream = ChatGPTTrial.SampleStream()
        let completed = #"data: {"type":"response.completed","response":{"service_tier":"priority","output":[{"content":[{"type":"output_text","text":"Friday."}]}]}}"#
        let measurement = try #require(try stream.consume(completed, elapsed: .milliseconds(500)))
        for speed in ChatGPTTrial.Speed.allCases {
            let result = SpeedResult(speed: speed, outcome: .success(measurement))
            #expect(result.summary.hasPrefix("Requested: \(speed.rawValue) · Served: priority"))
        }
    }

    @Test func copiedErrorsPreserveTierDiagnosticsAndOmitPrivateFields() {
        let data = Data(#"{"error":{"type":"invalid_request_error","param":"service_tier","code":"invalid_value","message":"Invalid value: 'fast'. Supported values are 'default' and 'priority'. user@example.com Bearer abc123","request_id":"never-copy"}} "#.utf8)
        let failure = ChatGPTTrial.sampleFailure(data, status: 400)
        let result = SpeedResult(speed: .fast, outcome: .failure(failure))
        #expect(result.summary.contains("Requested: fast · HTTP 400"))
        #expect(result.summary.contains("invalid_value · invalid_request_error · service_tier"))
        #expect(result.summary.contains("invalid value fast supported values are default and priority"))
        for value in ["user", "example.com", "abc123", "never-copy", "Bearer"] {
            #expect(!result.summary.lowercased().contains(value.lowercased()))
        }
    }

    @Test func diagnosticSupportsDetailOnlyAndPlainFailures() {
        for body in [
            #"{"detail":"Unsupported service_tier: fast"}"#,
            #"{"detail":[{"loc":["body","service_tier"],"msg":"Unsupported service_tier: fast","type":"literal_error"}]}"#,
            #"Unsupported service_tier: fast"#,
            #"{"response":{"error":{"message":"Unsupported service_tier: fast"}}}"#
        ] {
            let failure = ChatGPTTrial.sampleFailure(Data(body.utf8), status: 400)
            #expect(failure.message.contains("unsupported service_tier fast"))
        }
        let privateBody = #"{"error":{"code":"org-example","type":"account-123","param":"user@example.com","message":"sk-fake-example"}} "#
        let failure = ChatGPTTrial.sampleFailure(Data(privateBody.utf8), status: 400)
        #expect(failure.message == "HTTP 400\nNo shareable error detail.")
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
        #expect(try ChatGPTIdentity.verify(jwt, keys: keys, clientID: "app", nonce: "once") == "user")
        #expect(throws: TrialFailure.self) { try ChatGPTIdentity.verify(jwt, keys: keys, clientID: "other", nonce: "once") }
        #expect(throws: TrialFailure.self) { try ChatGPTIdentity.verify(jwt, keys: keys, clientID: "app", nonce: "twice") }
        #expect(throws: TrialFailure.self) { try ChatGPTIdentity.verify(jwt + "AA", keys: keys, clientID: "app", nonce: "once") }
    }
}
