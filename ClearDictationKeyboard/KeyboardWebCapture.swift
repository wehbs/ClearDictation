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
    func attach(to view: UIView)
    func prewarmIfPermitted(hasFullAccess: Bool, onReady: (@MainActor () -> Void)?)
    func startCapture(
        onLive: @escaping @MainActor () -> Void,
        onLevel: @escaping @MainActor (Float) -> Void,
        onError: @escaping @MainActor (String) -> Void,
        onPCMChunk: (@MainActor (Data, Double) -> Void)?
    ) async throws
    func stopCapture() async -> KeyboardWebCapture.CaptureResult?
    func cancelCapture()
    func teardown()
}

extension KeyboardAudioCapturing {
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
    struct CaptureResult: Sendable {
        let wavURL: URL
        let frames: Int64
        let durationSeconds: Double
    }

    enum CaptureError: LocalizedError {
        case notAttached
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

    private weak var hostView: UIView?
    private var webView: WKWebView?
    private var userContentController: WKUserContentController?

    private var isPageLoaded = false
    private var isLoadingPage = false
    private var pageReadyWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var onPrewarmReady: (@MainActor () -> Void)?

    private var isCapturing = false
    private var didNotifyLive = false
    private var captureGeneration: UInt64 = 0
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
        hostView = view
        guard let existing = webView else { return }
        if existing.superview !== view {
            existing.removeFromSuperview()
            installWebView(existing, in: view)
        }
    }

    /// Pre-warms the capture `WKWebView` when Full Access is granted and the extension has
    /// sufficient memory headroom (>= 24 MB) so Hold-to-Talk starts near-instantly.
    /// Invokes `onReady` once the page is ready so downstream warmups can sequence cleanly.
    func prewarmIfPermitted(hasFullAccess: Bool, onReady: (@MainActor () -> Void)? = nil) {
        guard hasFullAccess else { return }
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

        // Clean up any leftover capture state first.
        if isBusy {
            cancelCapture()
        }

        captureGeneration &+= 1
        let generation = captureGeneration

        try await awaitPageReady()
        guard generation == captureGeneration, !Task.isCancelled else {
            throw CaptureError.cancelled
        }

        guard let webView else {
            throw CaptureError.notAttached
        }

        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleardictation-\(UUID().uuidString).wav")

        pendingWavURL = wavURL
        wavWriter = nil
        didNotifyLive = false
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
        guard isCapturing || wavWriter != nil else { return nil }
        let generation = captureGeneration
        isCapturing = false

        // Fail any still-pending start handshake cleanly.
        finishStart(with: .failure(CaptureError.cancelled))

        if let webView, isPageLoaded {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                stopContinuation = continuation

                stopTimeoutTask?.cancel()
                stopTimeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(900))
                    guard let self,
                          !Task.isCancelled,
                          self.captureGeneration == generation,
                          self.stopContinuation != nil else { return }
                    self.finishStop()
                }

