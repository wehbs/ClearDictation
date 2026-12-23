import ClearDictationKit
import Foundation
import os
import UIKit

/// Errors produced by `BackgroundModelDownloadService`, mapped cleanly onto each installer's
/// user-facing `InstallError` cases.
enum BackgroundDownloadError: Error, Equatable, Sendable {
    case badStatus(Int)
    case sizeMismatch(got: Int64, expected: Int64)
    case interrupted(received: Int64, expected: Int64)
    case unexpectedResponse
    case cancelled
}

/// Owns Clear Dictation's persistent `URLSessionConfiguration.background` session so large
/// on-device model archives (`Clear Speech` ~357 MB, `Clear Cleanup` ~1.23 GB) keep downloading
/// through `nsurlsessiond` even when the user switches apps or locks their iPhone.
///
/// Key guarantees:
/// - Moves finished temp files out of `nsurlsessiond`'s ephemeral location synchronously inside
///   `didFinishDownloadingTo` after validating HTTP status and exact byte length (rejecting captive
///   portals / error HTML bodies).
/// - Persists Apple's `resumeData` sidecar on dropped transfers and automatically retries once
///   with a fresh request if the CDN rejects stale `resumeData`.
/// - Persists the sequential `Clear Speech -> Clear Cleanup` queue so if `Clear Speech` finishes
///   downloading while the phone is locked, `Clear Cleanup`'s background task is enqueued
///   immediately inside the background wakeup before `backgroundCompletionHandler()` returns.
/// - Re-attaches live `nsurlsessiond` tasks on relaunch so UI progress bars resume seamlessly.
final class BackgroundModelDownloadService: NSObject, @unchecked Sendable {
    enum ModelKind: String, CaseIterable, Sendable {
        case cohereNano = "cohere-nano"
        case localCleanup = "local-cleanup"

        var assetName: String {
            switch self {
            case .cohereNano: CohereNanoModelStore.release.asset
            case .localCleanup: LocalCleanupModelStore.release.asset
            }
        }

        var downloadURL: URL {
            switch self {
            case .cohereNano: CohereNanoModelStore.release.downloadURL
            case .localCleanup: LocalCleanupModelStore.release.downloadURL
            }
        }

        var expectedBytes: Int64 {
            switch self {
            case .cohereNano: CohereNanoModelStore.release.bytes
            case .localCleanup: LocalCleanupModelStore.release.bytes
            }
        }

        var partialURL: URL {
            switch self {
            case .cohereNano: CohereNanoInstaller.partialURL()
            case .localCleanup: LocalCleanupInstaller.partialURL()
            }
        }

        func resumeDataURL(in root: URL = CohereNanoModelStore.modelsRoot) -> URL {
            root.appendingPathComponent("\(assetName).resumeData", isDirectory: false)
        }

        var resumeBytesDefaultsKey: String {
            "cleardictation.bgDownload.resumeBytes.\(rawValue).v1"
        }
    }

    struct ReconnectedTaskSnapshot: Equatable, Sendable {
        let kind: ModelKind
        let receivedBytes: Int64
        let expectedBytes: Int64
    }

