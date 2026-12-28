import ClearDictationKit
import Foundation
import os
import UIKit
import WebKit

/// Abstraction over in-keyboard audio capture so `KeyboardViewModel` can be deterministically
/// unit-tested while `KeyboardWebCapture` drives real `WKWebView` capture in production & integration tests.
@MainActor
protocol KeyboardAudioCapturing: AnyObject {
    var isBusy: Bool { get }
    var isMicInStandby: Bool { get }
    var onStandbyEnded: (@MainActor () -> Void)? { get set }
    func attach(to view: UIView)
    func prewarmIfPermitted(hasFullAccess: Bool, onReady: (@MainActor () -> Void)?)
    func startCapture(
        onLive: @escaping @MainActor () -> Void,
        onLevel: @escaping @MainActor (Float) -> Void,
        onError: @escaping @MainActor (String) -> Void,
        onPCMChunk: (@MainActor (Data, Double) -> Void)?
    ) async throws
    func stopCapture() async -> KeyboardWebCapture.CaptureResult?
    func stopCapture(keepMicReady: Bool) async -> KeyboardWebCapture.CaptureResult?
    func cancelCapture()
    func releaseStandbyMic()
    func resetAudioContextIfIdle()
    func resetAudioContextIfIdle(ifAttachedTo view: UIView?)
    func detach(from view: UIView?)
    func teardown()
}

extension KeyboardAudioCapturing {
    var isMicInStandby: Bool { false }
    var onStandbyEnded: (@MainActor () -> Void)? {
        get { nil }
        set {}
    }
    func stopCapture(keepMicReady: Bool) async -> KeyboardWebCapture.CaptureResult? {
        await stopCapture()
    }
    func releaseStandbyMic() {}
    func resetAudioContextIfIdle() {}
    func resetAudioContextIfIdle(ifAttachedTo view: UIView?) {
        resetAudioContextIfIdle()
    }
    func detach(from view: UIView?) {
        teardown()
    }

    func startCapture(
        onLive: @escaping @MainActor () -> Void,
        onLevel: @escaping @MainActor (Float) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) async throws {
        try await startCapture(
            onLive: onLive,
            onLevel: onLevel,
            onError: onError,
            onPCMChunk: nil
        )
    }
}

/// Captures 16-bit mono PCM audio inside the keyboard extension using an invisible `WKWebView`
/// (`getUserMedia` + `AudioWorkletNode`, with `ScriptProcessorNode` fallback) and streams chunks
/// directly into `AudioWAVWriter`.
@MainActor
final class KeyboardWebCapture: NSObject, KeyboardAudioCapturing {
    /// Process-wide shared capture engine reused across `KeyboardViewController` recreations
    /// so reopening the keyboard or switching host apps skips `WKWebView` / `WebContent` cold boot.
    static let shared = KeyboardWebCapture()

    struct CaptureResult: Sendable {
        let wavURL: URL
        let frames: Int64
        let durationSeconds: Double
        let maxPeak: Float
        let startupMetrics: CaptureStartupMetrics?

        init(
            wavURL: URL,
            frames: Int64,
            durationSeconds: Double,
            maxPeak: Float = 1,
            startupMetrics: CaptureStartupMetrics? = nil
        ) {
            self.wavURL = wavURL
            self.frames = frames
            self.durationSeconds = durationSeconds
            self.maxPeak = maxPeak
            self.startupMetrics = startupMetrics
        }
    }

    enum CaptureError: LocalizedError, Equatable {
        case notAttached
        case lockdownModeBlocked
        case pageLoadFailed(String)
        case startFailed(String)
        case startTimedOut
        case writerCreationFailed(String)
        case webContentTerminated
        case cancelled

