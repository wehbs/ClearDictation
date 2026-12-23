import CryptoKit
import Foundation
import os

/// Streams large release archives to a `.partial` file with HTTP `Range` resume,
/// automatic recovery from clean premature EOFs and transient network drops,
/// redirect header preservation, and captive-portal/content-length validation.
internal enum ResumableArchiveDownloader {
    enum DownloadError: Error, Equatable, Sendable {
        case badStatus(Int)
        case oversizedResponse(got: Int64, expected: Int64)
        case interrupted(received: Int64, expected: Int64)
        case unexpectedResponse
    }

    struct RetryPolicy: Sendable {
        let maxConsecutiveZeroProgressRetries: Int
        let maxSegments: Int
        let maxFullRestarts: Int
        let initialBackoffNanoseconds: UInt64
        let maxBackoffNanoseconds: UInt64
        let progressResumeDelayNanoseconds: UInt64

        static let `default` = RetryPolicy(
            maxConsecutiveZeroProgressRetries: 5,
            maxSegments: 64,
            maxFullRestarts: 1,
            initialBackoffNanoseconds: 1_000_000_000,
            maxBackoffNanoseconds: 15_000_000_000,
            progressResumeDelayNanoseconds: 500_000_000
        )

        func zeroProgressDelayNanoseconds(attempt: Int) -> UInt64 {
            guard attempt > 0, initialBackoffNanoseconds > 0 else { return 0 }
            let shift = min(attempt - 1, 10)
            let scaled = initialBackoffNanoseconds &<< UInt64(shift)
            return min(maxBackoffNanoseconds, max(initialBackoffNanoseconds, scaled))
        }
    }

    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "ArchiveDownload")

    /// Dedicated ephemeral `URLSession` for multi-hundred-MB model archive downloads.
    /// Avoids polluting `URLCache.shared` and detects silently stalled connections within 45 s
    /// so the resumable loop can reconnect from the exact saved byte offset.
    static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 60 * 60 * 2
        config.httpMaximumConnectionsPerHost = 4
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        return URLSession(configuration: config)
    }()

    @discardableResult
    static func download(
        from url: URL,
        to partial: URL,
        expectedBytes: Int64,
        session: URLSession = defaultSession,
        retryPolicy: RetryPolicy = .default,
        progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in },
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) async throws -> String? {
        guard expectedBytes > 0 else {
            throw DownloadError.unexpectedResponse
        }
        let fm = FileManager.default
        if let existing = CohereNanoModelStore.fileSize(of: partial), existing > expectedBytes {
            try? fm.removeItem(at: partial)
        }

        let initialOffset = CohereNanoModelStore.fileSize(of: partial) ?? 0
        if initialOffset == expectedBytes {
            progress(expectedBytes, expectedBytes)
            return nil
        }
        if initialOffset > 0 {
            progress(initialOffset, expectedBytes)
        }

        var segmentsAttempted = 0
        var consecutiveZeroProgressRetries = 0
        var fullRestarts = 0
        // Incrementally hash downloads that start from byte 0 (including multi-segment HTTP Range
        // resumes within the same transfer) so callers skip a redundant full-file SHA-256 disk read.
        var runningHasher: (hasher: SHA256, hashedBytes: Int64)? = initialOffset == 0 ? (SHA256(), 0) : nil

        while true {
            try Task.checkCancellation()

            let offset = CohereNanoModelStore.fileSize(of: partial) ?? 0
            if offset == expectedBytes {
                progress(expectedBytes, expectedBytes)
                if let finalHash = runningHasher, finalHash.hashedBytes == expectedBytes {
                    return finalHash.hasher.finalize().map { String(format: "%02x", $0) }.joined()
                }
                return nil
            }
            if offset > expectedBytes {
                try? fm.removeItem(at: partial)
                throw DownloadError.oversizedResponse(got: offset, expected: expectedBytes)
            }

            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if offset > 0 {
                request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
            }

            let segmentInitialHasher: (SHA256, Int64)?
            if offset == 0 {
                segmentInitialHasher = (SHA256(), 0)
            } else if let activeHash = runningHasher, activeHash.hashedBytes == offset {
                segmentInitialHasher = activeHash
            } else {
                segmentInitialHasher = nil
            }
            // Hand ownership of the hasher to this attempt so any unexpected bail invalidates it cleanly.
            runningHasher = nil

            let attempt = ArchiveSegmentTransfer(
                url: partial,
                offset: offset,
                expected: expectedBytes,
                initialHasher: segmentInitialHasher,
                progress: progress
            )

            let attemptError: Error?
            do {
                try await attempt.run(request, session: session)
                attemptError = nil
            } catch {
                if Task.isCancelled || error is CancellationError || isCancelledURLError(error) {
                    throw CancellationError()
                }
                attemptError = error
            }

            try Task.checkCancellation()

            let bytesAfter = CohereNanoModelStore.fileSize(of: partial) ?? 0
            if let updatedHash = attempt.takeHasher(), updatedHash.hashedBytes == bytesAfter {
                runningHasher = updatedHash
            } else {
                runningHasher = nil
            }
            if bytesAfter > offset {
                progress(min(bytesAfter, expectedBytes), expectedBytes)
            }

            if attemptError == nil && bytesAfter == expectedBytes {
                progress(expectedBytes, expectedBytes)
                if let finalHash = runningHasher, finalHash.hashedBytes == expectedBytes {
                    return finalHash.hasher.finalize().map { String(format: "%02x", $0) }.joined()
                }
                return nil
            }
            if let attemptError,
               bytesAfter == expectedBytes,
               !(attemptError is DownloadError),
               isRetryableNetworkError(attemptError) {
                progress(expectedBytes, expectedBytes)
                if let finalHash = runningHasher, finalHash.hashedBytes == expectedBytes {
                    return finalHash.hasher.finalize().map { String(format: "%02x", $0) }.joined()
                }
                return nil
            }

            if let downloadError = attemptError as? DownloadError {
                switch downloadError {
                case .oversizedResponse, .unexpectedResponse:
                    throw downloadError
                case .badStatus(416):
                    if offset > 0 && fullRestarts < retryPolicy.maxFullRestarts {
                        fullRestarts += 1
                        try? fm.removeItem(at: partial)
                        progress(0, expectedBytes)
                        logger.notice("Received HTTP 416 at offset \(offset); restarting download from 0")
                        if retryPolicy.progressResumeDelayNanoseconds > 0 {
                            try await sleep(retryPolicy.progressResumeDelayNanoseconds)
                        }
                        continue
                    }
                    throw downloadError
                case .badStatus(let status):
                    guard isRetryableHTTPStatus(status) else {
                        throw downloadError
                    }
                case .interrupted:
                    break
                }
            } else if let attemptError, !isRetryableNetworkError(attemptError) {
                throw attemptError
            }

            // If we asked for a Range resume (offset > 0), the server ignored Range and sent 200 OK
            // (truncating back to 0), AND the stream still ended short, cap full restarts so we
            // don't burn bandwidth re-downloading from 0 repeatedly on a Range-stripping proxy.
            let restartedFromZero = (offset > 0 && attempt.didResetToZero)
            if restartedFromZero {
                fullRestarts += 1
                if fullRestarts > retryPolicy.maxFullRestarts {
                    throw DownloadError.interrupted(received: bytesAfter, expected: expectedBytes)
                }
            }

            let madeForwardProgress = !restartedFromZero && bytesAfter > offset
            if madeForwardProgress {
                consecutiveZeroProgressRetries = 0
                segmentsAttempted += 1
                if segmentsAttempted >= retryPolicy.maxSegments {
                    logger.error("Reached max resume segments (\(retryPolicy.maxSegments)) at \(bytesAfter)/\(expectedBytes) bytes")
                    throw DownloadError.interrupted(received: bytesAfter, expected: expectedBytes)
                }
                logger.info("Resuming download at \(bytesAfter)/\(expectedBytes) bytes (segment \(segmentsAttempted + 1), error: \(attemptError?.localizedDescription ?? "premature EOF", privacy: .public))")
                if retryPolicy.progressResumeDelayNanoseconds > 0 {
                    try await sleep(retryPolicy.progressResumeDelayNanoseconds)
                }
            } else {
                consecutiveZeroProgressRetries += 1
                let maxZeroRetries: Int
                if bytesAfter == 0, let attemptError, isImmediateOfflineError(attemptError) {
                    maxZeroRetries = min(1, retryPolicy.maxConsecutiveZeroProgressRetries)
                } else {
                    maxZeroRetries = retryPolicy.maxConsecutiveZeroProgressRetries
                }
                if consecutiveZeroProgressRetries > maxZeroRetries {
                    logger.error("Exhausted retries at \(bytesAfter)/\(expectedBytes) bytes (error: \(attemptError?.localizedDescription ?? "premature EOF", privacy: .public))")
                    if bytesAfter > 0 {
                        throw DownloadError.interrupted(received: bytesAfter, expected: expectedBytes)
                    }
                    if let attemptError {
                        throw attemptError
                    }
                    throw DownloadError.interrupted(received: 0, expected: expectedBytes)
                }
                let delay = retryPolicy.zeroProgressDelayNanoseconds(attempt: consecutiveZeroProgressRetries)
                logger.info("Retry \(consecutiveZeroProgressRetries)/\(retryPolicy.maxConsecutiveZeroProgressRetries) at \(bytesAfter)/\(expectedBytes) bytes after \(delay / 1_000_000)ms")
                if delay > 0 {
                    try await sleep(delay)
                }
            }
        }
    }

    static func parseContentRange(_ raw: String) -> (start: Int64, end: Int64, total: Int64?)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 6, trimmed.prefix(6).lowercased() == "bytes " else {
            return nil
        }
        let spec = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let parts = spec.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let rangeParts = parts[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard rangeParts.count == 2,
              let start = Int64(rangeParts[0]),
              let end = Int64(rangeParts[1]),
              start >= 0,
              end >= start else {
            return nil
        }
        let totalPart = parts[1]
        if totalPart == "*" {
            return (start, end, nil)
        }
        guard let total = Int64(totalPart), total > end else {
            return nil
        }
        return (start, end, total)
    }

    private static func isCancelledURLError(_ error: Error) -> Bool {
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    private static func isRetryableHTTPStatus(_ status: Int) -> Bool {
        status == 408 || status == 429 || (500...599).contains(status)
    }

    private static func isRetryableNetworkError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut,
                 .networkConnectionLost,
                 .notConnectedToInternet,
                 .cannotConnectToHost,
                 .cannotFindHost,
                 .dnsLookupFailed,
                 .internationalRoamingOff,
                 .callIsActive,
                 .dataNotAllowed,
                 .resourceUnavailable,
                 .secureConnectionFailed,
                 .cannotLoadFromNetwork,
                 .badServerResponse,
                 .zeroByteResource:
                return true
            default:
                return false
            }
        }
        if let posixError = error as? POSIXError {
            switch posixError.code {
            case .ECONNRESET, .ECONNABORTED, .ETIMEDOUT, .EPIPE, .ENETDOWN, .ENETRESET, .ENETUNREACH, .EHOSTUNREACH:
                return true
            default:
                return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return isRetryableNetworkError(URLError(URLError.Code(rawValue: nsError.code)))
        }
        return false
    }

    private static func isImmediateOfflineError(_ error: Error) -> Bool {
        let code: URLError.Code
        if let urlError = error as? URLError {
            code = urlError.code
        } else {
            let nsError = error as NSError
            guard nsError.domain == NSURLErrorDomain else { return false }
            code = URLError.Code(rawValue: nsError.code)
        }
        switch code {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
            return true
        default:
            return false
        }
    }
}