    static let sessionIdentifier = "wehbellc.ClearDictation.modelDownloads.v1"
    private static let queuedLocalCleanupKey = "cleardictation.bgDownload.queuedLocalCleanup.v1"
    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "BackgroundDownload")
    /// Minimum free disk headroom required to chain Clear Cleanup's raw 1.23 GB archive download
    /// while woken in the background (leaving unpack headroom check to foreground install).
    private static let backgroundChainHeadroomBytes: Int64 = 200_000_000

    static let shared = BackgroundModelDownloadService()

    private struct ActiveTransfer {
        var task: URLSessionDownloadTask
        var url: URL
        var destinationURL: URL
        var expectedBytes: Int64
        var progress: (@Sendable (Int64, Int64) -> Void)?
        var continuation: CheckedContinuation<Void, Error>?
        var attemptedResumeData: Bool
        var lastBytesWritten: Int64
        var movedFileSuccessfully: Bool
        var validationError: BackgroundDownloadError?
        var cancelledByUser: Bool
    }

    private final class MainActorCompletionBox: @unchecked Sendable {
        let handler: () -> Void
        init(_ handler: @escaping () -> Void) {
            self.handler = handler
        }
    }

    private struct LockedState {
        var session: URLSession?
        var transfers: [ModelKind: ActiveTransfer] = [:]
        var backgroundCompletionBox: MainActorCompletionBox?
        var isAppInBackground = false
        var lastHeartbeatAt: Date = .distantPast
        var onReconnectedTasks: (@Sendable ([ReconnectedTaskSnapshot]) -> Void)?
        var onBackgroundArchiveCompleted: (@Sendable (ModelKind) -> Void)?
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: LockedState())
    private let defaults: UserDefaults
    private let settingsStore: DictationSettingsStore
    private let modelsRoot: URL

    init(
        defaults: UserDefaults = UserDefaults(suiteName: ClearDictationConstants.appGroupID) ?? .standard,
        settingsStore: DictationSettingsStore = .shared,
        modelsRoot: URL = CohereNanoModelStore.modelsRoot
    ) {
        self.defaults = defaults
        self.settingsStore = settingsStore
        self.modelsRoot = modelsRoot
        super.init()
    }

    // MARK: - App Lifecycle & Callbacks

    func setAppInBackground(_ inBackground: Bool) {
        stateLock.withLock { $0.isAppInBackground = inBackground }
    }

    func setReconnectionHandler(_ handler: (@Sendable ([ReconnectedTaskSnapshot]) -> Void)?) {
        stateLock.withLock { $0.onReconnectedTasks = handler }
    }

    func setBackgroundArchiveCompletedHandler(_ handler: (@Sendable (ModelKind) -> Void)?) {
        stateLock.withLock { $0.onBackgroundArchiveCompleted = handler }
    }

    /// Persisted queue flag so a background wakeup after `Clear Speech` finishes can immediately
    /// enqueue `Clear Cleanup` into `nsurlsessiond` even if iOS terminated the app in between.
    var isLocalCleanupQueuedAfterCohere: Bool {
        get { defaults.bool(forKey: Self.queuedLocalCleanupKey) }
        set {
            if newValue {
                defaults.set(true, forKey: Self.queuedLocalCleanupKey)
            } else {
                defaults.removeObject(forKey: Self.queuedLocalCleanupKey)
            }
        }
    }

    /// Called from `UIApplicationDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    @MainActor
    func handleBackgroundSessionEvents(
        identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard identifier == Self.sessionIdentifier else {
            completionHandler()
            return
        }
        Self.logger.info("Attaching to background URLSession events for \(identifier, privacy: .public)")
        let nextBox = MainActorCompletionBox(completionHandler)
        let previousBox = stateLock.withLock { state -> MainActorCompletionBox? in
            let prev = state.backgroundCompletionBox
            state.backgroundCompletionBox = nextBox
            return prev
        }
        previousBox?.handler()
        // Touch the lazy session immediately so URLSession delivers queued delegate callbacks.
        _ = backgroundSession()
    }

    /// Re-attaches to any in-flight `nsurlsessiond` download tasks after app launch or foreground
    /// return, and reconciles the App Group background-download status flag.
    func reconnectIfNeeded() {
        let session = backgroundSession()
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            var snapshots: [ReconnectedTaskSnapshot] = []
            for task in tasks {
                guard let downloadTask = task as? URLSessionDownloadTask,
                      downloadTask.state == .running || downloadTask.state == .suspended,
                      let rawKind = downloadTask.taskDescription,
                      let kind = ModelKind(rawValue: rawKind) else {
                    continue
                }
                let expected = kind.expectedBytes
                let received = min(max(0, downloadTask.countOfBytesReceived), expected)
                self.stateLock.withLock { state in
                    if state.transfers[kind] == nil {
                        state.transfers[kind] = ActiveTransfer(
                            task: downloadTask,
                            url: kind.downloadURL,
                            destinationURL: kind.partialURL,
                            expectedBytes: expected,
                            progress: nil,
                            continuation: nil,
                            attemptedResumeData: false,
                            lastBytesWritten: received,
                            movedFileSuccessfully: false,
                            validationError: nil,
                            cancelledByUser: false
                        )
                    }
                }
                snapshots.append(
                    ReconnectedTaskSnapshot(
                        kind: kind,
                        receivedBytes: received,
                        expectedBytes: expected
                    )
                )
            }

            if snapshots.isEmpty {
                let hasActive = self.stateLock.withLock { !$0.transfers.isEmpty }
                if !hasActive {
                    self.settingsStore.clearBackgroundModelDownloadActive()
                }
            } else {
                self.settingsStore.recordBackgroundModelDownloadActive()
                let handler = self.stateLock.withLock { $0.onReconnectedTasks }
                handler?(snapshots)
            }
        }
    }

    // MARK: - Resumable Metadata Helpers

    func hasCompletedArchiveReadyToInstall(for kind: ModelKind, destinationURL: URL? = nil) -> Bool {
        let target = destinationURL ?? kind.partialURL
        guard let size = CohereNanoModelStore.fileSize(of: target) else { return false }
        return size == kind.expectedBytes
    }

    func savedPartialBytes(for kind: ModelKind, destinationURL: URL? = nil) -> Int64 {
        let target = destinationURL ?? kind.partialURL
        let fileBytes = CohereNanoModelStore.fileSize(of: target) ?? 0
        let validFileBytes = (fileBytes > 0 && fileBytes <= kind.expectedBytes) ? fileBytes : 0

        let resumeURL = kind.resumeDataURL(in: modelsRoot)
        let hasResumeFile = FileManager.default.fileExists(atPath: resumeURL.path)
        let storedResumeBytes = hasResumeFile
            ? Int64(defaults.integer(forKey: kind.resumeBytesDefaultsKey))
            : 0
        let clampedResumeBytes = (storedResumeBytes > 0 && storedResumeBytes < kind.expectedBytes)
            ? storedResumeBytes
            : 0
        return max(validFileBytes, clampedResumeBytes)
    }

    func hasResumableDownload(for kind: ModelKind, destinationURL: URL? = nil) -> Bool {
        if hasCompletedArchiveReadyToInstall(for: kind, destinationURL: destinationURL) {
            return true
        }
        let resumeURL = kind.resumeDataURL(in: modelsRoot)
        if FileManager.default.fileExists(atPath: resumeURL.path) {
            return true
        }
        return savedPartialBytes(for: kind, destinationURL: destinationURL) > 0
    }

    func discardResumeData(for kind: ModelKind) {
        let resumeURL = kind.resumeDataURL(in: modelsRoot)
        try? FileManager.default.removeItem(at: resumeURL)
        defaults.removeObject(forKey: kind.resumeBytesDefaultsKey)
    }

    // MARK: - Download Execution

    /// Downloads `url` into `destinationURL` using iOS's persistent background `URLSession`,
    /// re-attaching seamlessly if `nsurlsessiond` already has a live task for `kind`, or returning
    /// immediately if a completed archive already landed at `destinationURL` while backgrounded.
    func download(
        kind: ModelKind,
        from url: URL,
        to destinationURL: URL,
        expectedBytes: Int64,
        progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) async throws {
        guard expectedBytes > 0 else {
            throw BackgroundDownloadError.unexpectedResponse
        }

        // Fast-path: complete archive already landed on disk during a background wakeup.
        if let existing = CohereNanoModelStore.fileSize(of: destinationURL), existing == expectedBytes {
            discardResumeData(for: kind)
            progress(expectedBytes, expectedBytes)
            return
        }

        try Task.checkCancellation()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let attachedExistingBytes: Int64? = self.stateLock.withLock { state in
                    if var existing = state.transfers[kind],
                       existing.task.state == .running || existing.task.state == .suspended {
                        // Re-attach UI progress + waiter to an already-running nsurlsessiond transfer.
                        existing.destinationURL = destinationURL
                        existing.expectedBytes = expectedBytes
                        existing.progress = progress
                        let priorCont = existing.continuation
                        existing.continuation = continuation
                        state.transfers[kind] = existing
                        priorCont?.resume(throwing: BackgroundDownloadError.cancelled)
                        return existing.lastBytesWritten
                    }
                    return nil
                }

                if let existingBytes = attachedExistingBytes {
                    self.settingsStore.recordBackgroundModelDownloadActive()
                    progress(min(existingBytes, expectedBytes), expectedBytes)
                    return
                }

                // Start a fresh or resumeData-backed background URLSessionDownloadTask.
                let session = self.backgroundSession()
                let (task, usedResumeData, initialBytes) = self.makeDownloadTask(
                    session: session,
                    kind: kind,
                    url: url,
                    expectedBytes: expectedBytes
                )

                let alreadyCancelled = Task.isCancelled
                if alreadyCancelled {
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }

                self.stateLock.withLock { state in
                    let prior = state.transfers[kind]
                    state.transfers[kind] = ActiveTransfer(
                        task: task,
                        url: url,
                        destinationURL: destinationURL,
                        expectedBytes: expectedBytes,
                        progress: progress,
                        continuation: continuation,
                        attemptedResumeData: usedResumeData,
                        lastBytesWritten: initialBytes,
                        movedFileSuccessfully: false,
                        validationError: nil,
                        cancelledByUser: false
                    )
                    prior?.continuation?.resume(throwing: BackgroundDownloadError.cancelled)
                }

                self.settingsStore.recordBackgroundModelDownloadActive()
                if initialBytes > 0 {
                    progress(min(initialBytes, expectedBytes), expectedBytes)
                }
                task.resume()
            }
        } onCancel: {
            self.cancel(kind: kind, discardPartial: false)
        }
    }

    func cancel(kind: ModelKind, discardPartial: Bool) {
        let removed = stateLock.withLock { state -> ActiveTransfer? in
            guard var transfer = state.transfers.removeValue(forKey: kind) else { return nil }
            transfer.cancelledByUser = true
            return transfer
        }
        if let removed {
            removed.task.cancel()
            removed.continuation?.resume(throwing: CancellationError())
        } else {
            // Cancel any orphaned task still tracked by nsurlsessiond for this model kind.
            let session = stateLock.withLock { $0.session }
            session?.getAllTasks { tasks in
                for task in tasks where task.taskDescription == kind.rawValue {
                    task.cancel()
                }
            }
        }

        if discardPartial {
            discardResumeData(for: kind)
            try? FileManager.default.removeItem(at: kind.partialURL)
        }
        if kind == .cohereNano {
            isLocalCleanupQueuedAfterCohere = false
        }
        clearBackgroundFlagIfIdle()
    }

    // MARK: - Internal / Testable Helpers

    static func validateAndMoveDownloadedFile(
        from temporaryLocation: URL,
        to destinationURL: URL,
        httpStatusCode: Int?,
        expectedBytes: Int64
    ) -> Result<Void, BackgroundDownloadError> {
        if let status = httpStatusCode, status != 200 && status != 206 {
            return .failure(.badStatus(status))
        }
        guard let downloadedSize = CohereNanoModelStore.fileSize(of: temporaryLocation) else {
            return .failure(.unexpectedResponse)
        }
        guard downloadedSize == expectedBytes else {
            // Tiny HTML 200 responses are typically Wi-Fi captive portals or CDN error pages.
            if downloadedSize < 1_000_000 {
                return .failure(.unexpectedResponse)
            }
            return .failure(.sizeMismatch(got: downloadedSize, expected: expectedBytes))
        }

        let fm = FileManager.default
        do {
            try CohereNanoModelStore.prepareRoot(destinationURL.deletingLastPathComponent())
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            do {
                try fm.moveItem(at: temporaryLocation, to: destinationURL)
            } catch {
                try fm.copyItem(at: temporaryLocation, to: destinationURL)
                try? fm.removeItem(at: temporaryLocation)
            }
            return .success(())
        } catch {
            return .failure(.interrupted(received: downloadedSize, expected: expectedBytes))
        }
    }

    func saveResumeData(_ data: Data, bytesWritten: Int64, for kind: ModelKind) {
        let resumeURL = kind.resumeDataURL(in: modelsRoot)
        do {
            try CohereNanoModelStore.prepareRoot(modelsRoot)
            try data.write(to: resumeURL, options: .atomic)
            if bytesWritten > 0 && bytesWritten < kind.expectedBytes {
                defaults.set(Int(bytesWritten), forKey: kind.resumeBytesDefaultsKey)
            }
        } catch {
            Self.logger.error("Failed to save resumeData for \(kind.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Private Session Helpers

    private func backgroundSession() -> URLSession {
        stateLock.withLock { state in
            if let existing = state.session {
                return existing
            }
            let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
            config.sessionSendsLaunchEvents = true
            config.isDiscretionary = false
            config.allowsExpensiveNetworkAccess = true
            config.allowsConstrainedNetworkAccess = true
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 60 * 60 * 6
            let created = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            state.session = created
            return created
        }
    }

    private func makeDownloadTask(
        session: URLSession,
        kind: ModelKind,
        url: URL,
        expectedBytes: Int64
    ) -> (task: URLSessionDownloadTask, usedResumeData: Bool, initialBytes: Int64) {
        let resumeURL = kind.resumeDataURL(in: modelsRoot)
        if let resumeData = try? Data(contentsOf: resumeURL), !resumeData.isEmpty {
            let savedBytes = Int64(defaults.integer(forKey: kind.resumeBytesDefaultsKey))
            let clampedBytes = (savedBytes > 0 && savedBytes < expectedBytes) ? savedBytes : 0
            try? FileManager.default.removeItem(at: resumeURL)
            let task = session.downloadTask(withResumeData: resumeData)
            task.taskDescription = kind.rawValue
            task.countOfBytesClientExpectsToReceive = expectedBytes
            return (task, true, clampedBytes)
        }

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.downloadTask(with: request)
        task.taskDescription = kind.rawValue
        task.countOfBytesClientExpectsToReceive = expectedBytes
        return (task, false, 0)
    }

    private func enqueueChainedLocalCleanupInBackgroundIfNeeded() {
        guard isLocalCleanupQueuedAfterCohere,
              LocalCleanupModelStore.release.isDownloadConfigured,
              LocalCleanupModelStore.isKeyboardEligible(),
              LocalCleanupModelStore.installed() == nil else {
            return
        }
        // Only start in background if we have safe disk headroom for the raw 1.23 GB archive.
        if let freeBytes = CohereNanoModelStore.freeDiskSpaceBytes(at: modelsRoot),
           freeBytes < LocalCleanupModelStore.release.bytes + Self.backgroundChainHeadroomBytes {
            Self.logger.notice("Skipping background Clear Cleanup chain due to tight disk space (\(freeBytes) bytes free)")
            return
        }
        let alreadyRunningOrReady = stateLock.withLock { $0.transfers[.localCleanup] != nil }
            || hasCompletedArchiveReadyToInstall(for: .localCleanup)
        guard !alreadyRunningOrReady else {
            isLocalCleanupQueuedAfterCohere = false
            return
        }

        isLocalCleanupQueuedAfterCohere = false
        let session = backgroundSession()
        let (task, usedResumeData, initialBytes) = makeDownloadTask(
            session: session,
            kind: .localCleanup,
            url: ModelKind.localCleanup.downloadURL,
            expectedBytes: ModelKind.localCleanup.expectedBytes
        )
        stateLock.withLock { state in
            state.transfers[.localCleanup] = ActiveTransfer(
                task: task,
                url: ModelKind.localCleanup.downloadURL,
                destinationURL: ModelKind.localCleanup.partialURL,
                expectedBytes: ModelKind.localCleanup.expectedBytes,
                progress: nil,
                continuation: nil,
                attemptedResumeData: usedResumeData,
                lastBytesWritten: initialBytes,
                movedFileSuccessfully: false,
                validationError: nil,
                cancelledByUser: false
            )
        }
        settingsStore.recordBackgroundModelDownloadActive()
        Self.logger.info("Enqueued Clear Cleanup background download immediately after Clear Speech finished")
        task.resume()
    }

    private func clearBackgroundFlagIfIdle() {
        let isEmpty = stateLock.withLock { $0.transfers.isEmpty }
        if isEmpty {
            settingsStore.clearBackgroundModelDownloadActive()
        }
    }

    private static func mapToInstallerError(
        _ error: Error,
        received: Int64,
        expected: Int64
    ) -> BackgroundDownloadError {
        if let bgError = error as? BackgroundDownloadError {
            return bgError
        }
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return .cancelled
        }
        return .interrupted(received: received, expected: expected)
    }
}

// MARK: - URLSessionDownloadDelegate

extension BackgroundModelDownloadService: URLSessionDownloadDelegate {
    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let rawKind = downloadTask.taskDescription,
              let kind = ModelKind(rawValue: rawKind) else {
            return
        }
        let now = Date()
        let (callback, expected, shouldPulseHeartbeat) = stateLock.withLock { state -> ((@Sendable (Int64, Int64) -> Void)?, Int64, Bool) in
            let expected = state.transfers[kind]?.expectedBytes ?? kind.expectedBytes
            if var transfer = state.transfers[kind], transfer.task.taskIdentifier == downloadTask.taskIdentifier {
                transfer.lastBytesWritten = min(max(0, totalBytesWritten), expected)
                state.transfers[kind] = transfer
                let pulse = now.timeIntervalSince(state.lastHeartbeatAt) >= 10
                if pulse { state.lastHeartbeatAt = now }
                return (transfer.progress, expected, pulse)
            }
            return (nil, expected, false)
        }
        if shouldPulseHeartbeat {
            settingsStore.recordBackgroundModelDownloadActive(at: now)
        }
        callback?(min(max(0, totalBytesWritten), expected), expected)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let rawKind = downloadTask.taskDescription,
              let kind = ModelKind(rawValue: rawKind) else {
            return
        }
        let httpStatus = (downloadTask.response as? HTTPURLResponse)?.statusCode
        let (destinationURL, expectedBytes, isBackgrounded, hasContinuation) = stateLock.withLock { state -> (URL, Int64, Bool, Bool) in
            if let transfer = state.transfers[kind], transfer.task.taskIdentifier == downloadTask.taskIdentifier {
                return (transfer.destinationURL, transfer.expectedBytes, state.isAppInBackground, transfer.continuation != nil)
            }
            return (kind.partialURL, kind.expectedBytes, state.isAppInBackground, false)
        }

        let moveResult = Self.validateAndMoveDownloadedFile(
            from: location,
            to: destinationURL,
            httpStatusCode: httpStatus,
            expectedBytes: expectedBytes
        )

        switch moveResult {
        case .success:
            discardResumeData(for: kind)
            Self.logger.info("Background download landed cleanly for \(kind.rawValue, privacy: .public) (\(expectedBytes) bytes)")
            stateLock.withLock { state in
                if var transfer = state.transfers[kind], transfer.task.taskIdentifier == downloadTask.taskIdentifier {
                    transfer.movedFileSuccessfully = true
                    transfer.lastBytesWritten = expectedBytes
                    transfer.validationError = nil
                    state.transfers[kind] = transfer
                }
            }
            // If Clear Speech finished while locked / detached from foreground, enqueue Clear Cleanup
            // right away in nsurlsessiond before returning from the background wakeup.
            if kind == .cohereNano && (isBackgrounded || !hasContinuation) {
                enqueueChainedLocalCleanupInBackgroundIfNeeded()
            }

        case .failure(let error):
            Self.logger.error("Background download validation failed for \(kind.rawValue, privacy: .public): \(String(describing: error), privacy: .public)")
            stateLock.withLock { state in
                if var transfer = state.transfers[kind], transfer.task.taskIdentifier == downloadTask.taskIdentifier {
                    transfer.movedFileSuccessfully = false
                    transfer.validationError = error
                    state.transfers[kind] = transfer
                }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let rawKind = task.taskDescription,
              let kind = ModelKind(rawValue: rawKind) else {
            return
        }

        let transferOpt = stateLock.withLock { state -> ActiveTransfer? in
            guard let existing = state.transfers[kind],
                  existing.task.taskIdentifier == task.taskIdentifier else {
                return nil
            }
            state.transfers.removeValue(forKey: kind)
            return existing
        }

        guard let transfer = transferOpt else {
            // Re-launched process finished a task before any foreground caller attached.
            if error == nil && hasCompletedArchiveReadyToInstall(for: kind) {
                let handler = stateLock.withLock { $0.onBackgroundArchiveCompleted }
                handler?(kind)
            }
            clearBackgroundFlagIfIdle()
            return
        }

        if transfer.cancelledByUser {
            transfer.continuation?.resume(throwing: CancellationError())
            clearBackgroundFlagIfIdle()
            return
        }

        if error == nil && transfer.movedFileSuccessfully {
            transfer.progress?(transfer.expectedBytes, transfer.expectedBytes)
            if let continuation = transfer.continuation {
                continuation.resume(returning: ())
            } else {
                let handler = stateLock.withLock { $0.onBackgroundArchiveCompleted }
                handler?(kind)
            }
            clearBackgroundFlagIfIdle()
            return
        }

        let nsError = error as NSError?
        let resumeData = nsError?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data

        // Automatic one-time recovery if CDN rejected stale resumeData (e.g. rotated ETag) without
        // returning fresh resumeData.
        if transfer.attemptedResumeData && resumeData == nil && transfer.validationError == nil,
           let urlError = error as? URLError, urlError.code != .cancelled {
            Self.logger.notice("Retrying \(kind.rawValue, privacy: .public) from scratch after stale resumeData error: \(urlError.localizedDescription, privacy: .public)")
            discardResumeData(for: kind)
            var request = URLRequest(url: transfer.url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let retryTask = session.downloadTask(with: request)
            retryTask.taskDescription = kind.rawValue
            retryTask.countOfBytesClientExpectsToReceive = transfer.expectedBytes
            stateLock.withLock { state in
                state.transfers[kind] = ActiveTransfer(
                    task: retryTask,
                    url: transfer.url,
                    destinationURL: transfer.destinationURL,
                    expectedBytes: transfer.expectedBytes,
                    progress: transfer.progress,
                    continuation: transfer.continuation,
                    attemptedResumeData: false,
                    lastBytesWritten: 0,
                    movedFileSuccessfully: false,
                    validationError: nil,
                    cancelledByUser: false
                )
            }
            settingsStore.recordBackgroundModelDownloadActive()
            retryTask.resume()
            return
        }

        if let resumeData, !resumeData.isEmpty {
            saveResumeData(resumeData, bytesWritten: transfer.lastBytesWritten, for: kind)
        }

        let resolvedError: BackgroundDownloadError
        if let validationError = transfer.validationError {
            resolvedError = validationError
        } else if let error {
            resolvedError = Self.mapToInstallerError(
                error,
                received: transfer.lastBytesWritten,
                expected: transfer.expectedBytes
            )
        } else {
            resolvedError = .unexpectedResponse
        }

        if resolvedError == .cancelled {
            transfer.continuation?.resume(throwing: CancellationError())
        } else {
            transfer.continuation?.resume(throwing: resolvedError)
        }
        clearBackgroundFlagIfIdle()
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let box = stateLock.withLock { state -> MainActorCompletionBox? in
            let current = state.backgroundCompletionBox
            state.backgroundCompletionBox = nil
            return current
        }
        if let box {
            Self.logger.info("Completed background URLSession event delivery")
            DispatchQueue.main.async {
                box.handler()
            }
        }
    }
}