        var errorDescription: String? {
            switch self {
            case .notAttached:
                return "Audio capture view is not attached."
            case .lockdownModeBlocked:
                return "Lockdown Mode blocks keyboard dictation on iOS."
            case .pageLoadFailed(let detail):
                return "Audio engine failed to load: \(detail)"
            case .startFailed(let detail):
                return detail
            case .startTimedOut:
                return "Microphone took too long to start."
            case .writerCreationFailed(let detail):
                return "Could not prepare audio file: \(detail)"
            case .webContentTerminated:
                return "Audio engine reset by iOS. Try again."
            case .cancelled:
                return "Recording cancelled."
            }
        }
    }

    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "WebCapture")
    private static let messageHandlerName = "capture"
    private static let captureBaseURL = URL(string: "https://keyboard.cleardictation.local/")!

    private let isLockdownModeEnabledProvider: @MainActor () -> Bool

    override convenience init() {
        self.init(isLockdownModeEnabled: { WKWebpagePreferences().isLockdownModeEnabled })
    }

    init(isLockdownModeEnabled: @escaping @MainActor () -> Bool) {
        self.isLockdownModeEnabledProvider = isLockdownModeEnabled
        super.init()
    }

    private var isLockdownModeActive: Bool {
        if let webView {
            return webView.configuration.defaultWebpagePreferences.isLockdownModeEnabled
        }
        return isLockdownModeEnabledProvider()
    }

    private weak var hostView: UIView?
    private var webView: WKWebView?
    private var userContentController: WKUserContentController?

    private var isPageLoaded = false
    private var isLoadingPage = false
    private var pageReadyWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var onPrewarmReady: (@MainActor () -> Void)?

    private var isCapturing = false
    private(set) var isMicInStandby = false
    private var suppressStandbyForCurrentStop = false
    var onStandbyEnded: (@MainActor () -> Void)?
    private var didNotifyLive = false
    private var maxObservedPeak: Float = 0
    private var consecutiveZeroAudioCaptures = 0
    private var captureGeneration: UInt64 = 0
    private var captureStartClock: ContinuousClock.Instant?
    private var capturePageWaitMs: Int = 0
    private var captureReusedWebView: Bool = false
    private var captureGetUserMediaMs: Int?
    private var captureAudioGraphMs: Int?
    private var captureReusedAudioContext: Bool = false
    private var captureReusedMicStream: Bool = false
    private var captureStartupMetrics: CaptureStartupMetrics?
    private var pendingWavURL: URL?
    private var wavWriter: AudioWAVWriter?
    private var startContinuation: CheckedContinuation<Void, Error>?
    private var stopContinuation: CheckedContinuation<Void, Never>?
    private var startTimeoutTask: Task<Void, Never>?
    private var liveFallbackTask: Task<Void, Never>?
    private var stopTimeoutTask: Task<Void, Never>?

    private var onLiveCallback: (@MainActor () -> Void)?
    private var onLevelCallback: (@MainActor (Float) -> Void)?
    private var onErrorCallback: (@MainActor (String) -> Void)?
    private var onPCMChunkCallback: (@MainActor (Data, Double) -> Void)?

    /// True whenever capture is live, starting, draining on stop, or still holds an open WAV writer.
    var isBusy: Bool {
        isCapturing || wavWriter != nil || startContinuation != nil || stopContinuation != nil
    }

    #if DEBUG
    /// Exposes the underlying `WKWebView` and document-start script hook in debug/test builds.
    var debugWebView: WKWebView? { webView }
    var debugIsPageLoaded: Bool { isPageLoaded }
    var debugCaptureGeneration: UInt64 { captureGeneration }
    var debugAtDocumentStartScript: String?
    #endif

    /// Attaches the invisible `2x2 px` `WKWebView` to the keyboard's root view.
    func attach(to view: UIView) {
        let isSwitchingHost = hostView != nil && hostView !== view
        hostView = view
        if isSwitchingHost && isMicInStandby {
            releaseStandbyMic()
        }
        guard let existing = webView else { return }
        if existing.superview !== view {
            if isMicInStandby {
                releaseStandbyMic()
            }
            existing.removeFromSuperview()
            installWebView(existing, in: view)
        }
    }

    /// Pre-warms the capture `WKWebView` when Full Access is granted and the extension has
    /// sufficient memory headroom (>= 24 MB) so Hold-to-Talk starts near-instantly.
    /// Invokes `onReady` once the page is ready so downstream warmups can sequence cleanly.
    func prewarmIfPermitted(hasFullAccess: Bool, onReady: (@MainActor () -> Void)? = nil) {
        guard hasFullAccess else { return }
        guard !isLockdownModeActive else {
            onReady?()
            return
        }
        if isPageLoaded {
            onReady?()
            return
        }
        guard CohereNanoModelStore.hasKeyboardMemoryHeadroom(), hostView != nil else {
            onReady?()
            return
        }
        if let onReady {
            onPrewarmReady = onReady
        }
        ensureWebViewLoaded()
    }

    /// Starts microphone capture inside the `WKWebView` and streams PCM chunks to a temp `.wav`.
    /// `onLive` fires the instant the first real hardware audio frame arrives from CoreAudio.
    func startCapture(
        onLive: @escaping @MainActor () -> Void,
        onLevel: @escaping @MainActor (Float) -> Void,
        onError: @escaping @MainActor (String) -> Void,
        onPCMChunk: (@MainActor (Data, Double) -> Void)? = nil
    ) async throws {
        guard hostView != nil else {
            throw CaptureError.notAttached
        }
        guard !isLockdownModeActive else {
            Self.logger.notice("startCapture blocked by iOS Lockdown Mode")
            throw CaptureError.lockdownModeBlocked
        }

        // Clean up any leftover capture state first.
        if isBusy {
            cancelCapture()
        }

        captureGeneration &+= 1
        let generation = captureGeneration
        let startClock = ContinuousClock.now
        let wasAlreadyLoaded = isPageLoaded && webView != nil

        let pageWaitMs: Int
        if wasAlreadyLoaded {
            ensureWebViewLoaded()
            guard !Task.isCancelled else {
                throw CaptureError.cancelled
            }
            pageWaitMs = 0
        } else {
            try await awaitPageReady()
            guard generation == captureGeneration, !Task.isCancelled else {
                throw CaptureError.cancelled
            }
            pageWaitMs = Self.elapsedMilliseconds(since: startClock)
        }

        guard let webView else {
            throw CaptureError.notAttached
        }

        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleardictation-\(UUID().uuidString).wav")

        pendingWavURL = wavURL
        wavWriter = nil
        didNotifyLive = false
        maxObservedPeak = 0
        captureStartClock = startClock
        capturePageWaitMs = pageWaitMs
        captureReusedWebView = wasAlreadyLoaded
        captureGetUserMediaMs = nil
        captureAudioGraphMs = nil
        captureReusedAudioContext = false
        captureReusedMicStream = false
        captureStartupMetrics = nil
        onLiveCallback = onLive
        onLevelCallback = onLevel
        onErrorCallback = onError
        onPCMChunkCallback = onPCMChunk
        isCapturing = true

        let jsCommand = "void window.clearDictationStart({ generation: \(generation) }); true;"
        Self.logger.notice("startCapture gen=\(generation, privacy: .public) pageLoaded=\(self.isPageLoaded, privacy: .public)")

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            startContinuation = continuation

            startTimeoutTask?.cancel()
            startTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard let self,
                      !Task.isCancelled,
                      self.captureGeneration == generation,
                      self.startContinuation != nil else { return }
                self.abortStart(with: CaptureError.startTimedOut, stopJS: true)
            }

            webView.evaluateJavaScript(jsCommand) { [weak self] _, error in
                Task { @MainActor [weak self] in
                    guard let self, self.captureGeneration == generation else { return }
                    if let error {
                        self.abortStart(with: CaptureError.startFailed(error.localizedDescription), stopJS: true)
                    }
                }
            }
        }
    }

    /// Flushes remaining audio inside JS, stops the microphone track, and finalizes the `.wav` file.
    func stopCapture() async -> CaptureResult? {
        await stopCapture(keepMicReady: false)
    }

    /// Flushes remaining audio inside JS and finalizes the `.wav` file. When `keepMicReady` is
    /// `true`, keeps the underlying `MediaStream` and `AudioContext` in a zero-processing standby
    /// state so the next dictation starts without re-running `getUserMedia`.
    func stopCapture(keepMicReady: Bool) async -> CaptureResult? {
        guard isCapturing || wavWriter != nil else { return nil }
        let generation = captureGeneration
        isCapturing = false
        isMicInStandby = false
        suppressStandbyForCurrentStop = !keepMicReady

        // Fail any still-pending start handshake cleanly.
        finishStart(with: .failure(CaptureError.cancelled))

        if let webView, isPageLoaded {
            let keepFlag = keepMicReady ? "true" : "false"
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                stopContinuation = continuation

                stopTimeoutTask?.cancel()
                stopTimeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(900))
                    guard let self,
                          !Task.isCancelled,
                          self.captureGeneration == generation,
                          self.stopContinuation != nil else { return }
                    self.suppressStandbyForCurrentStop = true
                    self.isMicInStandby = false
                    self.forceStopInJS(generation: generation)
                    self.finishStop()
                }

                webView.evaluateJavaScript("void window.clearDictationStop(false, \(generation), \(keepFlag)); true;") { [weak self] _, error in
                    if error != nil {
                        Task { @MainActor [weak self] in
                            guard let self, self.captureGeneration == generation else { return }
                            self.suppressStandbyForCurrentStop = true
                            self.isMicInStandby = false
                            self.finishStop()
                        }
                    }
                }
            }
        }

        // If a cancel or newer capture started while awaiting JS flush, do not touch the new session.
        guard generation == captureGeneration else {
            return nil
        }

        let writer = wavWriter
        let pendingURL = pendingWavURL
        let observedPeak = maxObservedPeak
        let startupMetrics = captureStartupMetrics
        let shouldSuppressStandby = suppressStandbyForCurrentStop
        suppressStandbyForCurrentStop = false
        clearSessionReferences()

        if shouldSuppressStandby && isMicInStandby {
            releaseStandbyMic()
        }

        if let writer {
            // Offload WAV header flush off @MainActor so keyboard UI stays responsive.
            let stats = await Task.detached(priority: .userInitiated) {
                writer.finish()
            }.value
            // Recheck generation and busy state after the suspension point so an older capture's
            // zero-audio strike can never reset or tear down a newer capture started concurrently.
            if !Task.isCancelled, generation == captureGeneration, !isBusy, stats.frames > 0 {
                if observedPeak > 0 {
                    consecutiveZeroAudioCaptures = 0
                } else {
                    if isMicInStandby {
                        releaseStandbyMic()
                    }
                    consecutiveZeroAudioCaptures += 1
                    Self.logger.error(
                        "stopCapture observed all-zero digital silence gen=\(generation, privacy: .public) frames=\(stats.frames, privacy: .public) consecutive=\(self.consecutiveZeroAudioCaptures, privacy: .public)"
                    )
                    if consecutiveZeroAudioCaptures >= 2 {
                        // Escalate after back-to-back zero-audio captures: respawn WebContent so a
                        // wedged WebKit CoreAudio capture session cannot persist across attempts.
                        consecutiveZeroAudioCaptures = 0
                        teardownAndPrewarmIfAttached()
                    } else {
                        resetAudioContextIfIdle()
                    }
                }
            }
            return CaptureResult(
                wavURL: writer.url,
                frames: stats.frames,
                durationSeconds: stats.durationSeconds,
                maxPeak: observedPeak,
                startupMetrics: startupMetrics
            )
        } else {
            if isMicInStandby {
                releaseStandbyMic()
            }
            if let pendingURL {
                try? FileManager.default.removeItem(at: pendingURL)
            }
            return nil
        }
    }

    private func forceStopInJS(generation: UInt64) {
        guard let webView, isPageLoaded else { return }
        webView.evaluateJavaScript("void window.clearDictationStop(true, \(generation), false); true;", completionHandler: nil)
    }

    /// Releases a warm standby microphone stream without touching an active capture.
    /// If called while a stop drain is still in flight, suppresses standby as soon as the drain finishes.
    func releaseStandbyMic() {
        let wasStandby = isMicInStandby
        isMicInStandby = false
        if stopContinuation != nil {
            suppressStandbyForCurrentStop = true
            return
        }
        guard !isBusy, let webView, isPageLoaded else { return }
        if wasStandby {
            Self.logger.notice("releaseStandbyMic")
        }
        webView.evaluateJavaScript("void window.clearDictationReleaseStandby(); true;", completionHandler: nil)
    }

    /// Closes any suspended JS `AudioContext` while idle (e.g. on keyboard dismissal or after a
    /// zero-audio capture) while keeping the `WKWebView` loaded so the next dictation starts fresh
    /// without reusing a stale post-background CoreAudio graph.
    func resetAudioContextIfIdle() {
        isMicInStandby = false
        guard !isBusy, let webView, isPageLoaded else { return }
        webView.evaluateJavaScript("void window.clearDictationResetAudioContext(); true;", completionHandler: nil)
    }

    func resetAudioContextIfIdle(ifAttachedTo view: UIView?) {
        if let view, let currentHost = hostView, currentHost !== view {
            return
        }
        resetAudioContextIfIdle()
    }

    /// Detaches the shared `WKWebView` from an outgoing `KeyboardViewController`'s view while
    /// preserving the loaded `WebContent` process for the next keyboard appearance.
    /// No-ops if a newer controller has already claimed ownership via `attach(to:)`.
    func detach(from view: UIView?) {
        if let view, let currentHost = hostView, currentHost !== view {
            return
        }
        if isBusy {
            cancelCapture()
        } else if isMicInStandby {
            releaseStandbyMic()
        }
        if let webView, view == nil || webView.superview === view {
            webView.removeFromSuperview()
        }
        if view == nil || hostView === view {
            hostView = nil
        }
    }

    private func teardownAndPrewarmIfAttached() {
        let attachedHost = hostView
        teardown()
        if let attachedHost {
            hostView = attachedHost
            if CohereNanoModelStore.hasKeyboardMemoryHeadroom() {
                ensureWebViewLoaded()
            }
        }
    }

    /// Immediately cancels active capture and discards any buffered audio file.
    func cancelCapture() {
        Self.logger.notice("cancelCapture gen=\(self.captureGeneration, privacy: .public) capturing=\(self.isCapturing, privacy: .public) hasStart=\(self.startContinuation != nil, privacy: .public)")
        captureGeneration &+= 1
        isCapturing = false
        isMicInStandby = false
        didNotifyLive = false
        startTimeoutTask?.cancel()
        startTimeoutTask = nil
        liveFallbackTask?.cancel()
        liveFallbackTask = nil
        stopTimeoutTask?.cancel()
        stopTimeoutTask = nil

        finishStart(with: .failure(CaptureError.cancelled))
        finishStop()
        failPageReadyWaiters(with: CaptureError.cancelled)

        if let webView, isPageLoaded {
            webView.evaluateJavaScript("void window.clearDictationStop(true); true;", completionHandler: nil)
        }

        let writer = wavWriter
        let pendingURL = pendingWavURL
        clearSessionReferences()

        if let writer {
            Task.detached(priority: .utility) {
                writer.discard()
            }
        } else if let pendingURL {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: pendingURL)
            }
        }
    }

    /// Releases the `WKWebView` (e.g., on memory warning while idle or view controller deallocation).
    func teardown() {
        onPrewarmReady = nil
        cancelCapture()
        failPageReadyWaiters(with: CaptureError.cancelled)

        userContentController?.removeScriptMessageHandler(forName: Self.messageHandlerName)
        userContentController = nil

        if let webView {
            webView.uiDelegate = nil
            webView.navigationDelegate = nil
            webView.stopLoading()
            webView.removeFromSuperview()
        }

        webView = nil
        isPageLoaded = false
        isLoadingPage = false
        isMicInStandby = false
        consecutiveZeroAudioCaptures = 0
    }

    // MARK: - Private WebView Setup

    private func ensureWebViewLoaded() {
        guard let hostView else { return }

        if webView == nil {
            let controller = WKUserContentController()
            let weakHandler = WeakScriptMessageHandler(delegate: self)
            controller.add(weakHandler, name: Self.messageHandlerName)
            #if DEBUG
            if let script = debugAtDocumentStartScript {
                controller.addUserScript(WKUserScript(
                    source: script,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                ))
            }
            #endif

            let config = WKWebViewConfiguration()
            config.userContentController = controller
            config.allowsInlineMediaPlayback = true
            config.mediaTypesRequiringUserActionForPlayback = []
            config.websiteDataStore = .nonPersistent()

            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: config)
            view.uiDelegate = self
            view.navigationDelegate = self
            view.alpha = 0.02
            view.isUserInteractionEnabled = false
            view.isOpaque = false
            view.backgroundColor = .clear
            view.scrollView.isScrollEnabled = false
            view.isAccessibilityElement = false
            view.accessibilityElementsHidden = true

            installWebView(view, in: hostView)
            userContentController = controller
            webView = view
        } else if let existing = webView, existing.superview !== hostView {
            existing.removeFromSuperview()
            installWebView(existing, in: hostView)
        }

        if !isPageLoaded && !isLoadingPage {
            isLoadingPage = true
            webView?.loadHTMLString(Self.captureHTML, baseURL: Self.captureBaseURL)
        }
    }

    private func installWebView(_ view: WKWebView, in parent: UIView) {
        view.translatesAutoresizingMaskIntoConstraints = true
        view.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        parent.addSubview(view)
        parent.sendSubviewToBack(view)
    }

    private func awaitPageReady() async throws {
        ensureWebViewLoaded()
        if isPageLoaded { return }

        let waiterID = UUID()
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(7))
            guard let self, !Task.isCancelled else { return }
            if !self.isPageLoaded {
                // Reset stalled page load state so the next startCapture() can reload cleanly
                // instead of being wedged with `isLoadingPage == true` forever.
                self.webView?.stopLoading()
                self.isLoadingPage = false
            }
            self.failPageReadyWaiter(id: waiterID, with: CaptureError.startTimedOut)
        }
        defer { timeoutTask.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if isPageLoaded {
                    continuation.resume()
                    return
                }
                if Task.isCancelled {
                    continuation.resume(throwing: CaptureError.cancelled)
                    return
                }
                pageReadyWaiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.failPageReadyWaiter(id: waiterID, with: CaptureError.cancelled)
            }
        }
    }

    private func resumePageReadyWaiters() {
        let pending = pageReadyWaiters
        pageReadyWaiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume()
        }
    }

    private func failPageReadyWaiters(with error: Error) {
        let pending = pageReadyWaiters
        pageReadyWaiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume(throwing: error)
        }
    }

    private func failPageReadyWaiter(id: UUID, with error: Error) {
        guard let index = pageReadyWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = pageReadyWaiters.remove(at: index)
        waiter.continuation.resume(throwing: error)
    }

    private func abortStart(with error: Error, stopJS: Bool) {
        Self.logger.error("abortStart gen=\(self.captureGeneration, privacy: .public) stopJS=\(stopJS, privacy: .public) err=\(error.localizedDescription, privacy: .public)")
        captureGeneration &+= 1
        isCapturing = false
        if stopJS, let webView, isPageLoaded {
            webView.evaluateJavaScript("void window.clearDictationStop(true); true;", completionHandler: nil)
        }
        let writer = wavWriter
        let pendingURL = pendingWavURL
        clearSessionReferences()
        if let writer {
            Task.detached(priority: .utility) { writer.discard() }
        } else if let pendingURL {
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: pendingURL) }
        }
        finishStart(with: .failure(error))
    }

    private func finishStart(with result: Result<Void, Error>) {
        startTimeoutTask?.cancel()
        startTimeoutTask = nil
        guard let continuation = startContinuation else { return }
        startContinuation = nil
        continuation.resume(with: result)
    }

    private func finishStop() {
        stopTimeoutTask?.cancel()
        stopTimeoutTask = nil
        guard let continuation = stopContinuation else { return }
        stopContinuation = nil
        continuation.resume()
    }

    private func clearSessionReferences() {
        liveFallbackTask?.cancel()
        liveFallbackTask = nil
        didNotifyLive = false
        maxObservedPeak = 0
        captureStartClock = nil
        capturePageWaitMs = 0
        captureReusedWebView = false
        captureGetUserMediaMs = nil
        captureAudioGraphMs = nil
        captureReusedAudioContext = false
        captureReusedMicStream = false
        captureStartupMetrics = nil
        wavWriter = nil
        pendingWavURL = nil
        onLiveCallback = nil
        onLevelCallback = nil
        onErrorCallback = nil
        onPCMChunkCallback = nil
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now)
        let ms = Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }

    private func notifyLiveIfNeeded(payload: [String: Any]? = nil) {
        guard isCapturing, !didNotifyLive else { return }
        didNotifyLive = true
        liveFallbackTask?.cancel()
        liveFallbackTask = nil
        if let startClock = captureStartClock {
            let totalMs = Self.elapsedMilliseconds(since: startClock)
            let firstAudioMs = (payload?["firstAudioMs"] as? NSNumber)?.intValue
            let watchdogRecovered = (payload?["watchdogRecovered"] as? Bool) ?? false
            let metrics = CaptureStartupMetrics(
                totalMs: totalMs,
                pageWaitMs: capturePageWaitMs,
                getUserMediaMs: captureGetUserMediaMs,
                audioGraphMs: captureAudioGraphMs,
                firstAudioMs: firstAudioMs,
                reusedWebView: captureReusedWebView,
                reusedAudioContext: captureReusedAudioContext,
                reusedMicStream: captureReusedMicStream,
                watchdogRecovered: watchdogRecovered
            )
            captureStartupMetrics = metrics
            Self.logger.notice(
                "captureLive gen=\(self.captureGeneration, privacy: .public) totalMs=\(metrics.totalMs, privacy: .public) pageWaitMs=\(metrics.pageWaitMs, privacy: .public) gumMs=\(metrics.getUserMediaMs ?? -1, privacy: .public) graphMs=\(metrics.audioGraphMs ?? -1, privacy: .public) firstAudioMs=\(metrics.firstAudioMs ?? -1, privacy: .public) reusedWebView=\(metrics.reusedWebView, privacy: .public) reusedCtx=\(metrics.reusedAudioContext, privacy: .public) reusedMic=\(metrics.reusedMicStream, privacy: .public) recovered=\(metrics.watchdogRecovered, privacy: .public)"
            )
        }
        onLiveCallback?()
    }
}