private final class ArchiveSegmentTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private let offset: Int64
    private let expected: Int64
    private let progress: @Sendable (Int64, Int64) -> Void
    private var handle: FileHandle?
    private var written: Int64 = 0
    private var lastReported: Int64 = -1
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?
    private var isCancelled = false
    private var resetToZero = false
    private var hasher: SHA256?
    private var hashedBytes: Int64 = 0

    var didResetToZero: Bool {
        lock.withLock { resetToZero }
    }

    func takeHasher() -> (hasher: SHA256, hashedBytes: Int64)? {
        lock.withLock {
            guard let active = hasher else { return nil }
            hasher = nil
            return (active, hashedBytes)
        }
    }

    init(
        url: URL,
        offset: Int64,
        expected: Int64,
        initialHasher: (SHA256, Int64)? = nil,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) {
        self.url = url
        self.offset = offset
        self.expected = expected
        self.hasher = initialHasher?.0
        self.hashedBytes = initialHasher?.1 ?? 0
        self.progress = progress
    }

    func run(_ request: URLRequest, session: URLSession) async throws {
        let task = session.dataTask(with: request)
        task.delegate = self
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let shouldResumeTask: Bool = lock.withLock {
                    if isCancelled {
                        return false
                    }
                    self.continuation = continuation
                    return true
                }
                if shouldResumeTask {
                    task.resume()
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            lock.withLock { isCancelled = true }
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let originalWasHTTPS = task.originalRequest?.url?.scheme?.lowercased() == "https"
        let targetIsHTTPS = request.url?.scheme?.lowercased() == "https"
        if originalWasHTTPS && !targetIsHTTPS {
            lock.withLock {
                if failure == nil {
                    failure = ResumableArchiveDownloader.DownloadError.unexpectedResponse
                }
            }
            completionHandler(nil)
            task.cancel()
            return
        }
        var redirected = request
        redirected.cachePolicy = .reloadIgnoringLocalCacheData
        redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 && redirected.value(forHTTPHeaderField: "Range") == nil {
            redirected.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }
        completionHandler(redirected)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let httpResponse = response as? HTTPURLResponse
        let isFileURL = response.url?.isFileURL == true
        let status = httpResponse?.statusCode ?? (isFileURL ? 200 : 0)
        let contentRange = httpResponse?.value(forHTTPHeaderField: "Content-Range")
        let contentEncoding = httpResponse?.value(forHTTPHeaderField: "Content-Encoding")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let mimeType = httpResponse?.mimeType?.lowercased()
        let contentLength = httpResponse?.expectedContentLength ?? NSURLSessionTransferSizeUnknown

        let opened: (allow: Bool, reportOffset: Int64?) = lock.withLock {
            guard !isCancelled, failure == nil else {
                return (false, nil)
            }
            guard status == 200 || status == 206 else {
                failure = ResumableArchiveDownloader.DownloadError.badStatus(status)
                return (false, nil)
            }

            if let contentEncoding, !contentEncoding.isEmpty, contentEncoding != "identity" {
                failure = ResumableArchiveDownloader.DownloadError.unexpectedResponse
                return (false, nil)
            }

            if let mimeType,
               mimeType.hasPrefix("text/")
                || mimeType == "application/xhtml+xml"
                || mimeType == "application/json"
                || mimeType == "application/xml" {
                failure = ResumableArchiveDownloader.DownloadError.unexpectedResponse
                return (false, nil)
            }

            let start: Int64
            let didReset: Bool
            if status == 206 {
                guard offset > 0,
                      let contentRange,
                      let parsed = ResumableArchiveDownloader.parseContentRange(contentRange),
                      parsed.total == nil || parsed.total == expected else {
                    failure = ResumableArchiveDownloader.DownloadError.unexpectedResponse
                    return (false, nil)
                }
                guard parsed.start == offset, parsed.end < expected else {
                    failure = ResumableArchiveDownloader.DownloadError.badStatus(416)
                    return (false, nil)
                }
                // Guard against the partial file being deleted/shrunk before appending — never zero-extend.
                guard (CohereNanoModelStore.fileSize(of: url) ?? 0) >= offset else {
                    failure = ResumableArchiveDownloader.DownloadError.badStatus(416)
                    return (false, nil)
                }
                start = offset
                didReset = false
            } else {
                if contentLength != NSURLSessionTransferSizeUnknown && contentLength >= 0 && contentLength != expected {
                    if offset == 0 && contentLength > expected {
                        failure = ResumableArchiveDownloader.DownloadError.oversizedResponse(
                            got: contentLength,
                            expected: expected
                        )
                    } else {
                        failure = ResumableArchiveDownloader.DownloadError.unexpectedResponse
                    }
                    return (false, nil)
                }
                start = 0
                didReset = offset > 0
                if didReset {
                    resetToZero = true
                }
            }

            do {
                let fm = FileManager.default
                if !fm.fileExists(atPath: url.path) {
                    _ = fm.createFile(atPath: url.path, contents: nil)
                }
                let handle = try FileHandle(forWritingTo: url)
                try handle.truncate(atOffset: UInt64(start))
                _ = try handle.seekToEnd()
                written = start
                lastReported = start
                if start == 0 {
                    hasher = SHA256()
                    hashedBytes = 0
                } else if hashedBytes != start {
                    hasher = nil
                    hashedBytes = 0
                }
                self.handle = handle
                let reportOffset: Int64? = (start > 0 || didReset) ? start : nil
                return (true, reportOffset)
            } catch {
                hasher = nil
                failure = error
                return (false, nil)
            }
        }

        if opened.allow, let reportOffset = opened.reportOffset {
            progress(reportOffset, expected)
        }
        completionHandler(opened.allow ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (report, shouldCancel): (Int64?, Bool) = lock.withLock {
            guard !isCancelled, failure == nil, let handle else { return (nil, false) }
            let next = written + Int64(data.count)
            guard next <= expected else {
                failure = ResumableArchiveDownloader.DownloadError.oversizedResponse(
                    got: next,
                    expected: expected
                )
                try? handle.close()
                self.handle = nil
                return (nil, true)
            }
            do {
                try handle.write(contentsOf: data)
            } catch {
                hasher = nil
                failure = error
                try? handle.close()
                self.handle = nil
                return (nil, true)
            }
            if hasher != nil {
                hasher?.update(data: data)
                hashedBytes = next
            }
            written = next
            let step = max(Int64(1), expected / 200)
            guard written - lastReported >= step || written == expected else { return (nil, false) }
            lastReported = written
            return (written, false)
        }
        if shouldCancel {
            dataTask.cancel()
        } else if let report {
            progress(report, expected)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, result): (CheckedContinuation<Void, Error>?, Error?) = lock.withLock {
            try? handle?.close()
            handle = nil
            let continuation = self.continuation
            self.continuation = nil
            if isCancelled {
                return (continuation, CancellationError())
            }
            return (continuation, failure ?? error)
        }
        if let result {
            continuation?.resume(throwing: result)
        } else {
            continuation?.resume()
        }
    }
}