                webView.evaluateJavaScript("void window.clearDictationStop(false, \(generation)); true;") { [weak self] _, error in
                    if error != nil {
                        Task { @MainActor [weak self] in
                            guard let self, self.captureGeneration == generation else { return }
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
        clearSessionReferences()

        if let writer {
            // Offload WAV header flush off @MainActor so keyboard UI stays responsive.
            let stats = await Task.detached(priority: .userInitiated) {
                writer.finish()
            }.value
            return CaptureResult(
                wavURL: writer.url,
                frames: stats.frames,
                durationSeconds: stats.durationSeconds
            )
        } else {
            if let pendingURL {
                try? FileManager.default.removeItem(at: pendingURL)
            }
            return nil
        }
    }

    /// Immediately cancels active capture and discards any buffered audio file.
    func cancelCapture() {
        Self.logger.notice("cancelCapture gen=\(self.captureGeneration, privacy: .public) capturing=\(self.isCapturing, privacy: .public) hasStart=\(self.startContinuation != nil, privacy: .public)")
        captureGeneration &+= 1
        isCapturing = false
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
        wavWriter = nil
        pendingWavURL = nil
        onLiveCallback = nil
        onLevelCallback = nil
        onErrorCallback = nil
        onPCMChunkCallback = nil
    }

    private func stopJSFireAndForget() {
        if let webView, isPageLoaded {
            webView.evaluateJavaScript("void window.clearDictationStop(true); true;", completionHandler: nil)
        }
    }

    private func notifyLiveIfNeeded() {
        guard isCapturing, !didNotifyLive else { return }
        didNotifyLive = true
        liveFallbackTask?.cancel()
        liveFallbackTask = nil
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
            let sampleRate = (payload["rate"] as? Double) ?? Double(payload["rate"] as? Int ?? 16000)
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
                    // Never `await` evaluateJavaScript on a potentially wedged WebContent process.
                    self.stopJSFireAndForget()
                    if let writer {
                        Task.detached(priority: .utility) { writer.discard() }
                    }
                    errorCallback?("Microphone didn't receive audio — try again.")
                }
                finishStart(with: .success(()))
            } catch {
                abortStart(with: CaptureError.writerCreationFailed(error.localizedDescription), stopJS: true)
            }

        case "live":
            notifyLiveIfNeeded()

        case "pcm":
            notifyLiveIfNeeded()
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
            guard isCapturing, let peak = payload["peak"] as? Double else { return }
            onLevelCallback?(Float(min(max(peak, 0), 1)))

        case "stopped":
            finishStop()

        case "error":
            let messageText = (payload["message"] as? String) ?? "Microphone capture error."
            if startContinuation != nil {
                abortStart(with: CaptureError.startFailed(messageText), stopJS: false)
            } else if isCapturing {
                isCapturing = false
                let errorCallback = onErrorCallback
                let writer = wavWriter
                clearSessionReferences()
                if let writer {
                    Task.detached(priority: .utility) { writer.discard() }
                }
                errorCallback?(messageText)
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
        isPageLoaded = false
        isLoadingPage = false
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
      let isRecording = false;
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
              this.outBuffer = new Int16Array(this.chunkSize);
              this.outIndex = 0;
              this.peak = 0;
              this.accum = 0;
              this.weightRemaining = this.ratio;
              this.stopped = false;
              this.sentLive = false;
              this.blockCount = 0;

              this.port.onmessage = (event) => {
                if (event.data && event.data.type === 'flush') {
                  this.flushRemaining();
                  this.stopped = true;
                  this.port.postMessage({ type: 'flushed' });
                }
              };
            }

            pushSample(sample) {
              const abs = sample < 0 ? -sample : sample;
              if (abs > this.peak) this.peak = abs;
              const clamped = Math.max(-1, Math.min(1, sample));
              this.outBuffer[this.outIndex++] = clamped < 0 ? Math.round(clamped * 32768) : Math.round(clamped * 32767);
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

            flushRemaining() {
              if (this.outIndex > 0) {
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

              if (!this.sentLive) {
                this.blockCount += 1;
                let hasEnergy = false;
                for (let i = 0; i < channel.length; i += 8) {
                  if (channel[i] > 1e-6 || channel[i] < -1e-6) {
                    hasEnergy = true;
                    break;
                  }
                }
                if (hasEnergy || this.blockCount >= 2) {
                  this.sentLive = true;
                  this.port.postMessage({ type: 'live' });
                }
              }

              if (this.ratio <= 1.0 + 1e-6) {
                for (let i = 0; i < channel.length; i++) {
                  this.pushSample(channel[i]);
                }
                return true;
              }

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

      function ensureAudioContext() {
        if (audioCtxInitPromise) {
          return audioCtxInitPromise;
        }
        audioCtxInitPromise = (async () => {
          const AudioCtx = window.AudioContext || window.webkitAudioContext;
          if (!audioCtx || audioCtx.state === 'closed') {
            workletModuleLoaded = false;
            try {
              audioCtx = new AudioCtx({ sampleRate: TARGET_RATE });
            } catch (_) {
              audioCtx = new AudioCtx();
            }
            sinkNode = audioCtx.createGain();
            sinkNode.gain.value = 0;
            sinkNode.connect(audioCtx.destination);
          }

          if (!workletModuleLoaded && audioCtx.audioWorklet && typeof AudioWorkletNode !== 'undefined') {
            try {
              const url = ensureWorkletBlobURL();
              if (url) {
                await audioCtx.audioWorklet.addModule(url);
                workletModuleLoaded = true;
              }
            } catch (_) {
              workletModuleLoaded = false;
            }
          }

          return audioCtx;
        })();
        audioCtxInitPromise.finally(() => {
          audioCtxInitPromise = null;
        });
        return audioCtxInitPromise;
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
            t.stop();
          });
        } catch (_) {}
      }

      async function startCaptureAsync(options) {
        const sessionId = ++activeSessionId;
        const generation = Number(options && options.generation) || 0;
        activeGeneration = generation;
        isRecording = false;
        // Synchronously detach any prior nodes/tracks without waiting for a redundant suspend()
        // right before we resume AudioContext; overlap any prior pendingSuspendPromise with getUserMedia.
        disconnectAndStopTracks();

        if (sessionId !== activeSessionId) return;

        let acquiredStream = null;

        try {
          if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
            throw new Error('Microphone capture is unavailable in this keyboard.');
          }

          // Obtain microphone stream FIRST so iOS activates the recording audio session before
          // creating/resuming AudioContext (prevents WebKit from parking AudioContext in 'suspended').
          const stream = await navigator.mediaDevices.getUserMedia({
            audio: {
              channelCount: 1,
              echoCancellation: false,
              noiseSuppression: false,
              autoGainControl: false
            }
          });
          acquiredStream = stream;

          if (sessionId !== activeSessionId) {
            cleanupStaleStream(acquiredStream);
            return;
          }

          mediaStream = stream;

          const audioTrack = stream.getAudioTracks()[0];
          if (audioTrack) {
            if (audioTrack.readyState === 'ended') {
              throw new Error('Microphone was interrupted.');
            }
            audioTrack.onended = () => {
              if (sessionId === activeSessionId) {
                isRecording = false;
                teardownSessionAudio(sessionId).then(() => {
                  if (sessionId === activeSessionId) {
                    post({ type: 'error', message: 'Microphone was interrupted.' }, generation);
                  }
                });
              }
            };
          }

          if (pendingSuspendPromise) {
            try { await pendingSuspendPromise; } catch (_) {}
          }
          if (sessionId !== activeSessionId) {
            cleanupStaleStream(acquiredStream);
            return;
          }

          let ctx = await ensureAudioContext();
          if (sessionId !== activeSessionId) {
            cleanupStaleStream(acquiredStream);
            return;
          }

          // Verify AudioContext ACTUALLY reaches 'running' (on iOS WebKit, resume() can resolve
          // silently while leaving a pre-existing context wedged in 'suspended'/'interrupted').
          let isRunning = await resumeWithTimeout(ctx, 350);
          if (sessionId !== activeSessionId) {
            cleanupStaleStream(acquiredStream);
            return;
          }
          if (!isRunning) {
            const closingCtx = ctx;
            if (audioCtx === closingCtx) {
              audioCtx = null;
              sinkNode = null;
              workletModuleLoaded = false;
            }
            try { await closingCtx.close(); } catch (_) {}
            if (sessionId !== activeSessionId) {
              cleanupStaleStream(acquiredStream);
              return;
            }
            ctx = await ensureAudioContext();
            if (sessionId !== activeSessionId) {
              cleanupStaleStream(acquiredStream);
              return;
            }
            await resumeWithTimeout(ctx, 350);
            if (sessionId !== activeSessionId) {
              cleanupStaleStream(acquiredStream);
              return;
            }
          }

          const activeCtx = audioCtx || ctx;

          // If worklet didn't load earlier while suspended, retry once now that the context is running.
          if (!workletModuleLoaded && activeCtx.audioWorklet && typeof AudioWorkletNode !== 'undefined') {
            try {
              const url = ensureWorkletBlobURL();
              if (url) {
                await activeCtx.audioWorklet.addModule(url);
                if (audioCtx === activeCtx) {
                  workletModuleLoaded = true;
                }
              }
            } catch (_) {
              if (audioCtx === activeCtx) {
                workletModuleLoaded = false;
              }
            }
          }

          if (sessionId !== activeSessionId) {
            cleanupStaleStream(acquiredStream);
            return;
          }
          if (audioTrack && audioTrack.readyState === 'ended') {
            throw new Error('Microphone was interrupted.');
          }

          let receivedFirstAudio = false;
          const markFirstAudio = () => {
            if (!receivedFirstAudio) {
              receivedFirstAudio = true;
              clearFirstFrameWatchdog();
            }
          };

          const attachProcessor = (targetCtx, outputRate, forceScriptProcessor) => {
            sourceNode = targetCtx.createMediaStreamSource(stream);
            if (!sinkNode) {
              sinkNode = targetCtx.createGain();
              sinkNode.gain.value = 0;
              sinkNode.connect(targetCtx.destination);
            }

            if (workletModuleLoaded && !forceScriptProcessor) {
              const node = new AudioWorkletNode(targetCtx, 'cleardictation-processor', {
                numberOfInputs: 1,
                numberOfOutputs: 1,
                channelCount: 1,
                processorOptions: {
                  inputRate: targetCtx.sampleRate,
                  targetRate: outputRate,
                  chunkSize: CHUNK_SAMPLES
                }
              });

              node.port.onmessage = (event) => {
                if (sessionId !== activeSessionId) return;
                const data = event.data;
                if (!data) return;
                if (data.type === 'live') {
                  markFirstAudio();
                  post({ type: 'live' }, generation);
                } else if (data.type === 'level') {
                  post({ type: 'level', peak: data.peak }, generation);
                } else if (data.type === 'chunk' && data.buffer) {
                  markFirstAudio();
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
            } else if (typeof targetCtx.createScriptProcessor === 'function') {
              // Fallback for WebKit contexts where blob AudioWorklet modules stall or are unavailable.
              const ratio = targetCtx.sampleRate / outputRate;
              const invRatio = 1.0 / ratio;
              // Keep fallback callbacks within a 50 ms meter interval at common rates.
              const bufferFrames = targetCtx.sampleRate >= 44100 ? 2048 : targetCtx.sampleRate >= 22050 ? 1024 : 512;
              const outBuffer = new Int16Array(CHUNK_SAMPLES);
              let outIndex = 0;
              let peak = 0;
              let accum = 0;
              let weightRemaining = ratio;
              let sentLive = false;

              const pushSample = (sample) => {
                const abs = sample < 0 ? -sample : sample;
                if (abs > peak) peak = abs;
                const clamped = Math.max(-1, Math.min(1, sample));
                outBuffer[outIndex++] = clamped < 0 ? Math.round(clamped * 32768) : Math.round(clamped * 32767);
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

              const processor = targetCtx.createScriptProcessor(bufferFrames, 1, 1);
              processor.onaudioprocess = (event) => {
                if (sessionId !== activeSessionId) return;
                const channel = event.inputBuffer.getChannelData(0);
                if (!channel || channel.length === 0) return;
                if (!sentLive) {
                  sentLive = true;
                  markFirstAudio();
                  post({ type: 'live' }, generation);
                }
                if (ratio <= 1.0 + 1e-6) {
                  for (let i = 0; i < channel.length; i++) {
                    pushSample(channel[i]);
                  }
                  return;
                }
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
              };

              sourceNode.connect(processor);
              processor.connect(sinkNode);
              scriptNode = processor;
              scriptFlushFn = () => {
                if (outIndex > 0) {
                  const payload = outBuffer.slice(0, outIndex);
                  const currentPeak = peak;
                  outIndex = 0;
                  peak = 0;
                  postPCM(payload, currentPeak, generation);
                }
              };
            } else {
              throw new Error('Audio capture processor is unavailable.');
            }
          };

          const outputRate = activeCtx.sampleRate > TARGET_RATE ? TARGET_RATE : activeCtx.sampleRate;
          attachProcessor(activeCtx, outputRate, false);

          isRecording = true;

          const startRecoveryTimer = () => {
            if (interruptionTimer) return;
            interruptionTimer = setInterval(() => {
              if (!isRecording || sessionId !== activeSessionId || !audioCtx) {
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
              if (!isRecording || sessionId !== activeSessionId || !audioCtx) {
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

          // Self-healing watchdog: if AudioWorklet hasn't produced its first audio block within 450 ms,
          // rebuild a fresh AudioContext on the already-open MediaStream and fall back to ScriptProcessor.
          firstFrameWatchdog = setTimeout(async () => {
            firstFrameWatchdog = null;
            if (!isRecording || sessionId !== activeSessionId || receivedFirstAudio || !mediaStream) {
              return;
            }
            const stalledWorklet = Boolean(workletNode);
            disconnectAudioNodes();
            if (audioCtx) {
              const closingCtx = audioCtx;
              audioCtx = null;
              sinkNode = null;
              workletModuleLoaded = false;
              try { await closingCtx.close(); } catch (_) {}
            }
            if (!isRecording || sessionId !== activeSessionId || !mediaStream) return;
            try {
              const recoveredCtx = await ensureAudioContext();
              await resumeWithTimeout(recoveredCtx, 350);
              if (!isRecording || sessionId !== activeSessionId || !mediaStream) {
                if (audioCtx === recoveredCtx && !isRecording) {
                  suspendAudioContextAsync();
                }
                return;
              }
              const recoveredRate = recoveredCtx.sampleRate > TARGET_RATE ? TARGET_RATE : recoveredCtx.sampleRate;
              // Preserve the WAV writer's negotiated output rate by keeping TARGET_RATE when possible.
              attachProcessor(recoveredCtx, outputRate <= recoveredCtx.sampleRate ? outputRate : recoveredRate, stalledWorklet);
              bindStateChange(recoveredCtx);
              if (recoveredCtx.state !== 'running') {
                startRecoveryTimer();
              }
            } catch (_) {}
          }, 450);

          post({ type: 'started', rate: outputRate }, generation);
        } catch (err) {
          if (sessionId !== activeSessionId) {
            cleanupStaleStream(acquiredStream);
            return;
          }
          isRecording = false;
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

      async function stopCaptureAsync(immediate, generation) {
        const effectiveGen = generation !== undefined ? generation : activeGeneration;
        const wasRecording = isRecording;
        if (immediate || !wasRecording) {
          // Invalidate any in-flight startCaptureAsync immediately so getUserMedia/resume aborts cleanly.
          activeSessionId += 1;
        }
        const sessionId = activeSessionId;
        isRecording = false;
        clearInterruptionTimer();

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

        if (sessionId === activeSessionId) {
          // Synchronously disconnect audio nodes and release mic tracks before notifying Swift,
          // then suspend AudioContext asynchronously so STT starts immediately.
          disconnectAndStopTracks();
        }
        if (!immediate) {
          post({ type: 'stopped' }, effectiveGen);
        }
        if (sessionId === activeSessionId) {
          suspendAudioContextAsync(sessionId);
        }
      }

      window.clearDictationStop = function (immediate, generation) {
        const effectiveGen = generation !== undefined ? generation : activeGeneration;
        stopCaptureAsync(immediate, effectiveGen).catch(() => {
          if (!immediate) {
            post({ type: 'stopped' }, effectiveGen);
          }
        });
        return true;
      };

      // Prewarm AudioContext + AudioWorklet immediately on HTML parse (eliminates Swift -> JS IPC round-trip).
      window.clearDictationPrewarm();
    })();
    </script>
    </body>
    </html>
    """
}