// MARK: - WKScriptMessageHandler

extension KeyboardWebCapture: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.messageHandlerName,
              let payload = message.body as? [String: Any],
              let type = payload["type"] as? String else {
            return
        }

        if type == "standbyEnded" {
            Self.logger.notice("didReceive standbyEnded")
            if !isCapturing {
                isMicInStandby = false
                onStandbyEnded?()
            }
            return
        }

        // Ignore stale JS messages belonging to a superseded or cancelled capture generation.
        if let genNumber = payload["generation"] as? NSNumber {
            if type != "pcm" && type != "level" {
                Self.logger.notice("didReceive type=\(type, privacy: .public) msgGen=\(genNumber.uint64Value, privacy: .public) curGen=\(self.captureGeneration, privacy: .public) payload=\(String(describing: payload), privacy: .public)")
            }
            guard genNumber.uint64Value == captureGeneration else { return }
        } else {
            Self.logger.error("didReceive missing generation type=\(type, privacy: .public)")
            return
        }

        switch type {
        case "started":
            guard isCapturing, startContinuation != nil, let url = pendingWavURL else {
                if let webView, isPageLoaded {
                    webView.evaluateJavaScript("void window.clearDictationStop(true); true;", completionHandler: nil)
                }
                finishStart(with: .failure(CaptureError.cancelled))
                return
            }
            let rawRate = (payload["rate"] as? Double) ?? Double(payload["rate"] as? Int ?? 16000)
            let sampleRate = (rawRate.isFinite && rawRate > 0) ? rawRate : 16000
            isMicInStandby = false
            captureGetUserMediaMs = (payload["gumMs"] as? NSNumber)?.intValue
            captureAudioGraphMs = (payload["audioGraphMs"] as? NSNumber)?.intValue
            captureReusedAudioContext = (payload["reusedAudioContext"] as? Bool) ?? false
            captureReusedMicStream = (payload["reusedMicStream"] as? Bool) ?? false
            do {
                wavWriter = try AudioWAVWriter(url: url, sampleRate: sampleRate)
                let generation = captureGeneration
                liveFallbackTask?.cancel()
                // Never fake `.recording` before CoreAudio delivers real frames; instead, if no audio
                // arrives within 3 s (even after JS auto-recovery), fail loudly instead of silently
                // recording 0 bytes and losing the user's speech.
                liveFallbackTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    guard let self,
                          !Task.isCancelled,
                          self.captureGeneration == generation,
                          self.isCapturing,
                          !self.didNotifyLive else { return }
                    Self.logger.error("liveWatchdog fired gen=\(generation, privacy: .public): 0 audio frames after 3s")
                    self.captureGeneration &+= 1
                    self.isCapturing = false
                    let errorCallback = self.onErrorCallback
                    let writer = self.wavWriter
                    self.clearSessionReferences()
                    // Respawn the WKWebView so a wedged WebContent / CoreAudio process doesn't persist
                    // across the user's immediate retry.
                    self.teardownAndPrewarmIfAttached()
                    if let writer {
                        Task.detached(priority: .utility) { writer.discard() }
                    }
                    errorCallback?("Microphone didn't receive audio — try again.")
                }
                finishStart(with: .success(()))
            } catch {
                abortStart(with: CaptureError.writerCreationFailed(error.localizedDescription), stopJS: true)
            }

        case "rate":
            guard isCapturing, !didNotifyLive else { return }
            let newRate = (payload["rate"] as? Double) ?? Double(payload["rate"] as? Int ?? 16000)
            guard newRate.isFinite, newRate > 0 else { return }
            guard let existing = wavWriter, abs(existing.sampleRate - newRate) >= 1.0 else { return }
            let replacementURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("cleardictation-\(UUID().uuidString).wav")
            do {
                let replacement = try AudioWAVWriter(url: replacementURL, sampleRate: newRate)
                wavWriter = replacement
                pendingWavURL = replacementURL
                Task.detached(priority: .utility) { existing.discard() }
            } catch {
                // Never leave the previous writer attached to a wrong-rate or unlinked file.
                captureGeneration &+= 1
                isCapturing = false
                let errorCallback = onErrorCallback
                clearSessionReferences()
                if let webView, isPageLoaded {
                    webView.evaluateJavaScript("void window.clearDictationStop(true); true;", completionHandler: nil)
                }
                Task.detached(priority: .utility) { existing.discard() }
                errorCallback?(CaptureError.writerCreationFailed(error.localizedDescription).localizedDescription)
            }

        case "live":
            notifyLiveIfNeeded(payload: payload)

        case "pcm":
            guard isCapturing || stopContinuation != nil else { return }
            notifyLiveIfNeeded(payload: nil)
            if let peak = payload["peak"] as? Double {
                let clamped = Float(min(max(peak, 0), 1))
                if clamped > maxObservedPeak {
                    maxObservedPeak = clamped
                }
            }
            guard let writer = wavWriter else { return }
            if let base64 = payload["data"] as? String,
               let pcmData = Data(base64Encoded: base64),
               !pcmData.isEmpty {
                writer.append(pcm16Data: pcmData)
                onPCMChunkCallback?(pcmData, writer.sampleRate)
            }
            // PCM carries the second half's peak. The midpoint message has no audio.
            fallthrough

        case "level":
            guard isCapturing || stopContinuation != nil, let peak = payload["peak"] as? Double else { return }
            let clampedPeak = Float(min(max(peak, 0), 1))
            if clampedPeak > maxObservedPeak {
                maxObservedPeak = clampedPeak
            }
            // Both processors flush digital-zero pre-roll through the normal PCM path.
            // Keep those frames in the WAV, but start the meter at the first real peak.
            guard isCapturing, maxObservedPeak > 0 else { return }
            onLevelCallback?(clampedPeak)

        case "stopped":
            let micHot = (payload["micHot"] as? Bool) ?? false
            if stopContinuation != nil {
                isMicInStandby = micHot
                finishStop()
            } else if micHot {
                // Late acknowledgement after stop already timed out: never leave an untimed mic open.
                isMicInStandby = false
                if !isCapturing, let webView, isPageLoaded {
                    webView.evaluateJavaScript("void window.clearDictationReleaseStandby(); true;", completionHandler: nil)
                }
            }

        case "error":
            let messageText = (payload["message"] as? String) ?? "Microphone capture error."
            if startContinuation != nil {
                let error: CaptureError = isLockdownModeActive
                    ? .lockdownModeBlocked
                    : .startFailed(messageText)
                abortStart(with: error, stopJS: false)
            } else if isCapturing {
                isCapturing = false
                let errorCallback = onErrorCallback
                let writer = wavWriter
                clearSessionReferences()
                if let writer {
                    Task.detached(priority: .utility) { writer.discard() }
                }
                let resolvedMessage = isLockdownModeActive
                    ? (CaptureError.lockdownModeBlocked.errorDescription ?? messageText)
                    : messageText
                errorCallback?(resolvedMessage)
            }

        default:
            break
        }
    }
}

