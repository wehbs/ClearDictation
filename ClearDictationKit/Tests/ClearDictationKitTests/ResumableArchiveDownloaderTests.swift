import CryptoKit
import Foundation
import os
import Testing
@testable import ClearDictationKit

@Suite("ResumableArchiveDownloader")
struct ResumableArchiveDownloaderTests {
    private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
        typealias Handler = @Sendable (URLRequest, StubURLProtocol, any URLProtocolClient) -> Void

        private static let handlers = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])

        static func register(id: String, handler: @escaping Handler) {
            handlers.withLock { $0[id] = handler }
        }

        static func unregister(id: String) {
            _ = handlers.withLock { $0.removeValue(forKey: id) }
        }

        static func makeSession(testID: String) -> URLSession {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            config.httpAdditionalHeaders = ["X-Test-ID": testID]
            return URLSession(configuration: config)
        }

        override class func canInit(with request: URLRequest) -> Bool {
            true
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let client,
                  let testID = request.value(forHTTPHeaderField: "X-Test-ID"),
                  let handler = Self.handlers.withLock({ $0[testID] }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            handler(request, self, client)
        }

        override func stopLoading() {}
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleardictation-dl-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static let fastPolicy = ResumableArchiveDownloader.RetryPolicy(
        maxConsecutiveZeroProgressRetries: 3,
        maxSegments: 16,
        maxFullRestarts: 1,
        initialBackoffNanoseconds: 1_000_000,
        maxBackoffNanoseconds: 4_000_000,
        progressResumeDelayNanoseconds: 500_000
    )

    @Test("fileSize reads fresh disk size on the same URL instance after appending bytes")
    func fileSizeDoesNotReturnStaleCachedURLValue() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let partial = tmp.appendingPathComponent("same-url.zip.partial")
        try Data(repeating: 0x11, count: 1_024).write(to: partial)
        #expect(CohereNanoModelStore.fileSize(of: partial) == 1_024)

        let handle = try FileHandle(forWritingTo: partial)
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0x22, count: 4_096))
        try handle.close()

        // Must NOT return the stale NSURL cached 1,024 size on the same `URL` instance!
        #expect(CohereNanoModelStore.fileSize(of: partial) == 5_120)
        // Directories must return nil rather than inode size.
        #expect(CohereNanoModelStore.fileSize(of: tmp) == nil)
    }

    @Test("parseContentRange validates RFC 9110 byte ranges")
    func contentRangeParsing() {
        let valid = ResumableArchiveDownloader.parseContentRange("bytes 38272928-357301695/357301696")
        #expect(valid?.start == 38_272_928)
        #expect(valid?.end == 357_301_695)
        #expect(valid?.total == 357_301_696)

        let unknownTotal = ResumableArchiveDownloader.parseContentRange("Bytes 100-199/*")
        #expect(unknownTotal?.start == 100)
        #expect(unknownTotal?.end == 199)
        #expect(unknownTotal?.total == nil)

        #expect(ResumableArchiveDownloader.parseContentRange("items 0-10/20") == nil)
        #expect(ResumableArchiveDownloader.parseContentRange("bytes 50-40/100") == nil)
        #expect(ResumableArchiveDownloader.parseContentRange("bytes 0-100/100") == nil)
        #expect(ResumableArchiveDownloader.parseContentRange("bytes */100") == nil)
    }

    @Test("Automatically resumes via HTTP Range when server closes stream early without error (premature EOF)")
    func resumesAcrossCleanPrematureEOFs() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let payload = Data((0..<90_000).map { UInt8(($0 &* 31 &+ 7) & 0xFF) })
        let testID = UUID().uuidString
        let rangesSeen = OSAllocatedUnfairLock<[String?]>(initialState: [])

        StubURLProtocol.register(id: testID) { request, proto, client in
            let range = request.value(forHTTPHeaderField: "Range")
            rangesSeen.withLock { $0.append(range) }
            #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")

            let url = request.url!
            if range == nil {
                // Segment 1: 200 OK advertising full Content-Length, but closes cleanly after 30,000 bytes!
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/2",
                    headerFields: [
                        "Content-Type": "application/octet-stream",
                        "Content-Length": "\(payload.count)",
                    ]
                )!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: payload.subdata(in: 0..<30_000))
                client.urlProtocolDidFinishLoading(proto)
            } else if range == "bytes=30000-" {
                // Segment 2: 206 Partial Content, closes cleanly after another 35,000 bytes!
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 206,
                    httpVersion: "HTTP/2",
                    headerFields: [
                        "Content-Type": "application/octet-stream",
                        "Content-Range": "bytes 30000-\(payload.count - 1)/\(payload.count)",
                        "Content-Length": "\(payload.count - 30_000)",
                    ]
                )!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: payload.subdata(in: 30_000..<65_000))
                client.urlProtocolDidFinishLoading(proto)
            } else if range == "bytes=65000-" {
                // Segment 3: finishes remaining 25,000 bytes.
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 206,
                    httpVersion: "HTTP/2",
                    headerFields: [
                        "Content-Type": "application/octet-stream",
                        "Content-Range": "bytes 65000-\(payload.count - 1)/\(payload.count)",
                        "Content-Length": "\(payload.count - 65_000)",
                    ]
                )!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: payload.subdata(in: 65_000..<payload.count))
                client.urlProtocolDidFinishLoading(proto)
            } else {
                client.urlProtocol(proto, didFailWithError: URLError(.badServerResponse))
            }
        }
        defer { StubURLProtocol.unregister(id: testID) }

        let release = CohereNanoModelStore.Release(
            tag: "test-eof",
            asset: "test.zip",
            bytes: Int64(payload.count),
            sha256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        )
        let partial = tmp.appendingPathComponent("test.zip.partial")
        let session = StubURLProtocol.makeSession(testID: testID)
        let lastProgress = OSAllocatedUnfairLock<Int64>(initialState: 0)

        try await CohereNanoInstaller.fetchArchive(
            release: release,
            to: partial,
            session: session,
            retryPolicy: Self.fastPolicy,
            progress: { received, _ in
                lastProgress.withLock { $0 = max($0, received) }
            },
            sleep: { _ in }
        )

        #expect(rangesSeen.withLock { $0 } == [nil, "bytes=30000-", "bytes=65000-"])
        #expect(lastProgress.withLock { $0 } == Int64(payload.count))
        #expect(try Data(contentsOf: partial) == payload)
    }

    @Test("Retries transient network drops and 503 errors with backoff and resumes from saved offset")
    func retriesTransientNetworkDropsAnd503() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let payload = Data((0..<40_000).map { UInt8(($0 &* 17 &+ 3) & 0xFF) })
        let testID = UUID().uuidString
        let attemptCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let sleeps = OSAllocatedUnfairLock<[UInt64]>(initialState: [])

        StubURLProtocol.register(id: testID) { request, proto, client in
            let n = attemptCount.withLock { count -> Int in
                count += 1
                return count
            }
            let url = request.url!
            switch n {
            case 1:
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/2",
                    headerFields: [
                        "Content-Type": "application/octet-stream",
                        "Content-Length": "\(payload.count)",
                    ]
                )!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: payload.subdata(in: 0..<15_000))
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(25)) {
                    client.urlProtocol(proto, didFailWithError: URLError(.networkConnectionLost))
                }
            case 2:
                #expect(request.value(forHTTPHeaderField: "Range") == "bytes=15000-")
                client.urlProtocol(proto, didFailWithError: URLError(.notConnectedToInternet))
            case 3:
                #expect(request.value(forHTTPHeaderField: "Range") == "bytes=15000-")
                let response = HTTPURLResponse(url: url, statusCode: 503, httpVersion: "HTTP/2", headerFields: nil)!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocolDidFinishLoading(proto)
            case 4:
                #expect(request.value(forHTTPHeaderField: "Range") == "bytes=15000-")
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 206,
                    httpVersion: "HTTP/2",
                    headerFields: [
                        "Content-Type": "application/octet-stream",
                        "Content-Range": "bytes 15000-\(payload.count - 1)/\(payload.count)",
                        "Content-Length": "\(payload.count - 15_000)",
                    ]
                )!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: payload.subdata(in: 15_000..<payload.count))
                client.urlProtocolDidFinishLoading(proto)
            default:
                client.urlProtocol(proto, didFailWithError: URLError(.badServerResponse))
            }
        }
        defer { StubURLProtocol.unregister(id: testID) }

        let release = LocalCleanupModelStore.Release(
            tag: "test-retry",
            asset: "local.zip",
            bytes: Int64(payload.count),
            sha256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        )
        let partial = tmp.appendingPathComponent("local.zip.partial")
        let session = StubURLProtocol.makeSession(testID: testID)

        try await LocalCleanupInstaller.fetchArchive(
            release: release,
            to: partial,
            session: session,
            retryPolicy: Self.fastPolicy,
            sleep: { ns in sleeps.withLock { $0.append(ns) } }
        )

        #expect(attemptCount.withLock { $0 } == 4)
        #expect(sleeps.withLock { $0 } == [500_000, 1_000_000, 2_000_000])
        #expect(try Data(contentsOf: partial) == payload)
    }

    @Test("Exhausted retries preserve partial file for manual resume instead of deleting progress")
    func preservesPartialFileWhenRetriesExhausted() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let payload = Data((0..<50_000).map { UInt8(($0 &* 13) & 0xFF) })
        let testID = UUID().uuidString
        let phase = OSAllocatedUnfairLock<Int>(initialState: 0)

        StubURLProtocol.register(id: testID) { request, proto, client in
            let currentPhase = phase.withLock { val -> Int in
                val += 1
                return val
            }
            let url = request.url!
            if currentPhase == 1 {
                // Initial attempt sends 20,000 bytes then closes cleanly.
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/2",
                    headerFields: [
                        "Content-Type": "application/octet-stream",
                        "Content-Length": "\(payload.count)",
                    ]
                )!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: payload.subdata(in: 0..<20_000))
                client.urlProtocolDidFinishLoading(proto)
            } else if currentPhase <= 5 {
                // All subsequent auto-retries fail with timeout.
                client.urlProtocol(proto, didFailWithError: URLError(.timedOut))
            } else {
                // User manually taps Resume later: receives exact Range header and completes!
                #expect(request.value(forHTTPHeaderField: "Range") == "bytes=20000-")
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 206,
                    httpVersion: "HTTP/2",
                    headerFields: [
                        "Content-Type": "application/octet-stream",
                        "Content-Range": "bytes 20000-\(payload.count - 1)/\(payload.count)",
                        "Content-Length": "\(payload.count - 20_000)",
                    ]
                )!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: payload.subdata(in: 20_000..<payload.count))
                client.urlProtocolDidFinishLoading(proto)
            }
        }
        defer { StubURLProtocol.unregister(id: testID) }

        let release = CohereNanoModelStore.Release(
            tag: "test-preserve",
            asset: "preserve.zip",
            bytes: Int64(payload.count),
            sha256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        )
        let root = tmp.appendingPathComponent("models", isDirectory: true)
        let partial = CohereNanoInstaller.partialURL(for: release, in: root)
        let session = StubURLProtocol.makeSession(testID: testID)

        // First install run: exhausts auto-retries and throws downloadInterrupted while preserving partial.
        do {
            _ = try await CohereNanoInstaller.install(
                release: release,
                root: root,
                fetch: { partialURL in
                    try await CohereNanoInstaller.fetchArchive(
                        release: release,
                        to: partialURL,
                        session: session,
                        retryPolicy: Self.fastPolicy,
                        sleep: { _ in }
                    )
                },
                freeDiskSpace: { _ in CohereNanoInstaller.freeSpaceNeeded * 2 }
            )
            Issue.record("Expected downloadInterrupted error")
        } catch let error as CohereNanoInstaller.InstallError {
            #expect(error == .downloadInterrupted(received: 20_000, expected: Int64(payload.count)))
            let desc = error.localizedDescription
            #expect(desc.contains("resume"))
            #expect(!desc.contains("20000 bytes"))
        }

        // Critical: 20,000 bytes MUST still be intact on disk!
        #expect(CohereNanoModelStore.fileSize(of: partial) == 20_000)

        // Second fetchArchive call (manual retry): resumes from 20,000 and finishes!
        try await CohereNanoInstaller.fetchArchive(
            release: release,
            to: partial,
            session: session,
            retryPolicy: Self.fastPolicy,
            sleep: { _ in }
        )
        #expect(try Data(contentsOf: partial) == payload)
    }

    @Test("Captive portal HTML 200 response fails cleanly without corrupting existing partial file")
    func captivePortalPreservesPartial() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let existingPartial = Data(repeating: 0xAB, count: 12_345)
        let partial = tmp.appendingPathComponent("captive.zip.partial")
        try existingPartial.write(to: partial)

        let testID = UUID().uuidString
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        StubURLProtocol.register(id: testID) { request, proto, client in
            attempts.withLock { $0 += 1 }
            let html = Data("<html><body>Sign in to Hotel Wi-Fi</body></html>".utf8)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "text/html; charset=utf-8",
                    "Content-Length": "\(html.count)",
                ]
            )!
            client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(proto, didLoad: html)
            client.urlProtocolDidFinishLoading(proto)
        }
        defer { StubURLProtocol.unregister(id: testID) }

        let release = CohereNanoModelStore.Release(
            tag: "test-captive",
            asset: "captive.zip",
            bytes: 100_000,
            sha256: String(repeating: "0", count: 64)
        )
        let session = StubURLProtocol.makeSession(testID: testID)

        await #expect(throws: CohereNanoInstaller.InstallError.unexpectedResponse) {
            try await CohereNanoInstaller.fetchArchive(
                release: release,
                to: partial,
                session: session,
                retryPolicy: Self.fastPolicy,
                sleep: { _ in }
            )
        }

        // Fails immediately without retrying and leaves saved partial untouched.
        #expect(attempts.withLock { $0 } == 1)
        #expect(try Data(contentsOf: partial) == existingPartial)
    }

    @Test("HTTP 416 on stale partial restarts cleanly from byte 0 once")
    func recoversFromHTTP416Once() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let payload = Data((0..<8_000).map { UInt8($0 & 0xFF) })
        let partial = tmp.appendingPathComponent("stale.zip.partial")
        try Data(repeating: 0xFF, count: 4_000).write(to: partial)

        let testID = UUID().uuidString
        let rangesSeen = OSAllocatedUnfairLock<[String?]>(initialState: [])
        StubURLProtocol.register(id: testID) { request, proto, client in
            let range = request.value(forHTTPHeaderField: "Range")
            rangesSeen.withLock { $0.append(range) }
            let url = request.url!
            if range != nil {
                let response = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/2", headerFields: nil)!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocolDidFinishLoading(proto)
            } else {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/2",
                    headerFields: [
                        "Content-Type": "application/octet-stream",
                        "Content-Length": "\(payload.count)",
                    ]
                )!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: payload)
                client.urlProtocolDidFinishLoading(proto)
            }
        }
        defer { StubURLProtocol.unregister(id: testID) }

        let release = CohereNanoModelStore.Release(
            tag: "test-416",
            asset: "stale.zip",
            bytes: Int64(payload.count),
            sha256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        )
        let session = StubURLProtocol.makeSession(testID: testID)

        try await CohereNanoInstaller.fetchArchive(
            release: release,
            to: partial,
            session: session,
            retryPolicy: Self.fastPolicy,
            sleep: { _ in }
        )

        #expect(rangesSeen.withLock { $0 } == ["bytes=4000-", nil])
        #expect(try Data(contentsOf: partial) == payload)
    }

    @Test("Oversized stream rejects download and installer discards corrupt partial")
    func oversizedStreamDiscardsPartial() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let expectedBytes: Int64 = 5_000
        let oversized = Data(repeating: 0x42, count: 6_000)
        let testID = UUID().uuidString

        StubURLProtocol.register(id: testID) { request, proto, client in
            // Omit Content-Length (chunked) so oversized payload triggers in didReceive data.
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/2",
                headerFields: ["Content-Type": "application/octet-stream"]
            )!
            client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(proto, didLoad: oversized)
            client.urlProtocolDidFinishLoading(proto)
        }
        defer { StubURLProtocol.unregister(id: testID) }

        let release = CohereNanoModelStore.Release(
            tag: "test-oversized",
            asset: "oversized.zip",
            bytes: expectedBytes,
            sha256: String(repeating: "0", count: 64)
        )
        let root = tmp.appendingPathComponent("models", isDirectory: true)
        let partial = CohereNanoInstaller.partialURL(for: release, in: root)
        let session = StubURLProtocol.makeSession(testID: testID)

        await #expect(throws: CohereNanoInstaller.InstallError.sizeMismatch(got: 6_000, expected: expectedBytes)) {
            _ = try await CohereNanoInstaller.install(
                release: release,
                root: root,
                fetch: { partialURL in
                    try await CohereNanoInstaller.fetchArchive(
                        release: release,
                        to: partialURL,
                        session: session,
                        retryPolicy: Self.fastPolicy,
                        sleep: { _ in }
                    )
                },
                freeDiskSpace: { _ in CohereNanoInstaller.freeSpaceNeeded * 2 }
            )
        }

        #expect(!FileManager.default.fileExists(atPath: partial.path))
    }

    @Test("Range-ignoring server that keeps truncating stops after full-restart cap without infinite loop")
    func capsFullRestartsWhenServerIgnoresRange() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let expectedBytes: Int64 = 20_000
        let partial = tmp.appendingPathComponent("norange.zip.partial")
        try Data(repeating: 0x11, count: 5_000).write(to: partial)

        let testID = UUID().uuidString
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        StubURLProtocol.register(id: testID) { request, proto, client in
            attempts.withLock { $0 += 1 }
            // Ignores Range header and always returns 200 OK truncated at 8,000 bytes.
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/2",
                headerFields: [
                    "Content-Type": "application/octet-stream",
                    "Content-Length": "\(expectedBytes)",
                ]
            )!
            client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(proto, didLoad: Data(repeating: 0x22, count: 8_000))
            client.urlProtocolDidFinishLoading(proto)
        }
        defer { StubURLProtocol.unregister(id: testID) }

        let release = CohereNanoModelStore.Release(
            tag: "test-norange",
            asset: "norange.zip",
            bytes: expectedBytes,
            sha256: String(repeating: "0", count: 64)
        )
        let session = StubURLProtocol.makeSession(testID: testID)

        await #expect(throws: CohereNanoInstaller.InstallError.downloadInterrupted(received: 8_000, expected: expectedBytes)) {
            try await CohereNanoInstaller.fetchArchive(
                release: release,
                to: partial,
                session: session,
                retryPolicy: Self.fastPolicy,
                sleep: { _ in }
            )
        }

        // Attempt 1 resets 5,000 -> 0 -> writes 8,000 (fullRestarts = 1),
        // Attempt 2 resets 8,000 -> 0 -> writes 8,000 (fullRestarts = 2 > maxFullRestarts=1) -> stops!
        #expect(attempts.withLock { $0 } == 2)
        session.finishTasksAndInvalidate()
    }

    @Test("Redirects preserve Range and Accept-Encoding headers and block HTTPS-to-HTTP downgrades")
    func redirectHeaderPreservationAndDowngradeBlock() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let payload = Data((0..<12_000).map { UInt8(($0 &* 29) & 0xFF) })
        let partial = tmp.appendingPathComponent("redir.zip.partial")
        try payload.subdata(in: 0..<4_000).write(to: partial)

        // 1. HTTPS -> HTTPS 302 redirect preserves Range + Accept-Encoding: identity and completes.
        let testID = UUID().uuidString
        let redirectedRange = OSAllocatedUnfairLock<String?>(initialState: nil)
        let redirectedEncoding = OSAllocatedUnfairLock<String?>(initialState: nil)
        StubURLProtocol.register(id: testID) { request, proto, client in
            let url = request.url!
            if url.host == "github.com" {
                let target = URL(string: "https://release-assets.githubusercontent.com/asset.zip")!
                let redirectResponse = HTTPURLResponse(
                    url: url,
                    statusCode: 302,
                    httpVersion: "HTTP/2",
                    headerFields: ["Location": target.absoluteString]
                )!
                // Simulate a redirect request that strips Range to verify delegate restores it.
                var nextReq = URLRequest(url: target)
                nextReq.setValue(request.value(forHTTPHeaderField: "X-Test-ID"), forHTTPHeaderField: "X-Test-ID")
                client.urlProtocol(proto, wasRedirectedTo: nextReq, redirectResponse: redirectResponse)
            } else {
                redirectedRange.withLock { $0 = request.value(forHTTPHeaderField: "Range") }
                redirectedEncoding.withLock { $0 = request.value(forHTTPHeaderField: "Accept-Encoding") }
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 206,
                    httpVersion: "HTTP/2",
                    headerFields: [
                        "Content-Type": "application/octet-stream",
                        "Content-Range": "bytes 4000-\(payload.count - 1)/\(payload.count)",
                        "Content-Length": "\(payload.count - 4_000)",
                    ]
                )!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: payload.subdata(in: 4_000..<payload.count))
                client.urlProtocolDidFinishLoading(proto)
            }
        }
        defer { StubURLProtocol.unregister(id: testID) }

        let release = CohereNanoModelStore.Release(
            tag: "test-redir",
            asset: "redir.zip",
            bytes: Int64(payload.count),
            sha256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        )
        let session = StubURLProtocol.makeSession(testID: testID)
        defer { session.finishTasksAndInvalidate() }

        try await CohereNanoInstaller.fetchArchive(
            release: release,
            to: partial,
            session: session,
            retryPolicy: Self.fastPolicy,
            sleep: { _ in }
        )
        #expect(redirectedRange.withLock { $0 } == "bytes=4000-")
        #expect(redirectedEncoding.withLock { $0 } == "identity")
        #expect(try Data(contentsOf: partial) == payload)

        // 2. HTTPS -> HTTP redirect downgrade is rejected as unexpectedResponse without wiping partial.
        let downgradePartial = tmp.appendingPathComponent("downgrade.zip.partial")
        let savedPrefix = Data(repeating: 0xCC, count: 2_000)
        try savedPrefix.write(to: downgradePartial)

        let downgradeID = UUID().uuidString
        StubURLProtocol.register(id: downgradeID) { request, proto, client in
            let url = request.url!
            let httpTarget = URL(string: "http://captive.portal.local/login")!
            let redirectResponse = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": httpTarget.absoluteString]
            )!
            var nextReq = URLRequest(url: httpTarget)
            nextReq.setValue(request.value(forHTTPHeaderField: "X-Test-ID"), forHTTPHeaderField: "X-Test-ID")
            client.urlProtocol(proto, wasRedirectedTo: nextReq, redirectResponse: redirectResponse)
        }
        defer { StubURLProtocol.unregister(id: downgradeID) }

        let downgradeSession = StubURLProtocol.makeSession(testID: downgradeID)
        defer { downgradeSession.finishTasksAndInvalidate() }

        await #expect(throws: CohereNanoInstaller.InstallError.unexpectedResponse) {
            try await CohereNanoInstaller.fetchArchive(
                release: release,
                to: downgradePartial,
                session: downgradeSession,
                retryPolicy: Self.fastPolicy,
                sleep: { _ in }
            )
        }
        #expect(try Data(contentsOf: downgradePartial) == savedPrefix)
    }

    @Test("Malformed 206 and non-retryable 404 fail cleanly while preserving saved partial")
    func malformed206AndNonRetryable404PreservePartial() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let savedPrefix = Data(repeating: 0x55, count: 3_000)
        let partial = tmp.appendingPathComponent("bad206.zip.partial")
        try savedPrefix.write(to: partial)

        let release = CohereNanoModelStore.Release(
            tag: "test-malformed",
            asset: "bad206.zip",
            bytes: 10_000,
            sha256: String(repeating: "0", count: 64)
        )

        // 1. 206 missing Content-Range -> unexpectedResponse, partial preserved.
        let bad206ID = UUID().uuidString
        let bad206Attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        StubURLProtocol.register(id: bad206ID) { request, proto, client in
            bad206Attempts.withLock { $0 += 1 }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 206,
                httpVersion: "HTTP/2",
                headerFields: ["Content-Type": "application/octet-stream"]
            )!
            client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocolDidFinishLoading(proto)
        }
        defer { StubURLProtocol.unregister(id: bad206ID) }
        let bad206Session = StubURLProtocol.makeSession(testID: bad206ID)
        defer { bad206Session.finishTasksAndInvalidate() }

        await #expect(throws: CohereNanoInstaller.InstallError.unexpectedResponse) {
            try await CohereNanoInstaller.fetchArchive(
                release: release,
                to: partial,
                session: bad206Session,
                retryPolicy: Self.fastPolicy,
                sleep: { _ in }
            )
        }
        #expect(bad206Attempts.withLock { $0 } == 1)
        #expect(try Data(contentsOf: partial) == savedPrefix)

        // 2. Non-retryable 404 fails in 1 attempt and leaves partial intact.
        let notFoundID = UUID().uuidString
        let notFoundAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        StubURLProtocol.register(id: notFoundID) { request, proto, client in
            notFoundAttempts.withLock { $0 += 1 }
            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/2", headerFields: nil)!
            client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocolDidFinishLoading(proto)
        }
        defer { StubURLProtocol.unregister(id: notFoundID) }
        let notFoundSession = StubURLProtocol.makeSession(testID: notFoundID)
        defer { notFoundSession.finishTasksAndInvalidate() }

        await #expect(throws: CohereNanoInstaller.InstallError.badStatus(404)) {
            try await CohereNanoInstaller.fetchArchive(
                release: release,
                to: partial,
                session: notFoundSession,
                retryPolicy: Self.fastPolicy,
                sleep: { _ in }
            )
        }
        #expect(notFoundAttempts.withLock { $0 } == 1)
        #expect(try Data(contentsOf: partial) == savedPrefix)
    }

    @Test("Trailing network drop after 100% of bytes are written still succeeds, and cancellation aborts cleanly")
    func trailingDropAt100PercentAndCancellation() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let payload = Data((0..<10_000).map { UInt8(($0 &* 7) & 0xFF) })
        let partial = tmp.appendingPathComponent("trail.zip.partial")
        let testID = UUID().uuidString

        StubURLProtocol.register(id: testID) { request, proto, client in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/2",
                headerFields: [
                    "Content-Type": "application/octet-stream",
                    "Content-Length": "\(payload.count)",
                ]
            )!
            client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(proto, didLoad: payload)
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(25)) {
                client.urlProtocol(proto, didFailWithError: URLError(.networkConnectionLost))
            }
        }
        defer { StubURLProtocol.unregister(id: testID) }

        let release = CohereNanoModelStore.Release(
            tag: "test-trail",
            asset: "trail.zip",
            bytes: Int64(payload.count),
            sha256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        )
        let session = StubURLProtocol.makeSession(testID: testID)
        defer { session.finishTasksAndInvalidate() }

        try await CohereNanoInstaller.fetchArchive(
            release: release,
            to: partial,
            session: session,
            retryPolicy: Self.fastPolicy,
            sleep: { _ in }
        )
        #expect(try Data(contentsOf: partial) == payload)

        // Cancellation during retry backoff throws CancellationError immediately.
        let cancelID = UUID().uuidString
        StubURLProtocol.register(id: cancelID) { _, proto, client in
            client.urlProtocol(proto, didFailWithError: URLError(.timedOut))
        }
        defer { StubURLProtocol.unregister(id: cancelID) }
        let cancelSession = StubURLProtocol.makeSession(testID: cancelID)
        defer { cancelSession.finishTasksAndInvalidate() }

        let cancelPartial = tmp.appendingPathComponent("cancel.zip.partial")
        let task = Task {
            try await CohereNanoInstaller.fetchArchive(
                release: release,
                to: cancelPartial,
                session: cancelSession,
                retryPolicy: Self.fastPolicy,
                sleep: { _ in try await Task.sleep(nanoseconds: 5_000_000_000) }
            )
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }

    @Test("Streams SHA-256 across single-pass, multi-segment, and 416-restart downloads, and falls back to disk hash on prior partials")
    func streamingSHA256AcrossTransferModes() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let payload = Data((0..<45_000).map { UInt8(($0 &* 41 &+ 11) & 0xFF) })
        let expectedSHA = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let release = CohereNanoModelStore.Release(
            tag: "test-stream-sha",
            asset: "stream.zip",
            bytes: Int64(payload.count),
            sha256: expectedSHA
        )

        // 1. Multi-segment transfer starting at byte 0 computes the exact streaming SHA-256.
        let multiID = UUID().uuidString
        StubURLProtocol.register(id: multiID) { request, proto, client in
            let url = request.url!
            if request.value(forHTTPHeaderField: "Range") == nil {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/2",
                    headerFields: [
                        "Content-Type": "application/octet-stream",
                        "Content-Length": "\(payload.count)",
                    ]
                )!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: payload.subdata(in: 0..<18_000))
                client.urlProtocolDidFinishLoading(proto)
            } else {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 206,
                    httpVersion: "HTTP/2",
                    headerFields: [
                        "Content-Type": "application/octet-stream",
                        "Content-Range": "bytes 18000-\(payload.count - 1)/\(payload.count)",
                        "Content-Length": "\(payload.count - 18_000)",
                    ]
                )!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: payload.subdata(in: 18_000..<payload.count))
                client.urlProtocolDidFinishLoading(proto)
            }
        }
        defer { StubURLProtocol.unregister(id: multiID) }

        let multiPartial = tmp.appendingPathComponent("multi.zip.partial")
        let multiSession = StubURLProtocol.makeSession(testID: multiID)
        defer { multiSession.finishTasksAndInvalidate() }
        let computedMulti = OSAllocatedUnfairLock<String?>(initialState: nil)
        try await CohereNanoInstaller.fetchArchive(
            release: release,
            to: multiPartial,
            session: multiSession,
            retryPolicy: Self.fastPolicy,
            onSHA256Computed: { digest in computedMulti.withLock { $0 = digest } },
            sleep: { _ in }
        )
        #expect(computedMulti.withLock { $0 } == expectedSHA)
        try CohereNanoInstaller.verify(multiPartial, release: release, precomputedSHA256: computedMulti.withLock { $0 })
        #expect(throws: CohereNanoInstaller.InstallError.checksumMismatch) {
            try CohereNanoInstaller.verify(multiPartial, release: release, precomputedSHA256: String(repeating: "0", count: 64))
        }

        // 2. Resuming a pre-existing partial from disk omits streaming SHA-256 (forces disk verification).
        let resumePartial = tmp.appendingPathComponent("resume.zip.partial")
        try payload.subdata(in: 0..<18_000).write(to: resumePartial)
        let computedResume = OSAllocatedUnfairLock<String?>(initialState: nil)
        try await CohereNanoInstaller.fetchArchive(
            release: release,
            to: resumePartial,
            session: multiSession,
            retryPolicy: Self.fastPolicy,
            onSHA256Computed: { digest in computedResume.withLock { $0 = digest } },
            sleep: { _ in }
        )
        #expect(computedResume.withLock { $0 } == nil)
        try CohereNanoInstaller.verify(resumePartial, release: release, precomputedSHA256: nil)

        // 3. HTTP 416 restart resets to byte 0 and still produces the exact streaming SHA-256.
        let restartPartial = tmp.appendingPathComponent("restart416.zip.partial")
        try Data(repeating: 0xAA, count: 10_000).write(to: restartPartial)
        let restartID = UUID().uuidString
        StubURLProtocol.register(id: restartID) { request, proto, client in
            let url = request.url!
            if request.value(forHTTPHeaderField: "Range") != nil {
                let response = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/2", headerFields: nil)!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocolDidFinishLoading(proto)
            } else {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/2",
                    headerFields: [
                        "Content-Type": "application/octet-stream",
                        "Content-Length": "\(payload.count)",
                    ]
                )!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: payload)
                client.urlProtocolDidFinishLoading(proto)
            }
        }
        defer { StubURLProtocol.unregister(id: restartID) }

        let restartSession = StubURLProtocol.makeSession(testID: restartID)
        defer { restartSession.finishTasksAndInvalidate() }
        let computedRestart = OSAllocatedUnfairLock<String?>(initialState: nil)
        try await CohereNanoInstaller.fetchArchive(
            release: release,
            to: restartPartial,
            session: restartSession,
            retryPolicy: Self.fastPolicy,
            onSHA256Computed: { digest in computedRestart.withLock { $0 = digest } },
            sleep: { _ in }
        )
        #expect(computedRestart.withLock { $0 } == expectedSHA)
    }
}