// MARK: - WKUIDelegate

extension KeyboardWebCapture: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        decisionHandler(type == .microphone ? .grant : .deny)
    }
}

// MARK: - WKNavigationDelegate

extension KeyboardWebCapture: WKNavigationDelegate {
    private func completePrewarmReady() {
        let callback = onPrewarmReady
        onPrewarmReady = nil
        callback?()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoadingPage = false
        isPageLoaded = true
        resumePageReadyWaiters()
        completePrewarmReady()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoadingPage = false
        isPageLoaded = false
        completePrewarmReady()
        failPageReadyWaiters(with: CaptureError.pageLoadFailed(error.localizedDescription))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoadingPage = false
        isPageLoaded = false
        completePrewarmReady()
        failPageReadyWaiters(with: CaptureError.pageLoadFailed(error.localizedDescription))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let wasStandby = isMicInStandby
        isPageLoaded = false
        isLoadingPage = false
        isMicInStandby = false
        completePrewarmReady()
        failPageReadyWaiters(with: CaptureError.webContentTerminated)

        if startContinuation != nil {
            abortStart(with: CaptureError.webContentTerminated, stopJS: false)
        } else if isCapturing {
            captureGeneration &+= 1
            isCapturing = false
            let callback = onErrorCallback
            let writer = wavWriter
            clearSessionReferences()
            if let writer {
                Task.detached(priority: .utility) { writer.discard() }
            }
            callback?(CaptureError.webContentTerminated.localizedDescription)
        } else if wasStandby {
            onStandbyEnded?()
        }

        finishStop()
    }
}

// MARK: - WeakScriptMessageHandler

@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - Inline Audio Capture HTML/JS

private extension KeyboardWebCapture {
    static let captureHTML: String = """
    <!doctype html>
    <html>
    <head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"></head>
    <body>
    <script>
    (function () {
      'use strict';

      const TARGET_RATE = 16000;
      const CHUNK_SAMPLES = 1600; // 100ms at 16 kHz

      let activeSessionId = 0;
      let activeGeneration = 0;
      let capturePhase = 'idle'; // 'idle' | 'standby' | 'starting' | 'recording' | 'draining'
      let pendingIdleReset = false;
      let mediaStream = null;
      let audioCtx = null;
      let audioCtxInitPromise = null;
      let workletModuleLoaded = false;
      let sourceNode = null;
      let sinkNode = null;
      let workletNode = null;
      let scriptNode = null;
      let scriptFlushFn = null;
      let workletBlobURL = null;
      let interruptionTimer = null;
      let firstFrameWatchdog = null;
      let flushResolver = null;
      let pendingSuspendPromise = null;

      function post(payload, generation) {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.capture) {
            const msg = Object.assign({ generation: generation !== undefined ? generation : activeGeneration }, payload);
            window.webkit.messageHandlers.capture.postMessage(msg);
          }
        } catch (_) {}
      }

      function int16ToBase64(int16Array) {
        const bytes = new Uint8Array(int16Array.buffer, int16Array.byteOffset, int16Array.byteLength);
        const step = 8192;
        let binary = '';
        for (let i = 0; i < bytes.length; i += step) {
          const slice = bytes.subarray(i, Math.min(i + step, bytes.length));
          binary += String.fromCharCode.apply(null, slice);
        }
        return btoa(binary);
      }

      function postPCM(int16Array, peak, generation) {
        if (!int16Array || int16Array.length === 0) return;
        post({
          type: 'pcm',
          data: int16ToBase64(int16Array),
          peak: Math.min(1, Math.max(0, Number.isFinite(peak) ? peak : 0))
        }, generation);
      }

      function makeWorkletSource() {
        return `
          class ClearDictationProcessor extends AudioWorkletProcessor {
            constructor(options) {
              super();
              const opts = (options && options.processorOptions) || {};
              this.inputRate = opts.inputRate || sampleRate || 48000;
              this.targetRate = opts.targetRate || 16000;
              this.ratio = this.inputRate / this.targetRate;
              this.chunkSize = opts.chunkSize || 1600;
              this.allowSilentLive = Boolean(opts.allowSilentLive);
              this.trackMuted = Boolean(opts.trackMuted);
              this.maxPreRollSamples = Math.max(this.chunkSize, Math.round(this.targetRate * 0.5));
              this.preRoll = new Int16Array(this.maxPreRollSamples);
              this.preRollHead = 0;
              this.preRollCount = Math.min(
                this.maxPreRollSamples,
                Math.max(0, Math.round(Number(opts.initialPreRollSamples) || 0))
              );
              this.preRollReportStep = Math.max(1, Math.round(this.targetRate * 0.016));
              this.lastReportedPreRoll = this.preRollCount;
              this.outBuffer = new Int16Array(this.chunkSize);
              this.outIndex = 0;
              this.peak = 0;
              this.accum = 0;
              this.weightRemaining = this.ratio;
              this.stopped = false;
              this.sentLive = false;
              this.sentBlock = false;
              this.hasNonZero = false;
              this.unmutedBlockCount = 0;

              this.port.onmessage = (event) => {
                if (!event.data) return;
                if (event.data.type === 'trackMuted') {
                  this.trackMuted = Boolean(event.data.muted);
                } else if (event.data.type === 'allowSilentLive') {
                  this.allowSilentLive = true;
                  if (!this.trackMuted && !this.sentLive && this.unmutedBlockCount >= 2) {
                    this.sentLive = true;
                    this.port.postMessage({ type: 'live', hasAudio: false });
                    this.flushPreRoll();
                  }
                } else if (event.data.type === 'flush') {
                  this.flushRemaining();
                  this.stopped = true;
                  this.port.postMessage({ type: 'flushed' });
                }
              };
            }

            emitQuantizedSample(int16Val, qPeak) {
              if (qPeak > this.peak) this.peak = qPeak;
              this.outBuffer[this.outIndex++] = int16Val;
              // Meter each half independently. Only the second peak travels with PCM.
              if (this.outIndex === this.chunkSize / 2) {
                this.port.postMessage({ type: 'level', peak: this.peak });
                this.peak = 0;
              } else if (this.outIndex >= this.chunkSize) {
                const payload = this.outBuffer.slice(0, this.outIndex);
                const peak = this.peak;
                this.outIndex = 0;
                this.peak = 0;
                this.port.postMessage({ type: 'chunk', buffer: payload.buffer, peak }, [payload.buffer]);
              }
            }

            flushPreRoll() {
              const count = this.preRollCount;
              const start = this.preRollHead;
              const cap = this.maxPreRollSamples;
              this.preRollCount = 0;
              this.preRollHead = 0;
              for (let i = 0; i < count; i++) {
                const s = this.preRoll[(start + i) % cap];
                const p = s === -32768 ? 1.0 : Math.abs(s) / 32768;
                this.emitQuantizedSample(s, p);
              }
            }

            pushSample(sample) {
              const clamped = Math.max(-1, Math.min(1, sample));
              const int16Val = clamped < 0 ? Math.round(clamped * 32768) : Math.round(clamped * 32767);
              const qPeak = int16Val === -32768 ? 1.0 : Math.abs(int16Val) / 32768;

              if (int16Val !== 0) {
                if (!this.hasNonZero) {
                  this.hasNonZero = true;
                  if (!this.sentLive) {
                    this.sentLive = true;
                    this.port.postMessage({ type: 'live', hasAudio: true });
                    this.flushPreRoll();
                  } else {
                    this.port.postMessage({ type: 'audio' });
                  }
                }
                this.emitQuantizedSample(int16Val, qPeak);
                return;
              }

              if (!this.sentLive) {
                // Buffer bounded pre-roll (up to 500 ms) so noise-gated microphones preserve full
                // duration once speech starts, while holding back 'live' & PCM so the 450 ms watchdog
                // still detects and recovers wedged/muted all-zero streams.
                if (this.preRollCount < this.maxPreRollSamples) {
                  this.preRoll[(this.preRollHead + this.preRollCount) % this.maxPreRollSamples] = 0;
                  this.preRollCount += 1;
                } else {
                  this.preRoll[this.preRollHead] = 0;
                  this.preRollHead = (this.preRollHead + 1) % this.maxPreRollSamples;
                }
                return;
              }

              this.emitQuantizedSample(0, 0);
            }

            flushRemaining() {
              if (this.sentLive && this.outIndex > 0) {
                const payload = this.outBuffer.slice(0, this.outIndex);
                const peak = this.peak;
                this.outIndex = 0;
                this.peak = 0;
                this.port.postMessage({ type: 'chunk', buffer: payload.buffer, peak }, [payload.buffer]);
              }
            }

            process(inputs) {
              if (this.stopped) return false;
              const input = inputs && inputs[0];
              if (!input || input.length === 0) return true;
              const channel = input[0];
              if (!channel || channel.length === 0) return true;

              if (!this.sentBlock) {
                this.sentBlock = true;
                this.port.postMessage({ type: 'block' });
              }
              if (this.trackMuted && !this.sentLive) {
                return true;
              }
              this.unmutedBlockCount += 1;

              if (this.ratio <= 1.0 + 1e-6) {
                for (let i = 0; i < channel.length; i++) {
                  this.pushSample(channel[i]);
                }
              } else {
                // Boxcar anti-aliasing averaging downsampler with exact fractional boundary weighting.
                const invRatio = 1.0 / this.ratio;
                for (let i = 0; i < channel.length; i++) {
                  const sample = channel[i];
                  let sampleWeight = 1.0;
                  while (sampleWeight > 0) {
                    if (sampleWeight >= this.weightRemaining) {
                      this.accum += sample * this.weightRemaining;
                      this.pushSample(this.accum * invRatio);
                      sampleWeight -= this.weightRemaining;
                      this.accum = 0;
                      this.weightRemaining = this.ratio;
                    } else {
                      this.accum += sample * sampleWeight;
                      this.weightRemaining -= sampleWeight;
                      sampleWeight = 0;
                    }
                  }
                }
              }

              if (!this.trackMuted && !this.sentLive && this.preRollCount > this.lastReportedPreRoll) {
                if (this.preRollCount - this.lastReportedPreRoll >= this.preRollReportStep || this.preRollCount >= this.maxPreRollSamples) {
                  this.lastReportedPreRoll = this.preRollCount;
                  this.port.postMessage({ type: 'preRoll', seconds: this.preRollCount / this.targetRate });
                }
              }

              if (!this.trackMuted && !this.sentLive && this.allowSilentLive && this.unmutedBlockCount >= 2) {
                this.sentLive = true;
                this.port.postMessage({ type: 'live', hasAudio: false });
                this.flushPreRoll();
              }
              return true;
            }
          }
          registerProcessor('cleardictation-processor', ClearDictationProcessor);
        `;
      }

      function ensureWorkletBlobURL() {
        if (!workletBlobURL && typeof Blob !== 'undefined' && typeof URL !== 'undefined' && URL.createObjectURL) {
          try {
            const blob = new Blob([makeWorkletSource()], { type: 'application/javascript' });
            workletBlobURL = URL.createObjectURL(blob);
          } catch (_) {}
        }
        return workletBlobURL;
      }

      async function resumeWithTimeout(ctx, timeoutMs) {
        if (!ctx) return false;
        if (ctx.state === 'running') return true;
        try {
          await Promise.race([
            ctx.resume(),
            new Promise((resolve) => setTimeout(resolve, timeoutMs))
          ]);
        } catch (_) {}
        return ctx.state === 'running';
      }

      function ensureAudioContextInstance() {
        const AudioCtx = window.AudioContext || window.webkitAudioContext;
        if (!AudioCtx) {
          throw new Error('Microphone capture is unavailable in this keyboard.');
        }
        if (!audioCtx || audioCtx.state === 'closed') {
          workletModuleLoaded = false;
          audioCtxInitPromise = null;
          // Use the device's native hardware sample rate so WebKit's MediaStreamAudioSourceNode
          // avoids cross-rate software resampling glitches on iOS route changes; ClearDictationProcessor
          // anti-aliases and downsamples cleanly to 16 kHz.
          audioCtx = new AudioCtx();
          sinkNode = audioCtx.createGain();
          sinkNode.gain.value = 0;
          sinkNode.connect(audioCtx.destination);
        }
        return audioCtx;
      }

      function ensureWorkletModuleLoaded(targetCtx) {
        if (!targetCtx) {
          return Promise.resolve(false);
        }
        if (workletModuleLoaded && audioCtx === targetCtx) {
          return Promise.resolve(true);
        }
        if (audioCtxInitPromise && audioCtx === targetCtx) {
          return audioCtxInitPromise;
        }
        if (!targetCtx.audioWorklet || typeof AudioWorkletNode === 'undefined') {
          return Promise.resolve(false);
        }
        const url = ensureWorkletBlobURL();
        if (!url) {
          return Promise.resolve(false);
        }
        const loadPromise = (async () => {
          try {
            await targetCtx.audioWorklet.addModule(url);
            if (audioCtx === targetCtx) {
              workletModuleLoaded = true;
              return true;
            }
          } catch (_) {
            if (audioCtx === targetCtx) {
              workletModuleLoaded = false;
            }
          }
          return false;
        })();
        audioCtxInitPromise = loadPromise;
        loadPromise.finally(() => {
          if (audioCtxInitPromise === loadPromise) {
            audioCtxInitPromise = null;
          }
        });
        return loadPromise;
      }

      async function prepareAudioContextAndResume(loadWorklet) {
        const targetCtx = ensureAudioContextInstance();
        // Overlap AudioContext.resume() with audioWorklet.addModule() instead of running serially.
        const resumePromise = resumeWithTimeout(targetCtx, 350);
        const modulePromise = loadWorklet ? ensureWorkletModuleLoaded(targetCtx) : Promise.resolve(false);
        const [isRunning] = await Promise.all([resumePromise, modulePromise]);
        return { ctx: targetCtx, isRunning };
      }

      window.clearDictationPrewarm = function () {
        // Prepare the worklet Blob URL eagerly without instantiating AudioContext before
        // getUserMedia activates iOS's audio session (creating AudioContext while backgrounded
        // or pre-presentation can wedge it in 'suspended'/'interrupted' on iOS WebKit).
        ensureWorkletBlobURL();
        return true;
      };

      function clearInterruptionTimer() {
        if (interruptionTimer) {
          clearInterval(interruptionTimer);
          interruptionTimer = null;
        }
      }

      function clearFirstFrameWatchdog() {
        if (firstFrameWatchdog) {
          clearTimeout(firstFrameWatchdog);
          firstFrameWatchdog = null;
        }
      }

      function disconnectAudioNodes() {
        clearInterruptionTimer();
        clearFirstFrameWatchdog();
        if (flushResolver) {
          const resolve = flushResolver;
          flushResolver = null;
          resolve();
        }
        if (workletNode) {
          try { workletNode.port.onmessage = null; } catch (_) {}
          try { workletNode.disconnect(); } catch (_) {}
          workletNode = null;
        }
        if (scriptNode) {
          try { scriptNode.onaudioprocess = null; } catch (_) {}
          try { scriptNode.disconnect(); } catch (_) {}
          scriptNode = null;
        }
        scriptFlushFn = null;
        if (sourceNode) {
          try { sourceNode.disconnect(); } catch (_) {}
          sourceNode = null;
        }
        if (audioCtx) {
          try { audioCtx.onstatechange = null; } catch (_) {}
        }
      }

      function disconnectAndStopTracks() {
        disconnectAudioNodes();
        if (mediaStream) {
          try {
            mediaStream.getTracks().forEach((track) => {
              track.onended = null;
              track.onmute = null;
              track.onunmute = null;
              track.stop();
            });
          } catch (_) {}
          mediaStream = null;
        }
      }

      function suspendAudioContextAsync(expectedSessionId) {
        if (!audioCtx || audioCtx.state !== 'running') {
          return Promise.resolve();
        }
        if (expectedSessionId !== undefined && expectedSessionId !== activeSessionId) {
          return Promise.resolve();
        }
        const ctx = audioCtx;
        const p = Promise.resolve()
          .then(() => {
            if (expectedSessionId !== undefined && expectedSessionId !== activeSessionId) return;
            if (ctx && ctx.state === 'running') {
              return ctx.suspend();
            }
          })
          .catch(() => {})
          .finally(() => {
            if (pendingSuspendPromise === p) {
              pendingSuspendPromise = null;
            }
          });
        pendingSuspendPromise = p;
        return p;
      }

      async function teardownSessionAudio(expectedSessionId) {
        if (expectedSessionId !== undefined && expectedSessionId !== activeSessionId) {
          return;
        }
        disconnectAndStopTracks();
        if (pendingSuspendPromise) {
          try { await pendingSuspendPromise; } catch (_) {}
        }
        if (expectedSessionId !== undefined && expectedSessionId !== activeSessionId) {
          return;
        }
        await suspendAudioContextAsync(expectedSessionId);
      }

      function cleanupStaleStream(stream) {
        if (!stream) return;
        if (mediaStream === stream) {
          mediaStream = null;
        }
        try {
          stream.getTracks().forEach((t) => {
            t.onended = null;
            t.onmute = null;
            t.onunmute = null;
            t.stop();
          });
        } catch (_) {}
      }

      async function acquireMicStream() {
        return navigator.mediaDevices.getUserMedia({
          audio: {
            channelCount: 1,
            echoCancellation: false,
            noiseSuppression: false,
            autoGainControl: false
          }
        });
      }

      function discardAudioContext(ctxToClose) {
        const target = ctxToClose || audioCtx;
        if (!target) {
          audioCtxInitPromise = null;
          return;
        }
        if (audioCtx === target) {
          audioCtx = null;
          sinkNode = null;
          workletModuleLoaded = false;
          audioCtxInitPromise = null;
          pendingSuspendPromise = null;
        }
        try { target.onstatechange = null; } catch (_) {}
        try { target.close().catch(() => {}); } catch (_) {}
      }

      async function settleOrResetPendingSuspend(sessionId) {
        if (!pendingSuspendPromise) return;
        const p = pendingSuspendPromise;
        let settled = false;
        await Promise.race([
          p.then(() => { settled = true; }, () => { settled = true; }),
          new Promise((resolve) => setTimeout(resolve, 150))
        ]);
        if (sessionId !== activeSessionId) return;
        if (!settled && audioCtx) {
          // A prior suspend() is still in flight; detach and close that AudioContext instead
          // of racing getUserMedia() / resume() against an incomplete WebKit audio session teardown.
          discardAudioContext(audioCtx);
        }
      }

      function trackCanFlow(track) {
        return Boolean(track && track.enabled !== false && !track.muted && track.readyState === 'live');
      }

      window.clearDictationReleaseStandby = function () {
        if (capturePhase !== 'standby') {
          return false;
        }
        const sid = ++activeSessionId;
        capturePhase = 'idle';
        disconnectAndStopTracks();
        suspendAudioContextAsync(sid);
        return true;
      };

      window.clearDictationResetAudioContext = function () {
        if (capturePhase === 'draining') {
          pendingIdleReset = true;
          return false;
        }
        if (capturePhase !== 'idle' && capturePhase !== 'standby') {
          return false;
        }
        pendingIdleReset = false;
        activeSessionId += 1;
        capturePhase = 'idle';
        disconnectAndStopTracks();
        discardAudioContext(audioCtx);
        return true;
      };

      async function startCaptureAsync(options) {
        const sessionId = ++activeSessionId;
        const generation = Number(options && options.generation) || 0;
        const wasStandby = (capturePhase === 'standby');
        activeGeneration = generation;
        capturePhase = 'starting';
        pendingIdleReset = false;

        let reusedStandbyStream = null;
        if (wasStandby && mediaStream) {
          const existingTrack = mediaStream.getAudioTracks()[0];
          if (trackCanFlow(existingTrack)) {
            reusedStandbyStream = mediaStream;
          }
        }

        if (reusedStandbyStream) {
          // Keep the warm standby microphone stream alive; only detach any lingering graph nodes.
          disconnectAudioNodes();
        } else {
          // Synchronously detach any prior nodes/tracks, discard any stalled AudioContext init from a
          // superseded session, then let any in-flight suspend() settle before getUserMedia activates audio.
          disconnectAndStopTracks();
        }
        if (audioCtxInitPromise) {
          discardAudioContext(audioCtx);
        }
        await settleOrResetPendingSuspend(sessionId);

        if (sessionId !== activeSessionId) {
          if (reusedStandbyStream && mediaStream === reusedStandbyStream) {
            cleanupStaleStream(reusedStandbyStream);
          }
          return;
        }

        let acquiredStream = reusedStandbyStream;

        try {
          if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
            throw new Error('Microphone capture is unavailable in this keyboard.');
          }

          let stream = null;
          let gumMs = 0;
          let reusedMicStream = false;
          let tGumEnd = (typeof performance !== 'undefined' && performance.now) ? performance.now() : Date.now();
          if (reusedStandbyStream && trackCanFlow(reusedStandbyStream.getAudioTracks()[0])) {
            stream = reusedStandbyStream;
            reusedMicStream = true;
          } else {
            if (reusedStandbyStream) {
              cleanupStaleStream(reusedStandbyStream);
              acquiredStream = null;
            }
            // Obtain microphone stream FIRST so iOS activates the recording audio session before
            // creating/resuming AudioContext (prevents WebKit from parking AudioContext in 'suspended').
            const tGumStart = (typeof performance !== 'undefined' && performance.now) ? performance.now() : Date.now();
            stream = await acquireMicStream();
            tGumEnd = (typeof performance !== 'undefined' && performance.now) ? performance.now() : Date.now();
            gumMs = Math.max(0, Math.round(tGumEnd - tGumStart));
            acquiredStream = stream;
          }

          if (sessionId !== activeSessionId) {
            cleanupStaleStream(acquiredStream);
            return;
          }

          mediaStream = stream;

          const bindTrackHandlers = (targetStream) => {
            const track = targetStream.getAudioTracks()[0];
            if (!track) return null;
            if (track.readyState === 'ended') {
              throw new Error('Microphone was interrupted.');
            }
            track.onended = () => {
              if ((capturePhase === 'starting' || capturePhase === 'recording') && sessionId === activeSessionId && mediaStream === targetStream) {
                capturePhase = 'idle';
                teardownSessionAudio(sessionId).then(() => {
                  if (sessionId === activeSessionId) {
                    post({ type: 'error', message: 'Microphone was interrupted.' }, generation);
                  }
                });
              }
            };
            return track;
          };

          let activeTrack = bindTrackHandlers(stream);
          let reusedAudioContext = Boolean(audioCtx && audioCtx.state !== 'closed' && workletModuleLoaded);

          let prepared = await prepareAudioContextAndResume(true);
          let ctx = prepared.ctx;
          let isRunning = prepared.isRunning;
          if (sessionId !== activeSessionId) {
            cleanupStaleStream(acquiredStream);
            return;
          }
          if (!isRunning) {
            reusedAudioContext = false;
            const closingCtx = ctx;
            if (audioCtx === closingCtx) {
              audioCtx = null;
              sinkNode = null;
              workletModuleLoaded = false;
              audioCtxInitPromise = null;
              pendingSuspendPromise = null;
            }
            try { await closingCtx.close(); } catch (_) {}
            if (sessionId !== activeSessionId) {
              cleanupStaleStream(acquiredStream);
              return;
            }
            prepared = await prepareAudioContextAndResume(true);
            ctx = prepared.ctx;
            if (sessionId !== activeSessionId) {
              cleanupStaleStream(acquiredStream);
              return;
            }
          }

          const activeCtx = audioCtx || ctx;

          // If worklet didn't load earlier while suspended, retry once now that the context is running.
          if (!workletModuleLoaded && activeCtx.audioWorklet && typeof AudioWorkletNode !== 'undefined') {
            await ensureWorkletModuleLoaded(activeCtx);
          }

          if (sessionId !== activeSessionId) {
            cleanupStaleStream(acquiredStream);
            return;
          }
          if (activeTrack && activeTrack.readyState === 'ended') {
            throw new Error('Microphone was interrupted.');
          }

          let receivedFirstBlock = false;
          let receivedNonZeroAudio = false;
          let carriedPreRollSeconds = 0;
          let didWatchdogRecover = false;
          let tGraphAttached = 0;
          const emitLive = () => {
            const nowMs = (typeof performance !== 'undefined' && performance.now) ? performance.now() : Date.now();
            const firstAudioMs = tGraphAttached > 0 ? Math.max(0, Math.round(nowMs - tGraphAttached)) : 0;
            post({
              type: 'live',
              firstAudioMs,
              watchdogRecovered: didWatchdogRecover
            }, generation);
          };
          const markFirstBlock = () => {
            receivedFirstBlock = true;
          };
          const markNonZeroAudio = () => {
            receivedFirstBlock = true;
            if (!receivedNonZeroAudio) {
              receivedNonZeroAudio = true;
              clearFirstFrameWatchdog();
            }
          };

          const disconnectTrackMuteHandlers = (track) => {
            if (!track) return;
            try {
              track.onmute = null;
              track.onunmute = null;
            } catch (_) {}
          };

          const attachProcessor = (targetCtx, targetStream, targetTrack, outputRate, forceScriptProcessor, initialAllowSilentLive, initialPreRollSamples) => {
            sourceNode = targetCtx.createMediaStreamSource(targetStream);
            if (!sinkNode) {
              sinkNode = targetCtx.createGain();
              sinkNode.gain.value = 0;
              sinkNode.connect(targetCtx.destination);
            }
            const isCurrentlyMuted = () => Boolean(targetTrack && (targetTrack.muted || targetTrack.enabled === false));

            if (workletModuleLoaded && !forceScriptProcessor) {
              const node = new AudioWorkletNode(targetCtx, 'cleardictation-processor', {
                numberOfInputs: 1,
                numberOfOutputs: 1,
                channelCount: 1,
                processorOptions: {
                  inputRate: targetCtx.sampleRate,
                  targetRate: outputRate,
                  chunkSize: CHUNK_SAMPLES,
                  allowSilentLive: Boolean(initialAllowSilentLive),
                  trackMuted: isCurrentlyMuted(),
                  initialPreRollSamples: Number(initialPreRollSamples) || 0
                }
              });

              node.port.onmessage = (event) => {
                if (sessionId !== activeSessionId) return;
                const data = event.data;
                if (!data) return;
                if (data.type === 'block') {
                  markFirstBlock();
                } else if (data.type === 'preRoll' && typeof data.seconds === 'number' && Number.isFinite(data.seconds)) {
                  carriedPreRollSeconds = Math.max(carriedPreRollSeconds, Math.min(0.5, Math.max(0, data.seconds)));
                } else if (data.type === 'audio') {
                  markNonZeroAudio();
                } else if (data.type === 'live') {
                  if (data.hasAudio) {
                    markNonZeroAudio();
                  } else {
                    markFirstBlock();
                  }
                  emitLive();
                } else if (data.type === 'level') {
                  if (data.peak > 0) {
                    markNonZeroAudio();
                  }
                  post({ type: 'level', peak: data.peak }, generation);
                } else if (data.type === 'chunk' && data.buffer) {
                  if (data.peak > 0) {
                    markNonZeroAudio();
                  } else {
                    markFirstBlock();
                  }
                  postPCM(new Int16Array(data.buffer), data.peak, generation);
                } else if (data.type === 'flushed') {
                  if (flushResolver) {
                    const resolve = flushResolver;
                    flushResolver = null;
                    resolve();
                  }
                }
              };

              sourceNode.connect(node);
              node.connect(sinkNode);
              workletNode = node;
              const controller = {
                setTrackMuted: (muted) => {
                  try { node.port.postMessage({ type: 'trackMuted', muted: Boolean(muted) }); } catch (_) {}
                },
                enableSilentLive: () => {
                  try { node.port.postMessage({ type: 'allowSilentLive' }); } catch (_) {}
                }
              };
              if (targetTrack && targetTrack.readyState === 'live') {
                targetTrack.onmute = () => {
                  if ((capturePhase !== 'starting' && capturePhase !== 'recording') || sessionId !== activeSessionId || mediaStream !== targetStream) return;
                  controller.setTrackMuted(true);
                };
                targetTrack.onunmute = () => {
                  if ((capturePhase !== 'starting' && capturePhase !== 'recording') || sessionId !== activeSessionId || mediaStream !== targetStream) return;
                  controller.setTrackMuted(false);
                };
              }
              return controller;
            } else if (typeof targetCtx.createScriptProcessor === 'function') {
              // Fallback for WebKit contexts where blob AudioWorklet modules stall or are unavailable.
              const ratio = targetCtx.sampleRate / outputRate;
              const invRatio = 1.0 / ratio;
              // Keep fallback callbacks within a 50 ms meter interval at common rates.
              const bufferFrames = targetCtx.sampleRate >= 44100 ? 2048 : targetCtx.sampleRate >= 22050 ? 1024 : 512;
              const maxPreRollSamples = Math.max(CHUNK_SAMPLES, Math.round(outputRate * 0.5));
              const preRoll = new Int16Array(maxPreRollSamples);
              let preRollHead = 0;
              let preRollCount = Math.min(
                maxPreRollSamples,
                Math.max(0, Math.round(Number(initialPreRollSamples) || 0))
              );
              const outBuffer = new Int16Array(CHUNK_SAMPLES);
              let outIndex = 0;
              let peak = 0;
              let accum = 0;
              let weightRemaining = ratio;
              let allowSilentLive = Boolean(initialAllowSilentLive);
              let sentLive = false;
              let sentBlock = false;
              let hasNonZero = false;
              let unmutedBlockCount = 0;

              const emitQuantizedSample = (int16Val, qPeak) => {
                if (qPeak > peak) peak = qPeak;
                outBuffer[outIndex++] = int16Val;
                if (outIndex === CHUNK_SAMPLES / 2) {
                  post({ type: 'level', peak }, generation);
                  peak = 0;
                } else if (outIndex >= CHUNK_SAMPLES) {
                  const payload = outBuffer.slice(0, outIndex);
                  const currentPeak = peak;
                  outIndex = 0;
                  peak = 0;
                  postPCM(payload, currentPeak, generation);
                }
              };

              const flushPreRoll = () => {
                const count = preRollCount;
                const start = preRollHead;
                preRollCount = 0;
                preRollHead = 0;
                for (let i = 0; i < count; i++) {
                  const s = preRoll[(start + i) % maxPreRollSamples];
                  const p = s === -32768 ? 1.0 : Math.abs(s) / 32768;
                  emitQuantizedSample(s, p);
                }
              };

              const pushSample = (sample) => {
                const clamped = Math.max(-1, Math.min(1, sample));
                const int16Val = clamped < 0 ? Math.round(clamped * 32768) : Math.round(clamped * 32767);
                const qPeak = int16Val === -32768 ? 1.0 : Math.abs(int16Val) / 32768;

                if (int16Val !== 0) {
                  if (!hasNonZero) {
                    hasNonZero = true;
                    markNonZeroAudio();
                    if (!sentLive) {
                      sentLive = true;
                      emitLive();
                      flushPreRoll();
                    }
                  }
                  emitQuantizedSample(int16Val, qPeak);
                  return;
                }

                if (!sentLive) {
                  if (preRollCount < maxPreRollSamples) {
                    preRoll[(preRollHead + preRollCount) % maxPreRollSamples] = 0;
                    preRollCount += 1;
                  } else {
                    preRoll[preRollHead] = 0;
                    preRollHead = (preRollHead + 1) % maxPreRollSamples;
                  }
                  return;
                }

                emitQuantizedSample(0, 0);
              };

              const processor = targetCtx.createScriptProcessor(bufferFrames, 1, 1);
              processor.onaudioprocess = (event) => {
                if (sessionId !== activeSessionId) return;
                const channel = event.inputBuffer.getChannelData(0);
                if (!channel || channel.length === 0) return;
                if (!sentBlock) {
                  sentBlock = true;
                  markFirstBlock();
                }
                if (isCurrentlyMuted() && !sentLive) {
                  return;
                }
                unmutedBlockCount += 1;
                if (ratio <= 1.0 + 1e-6) {
                  for (let i = 0; i < channel.length; i++) {
                    pushSample(channel[i]);
                  }
                } else {
                  for (let i = 0; i < channel.length; i++) {
                    const sample = channel[i];
                    let sampleWeight = 1.0;
                    while (sampleWeight > 0) {
                      if (sampleWeight >= weightRemaining) {
                        accum += sample * weightRemaining;
                        pushSample(accum * invRatio);
                        sampleWeight -= weightRemaining;
                        accum = 0;
                        weightRemaining = ratio;
                      } else {
                        accum += sample * sampleWeight;
                        weightRemaining -= sampleWeight;
                        sampleWeight = 0;
                      }
                    }
                  }
                }
                if (!isCurrentlyMuted() && !sentLive && preRollCount > 0) {
                  carriedPreRollSeconds = Math.max(carriedPreRollSeconds, Math.min(0.5, preRollCount / outputRate));
                }
                if (!isCurrentlyMuted() && !sentLive && allowSilentLive && unmutedBlockCount >= 2) {
                  sentLive = true;
                  markFirstBlock();
                  emitLive();
                  flushPreRoll();
                }
              };

              sourceNode.connect(processor);
              processor.connect(sinkNode);
              scriptNode = processor;
              scriptFlushFn = () => {
                if (sentLive && outIndex > 0) {
                  const payload = outBuffer.slice(0, outIndex);
                  const currentPeak = peak;
                  outIndex = 0;
                  peak = 0;
                  postPCM(payload, currentPeak, generation);
                }
              };
              return {
                setTrackMuted: () => {},
                enableSilentLive: () => {
                  allowSilentLive = true;
                  if (!isCurrentlyMuted() && !sentLive && unmutedBlockCount >= 2 && sessionId === activeSessionId) {
                    sentLive = true;
                    markFirstBlock();
                    emitLive();
                    flushPreRoll();
                  }
                }
              };
            } else {
              throw new Error('Audio capture processor is unavailable.');
            }
          };

          const outputRate = activeCtx.sampleRate > TARGET_RATE ? TARGET_RATE : activeCtx.sampleRate;
          attachProcessor(activeCtx, stream, activeTrack, outputRate, false, false, 0);
          tGraphAttached = (typeof performance !== 'undefined' && performance.now) ? performance.now() : Date.now();
          const audioGraphMs = Math.max(0, Math.round(tGraphAttached - tGumEnd));

          capturePhase = 'recording';

          const startRecoveryTimer = () => {
            if (interruptionTimer) return;
            interruptionTimer = setInterval(() => {
              if (capturePhase !== 'recording' || sessionId !== activeSessionId || !audioCtx) {
                clearInterruptionTimer();
                return;
              }
              if (audioCtx.state === 'running') {
                clearInterruptionTimer();
                return;
              }
              if (audioCtx.state === 'suspended' || audioCtx.state === 'interrupted') {
                audioCtx.resume().catch(() => {});
              }
            }, 250);
          };

          const bindStateChange = (targetCtx) => {
            targetCtx.onstatechange = () => {
              if (capturePhase !== 'recording' || sessionId !== activeSessionId || !audioCtx) {
                clearInterruptionTimer();
                return;
              }
              if (audioCtx.state === 'running') {
                clearInterruptionTimer();
              } else if (audioCtx.state === 'suspended' || audioCtx.state === 'interrupted') {
                audioCtx.resume().catch(() => {});
                startRecoveryTimer();
              }
            };
          };

          bindStateChange(activeCtx);

          if (activeCtx.state !== 'running') {
            startRecoveryTimer();
          }

          // Self-healing watchdog: if AudioWorklet hasn't produced any non-zero audio within 450 ms
          // (either stalled with 0 frames, or ticking pure digital zeros from a wedged iOS WebKit
          // AudioContext / muted MediaStream), rebuild a fresh AudioContext (and fresh MediaStream
          // when the current stream was silent/muted) and fall back to ScriptProcessorNode.
          firstFrameWatchdog = setTimeout(async () => {
            firstFrameWatchdog = null;
            if (capturePhase !== 'recording' || sessionId !== activeSessionId || receivedNonZeroAudio || !mediaStream) {
              return;
            }
            const stalledWorklet = Boolean(workletNode);
            const trackMuted = Boolean(activeTrack && (activeTrack.muted || activeTrack.enabled === false));
            const needsFreshStream = receivedFirstBlock || trackMuted;
            const forceScriptFallback = stalledWorklet || needsFreshStream;
            didWatchdogRecover = true;
            if (needsFreshStream) {
              disconnectAndStopTracks();
            } else {
              disconnectAudioNodes();
            }
            if (audioCtx) {
              const closingCtx = audioCtx;
              audioCtx = null;
              sinkNode = null;
              workletModuleLoaded = false;
              audioCtxInitPromise = null;
              pendingSuspendPromise = null;
              try { await closingCtx.close(); } catch (_) {}
            }
            if (capturePhase !== 'recording' || sessionId !== activeSessionId) return;
            let recoveryStream = mediaStream;
            if (needsFreshStream) {
              let freshStream = null;
              try {
                freshStream = await acquireMicStream();
              } catch (_) {
                return;
              }
              if (capturePhase !== 'recording' || sessionId !== activeSessionId) {
                cleanupStaleStream(freshStream);
                return;
              }
              mediaStream = freshStream;
              recoveryStream = freshStream;
              try {
                activeTrack = bindTrackHandlers(freshStream);
              } catch (_) {
                cleanupStaleStream(freshStream);
                return;
              }
            }
            if (!recoveryStream) return;
            try {
              const recoveredPrepared = await prepareAudioContextAndResume(!forceScriptFallback);
              const recoveredCtx = recoveredPrepared.ctx;
              if (capturePhase !== 'recording' || sessionId !== activeSessionId || !mediaStream) {
                if (audioCtx === recoveredCtx && capturePhase === 'idle') {
                  suspendAudioContextAsync();
                }
                return;
              }
              const recoveredRate = recoveredCtx.sampleRate > TARGET_RATE ? TARGET_RATE : recoveredCtx.sampleRate;
              const actualRate = outputRate <= recoveredCtx.sampleRate ? outputRate : recoveredRate;
              if (actualRate !== outputRate) {
                post({ type: 'rate', rate: actualRate }, generation);
              }
              // Only allow silent live transition when the track is actually enabled and unmuted;
              // a muted track cannot deliver live samples, so wait for 'unmute' within Swift's watchdog.
              const canAllowSilentLive = trackCanFlow(activeTrack);
              // Preserve bounded startup pre-roll across watchdog recovery (scaled to actualRate) so
              // short noise-gated dictations don't fail the 200 ms minimum duration check.
              const initialPreRollSamples = Math.round(carriedPreRollSeconds * actualRate);
              carriedPreRollSeconds = 0;
              disconnectTrackMuteHandlers(activeTrack);
              const controller = attachProcessor(
                recoveredCtx,
                recoveryStream,
                activeTrack,
                actualRate,
                forceScriptFallback,
                canAllowSilentLive,
                initialPreRollSamples
              );
              if (activeTrack && !canAllowSilentLive && activeTrack.readyState === 'live') {
                const watchedTrack = activeTrack;
                watchedTrack.onunmute = () => {
                  if (capturePhase !== 'recording' || sessionId !== activeSessionId || mediaStream !== recoveryStream) {
                    return;
                  }
                  controller.setTrackMuted(false);
                  if (trackCanFlow(watchedTrack)) {
                    controller.enableSilentLive();
                  }
                };
              }
              bindStateChange(recoveredCtx);
              if (recoveredCtx.state !== 'running') {
                startRecoveryTimer();
              }
            } catch (_) {}
          }, 450);

          post({
            type: 'started',
            rate: outputRate,
            gumMs,
            audioGraphMs,
            reusedAudioContext,
            reusedMicStream
          }, generation);
        } catch (err) {
          if (sessionId !== activeSessionId) {
            cleanupStaleStream(acquiredStream);
            return;
          }
          capturePhase = 'idle';
          await teardownSessionAudio(sessionId);
          const msg = (err && err.name === 'NotAllowedError')
            ? 'Microphone denied — allow mic in Settings → Clear Dictation.'
            : ((err && err.message) ? err.message : 'Could not start microphone.');
          post({ type: 'error', message: msg }, generation);
        }
      }

      window.clearDictationStart = function (options) {
        const generation = Number(options && options.generation) || 0;
        startCaptureAsync(options).catch((err) => {
          const msg = (err && err.message) ? err.message : 'Could not start microphone.';
          post({ type: 'error', message: msg }, generation);
        });
        return true;
      };

      async function stopCaptureAsync(immediate, generation, keepMicReady) {
        const effectiveGen = generation !== undefined ? generation : activeGeneration;
        const wasRecording = (capturePhase === 'recording');
        if (immediate || !wasRecording) {
          // Invalidate any in-flight startCaptureAsync immediately so getUserMedia/resume aborts cleanly.
          activeSessionId += 1;
        }
        const sessionId = activeSessionId;
        capturePhase = (wasRecording && !immediate) ? 'draining' : 'idle';
        clearInterruptionTimer();
        clearFirstFrameWatchdog();

        if (wasRecording && !immediate) {
          // Brief drain so the final syllable in hardware audio buffers (~8–16 ms) is captured before flush.
          await new Promise((resolve) => setTimeout(resolve, 20));

          if (sessionId === activeSessionId) {
            if (workletNode) {
              await new Promise((resolve) => {
                flushResolver = resolve;
                const safety = setTimeout(() => {
                  if (flushResolver) {
                    const r = flushResolver;
                    flushResolver = null;
                    r();
                  }
                }, 90);
                const originalResolve = flushResolver;
                flushResolver = () => {
                  clearTimeout(safety);
                  originalResolve();
                };
                try {
                  workletNode.port.postMessage({ type: 'flush' });
                } catch (_) {
                  if (flushResolver) {
                    const r = flushResolver;
                    flushResolver = null;
                    r();
                  }
                }
              });
            } else if (scriptFlushFn) {
              try { scriptFlushFn(); } catch (_) {}
            }
          }
        }

        const isHidden = (typeof document !== 'undefined' && document.hidden);
        if (sessionId === activeSessionId) {
          const liveTrack = mediaStream && mediaStream.getAudioTracks()[0];
          const canEnterStandby = Boolean(keepMicReady) && wasRecording && !immediate && !pendingIdleReset && !isHidden && trackCanFlow(liveTrack);
          if (canEnterStandby) {
            // Disconnect all audio processor nodes so zero audio is read or buffered while idle,
            // while keeping mediaStream and AudioContext warm for near-instant back-to-back starts.
            disconnectAudioNodes();
            capturePhase = 'standby';
            const standbyStream = mediaStream;
            liveTrack.onmute = null;
            liveTrack.onunmute = null;
            liveTrack.onended = () => {
              if (capturePhase === 'standby' && sessionId === activeSessionId && mediaStream === standbyStream) {
                capturePhase = 'idle';
                disconnectAndStopTracks();
                suspendAudioContextAsync(sessionId);
                post({ type: 'standbyEnded' }, 0);
              }
            };
            post({ type: 'stopped', micHot: true }, effectiveGen);
            return;
          }
          // Synchronously disconnect audio nodes and release mic tracks before notifying Swift,
          // then suspend (or close if an idle reset was deferred) asynchronously so STT starts immediately.
          disconnectAndStopTracks();
          capturePhase = 'idle';
        }
        if (!immediate) {
          post({ type: 'stopped', micHot: false }, effectiveGen);
        }
        if (sessionId === activeSessionId) {
          if (pendingIdleReset || (immediate && audioCtxInitPromise) || isHidden) {
            pendingIdleReset = false;
            discardAudioContext(audioCtx);
          } else {
            suspendAudioContextAsync(sessionId);
          }
        }
      }

      window.clearDictationStop = function (immediate, generation, keepMicReady) {
        const effectiveGen = generation !== undefined ? generation : activeGeneration;
        stopCaptureAsync(immediate, effectiveGen, keepMicReady).catch(() => {
          if (!immediate) {
            post({ type: 'stopped', micHot: false }, effectiveGen);
          }
        });
        return true;
      };

      document.addEventListener('visibilitychange', () => {
        if (document.hidden) {
          window.clearDictationResetAudioContext();
        }
      });

      // Prewarm AudioWorklet blob URL immediately on HTML parse (eliminates Swift -> JS IPC round-trip).
      window.clearDictationPrewarm();
    })();
    </script>
    </body>
    </html>
    """
}
