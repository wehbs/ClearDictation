import ClearDictationKit
import Foundation
import os
import UIKit
import WebKit

/// Captures 16-bit mono PCM audio inside the keyboard extension using an invisible `WKWebView`
/// (`getUserMedia` + `AudioWorkletNode` with `ScriptProcessorNode` fallback) and streams chunks
/// directly into `AudioWAVWriter`.
@MainActor
final class KeyboardWebCapture: NSObject {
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

    private static let messageHandlerName = "capture"
    private static let captureBaseURL = URL(string: "https://keyboard.cleardictation.local/")!
    private static let minimumPrewarmMemoryBytes = 24 * 1024 * 1024

    private weak var hostView: UIView?
    private var webView: WKWebView?
    private var userContentController: WKUserContentController?

    private var isPageLoaded = false
    private var isLoadingPage = false
    private var pageReadyContinuations: [CheckedContinuation<Void, Error>] = []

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

    static var hasPrewarmMemoryHeadroom: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return os_proc_available_memory() >= minimumPrewarmMemoryBytes
        #endif
    }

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
    func prewarmIfPermitted(hasFullAccess: Bool) {
        guard hasFullAccess, Self.hasPrewarmMemoryHeadroom else { return }
        guard hostView != nil else { return }
        ensureWebViewLoaded()
    }

    /// Starts microphone capture inside the `WKWebView` and streams PCM chunks to a temp `.wav`.
    /// `onLive` fires the instant the first real hardware audio frame arrives from CoreAudio.
    func startCapture(
        voiceIsolation: Bool,
        onLive: @escaping @MainActor () -> Void,
        onLevel: @escaping @MainActor (Float) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) async throws {
        guard hostView != nil else {
            throw CaptureError.notAttached
        }

        // Clean up any leftover capture state first.
        if isCapturing || startContinuation != nil {
            cancelCapture()
        }

        captureGeneration &+= 1
        let generation = captureGeneration

        try await awaitPageReady()
        guard generation == captureGeneration else {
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
        isCapturing = true

        let jsCommand = "void window.clearDictationStart({ voiceIsolation: \(voiceIsolation ? "true" : "false") }); true;"

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            startContinuation = continuation

            startTimeoutTask?.cancel()
            startTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard let self, self.captureGeneration == generation else { return }
                self.finishStart(with: .failure(CaptureError.startTimedOut))
            }

            webView.evaluateJavaScript(jsCommand) { [weak self] _, error in
                Task { @MainActor [weak self] in
                    guard let self, self.captureGeneration == generation else { return }
                    if let error {
                        self.finishStart(with: .failure(CaptureError.startFailed(error.localizedDescription)))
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
                    guard let self, self.captureGeneration == generation else { return }
                    self.finishStop()
                }

                webView.evaluateJavaScript("void window.clearDictationStop(); true;") { [weak self] _, error in
                    if error != nil {
                        Task { @MainActor [weak self] in
                            self?.finishStop()
                        }
                    }
                }
            }
        }

        let result: CaptureResult?
        if let writer = wavWriter {
            let stats = writer.finish()
            result = CaptureResult(
                wavURL: writer.url,
                frames: stats.frames,
                durationSeconds: stats.durationSeconds
            )
        } else {
            if let pendingWavURL {
                try? FileManager.default.removeItem(at: pendingWavURL)
            }
            result = nil
        }

        clearSessionReferences()
        return result
    }

    /// Immediately cancels active capture and discards any buffered audio file.
    func cancelCapture() {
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

        if let webView, isPageLoaded {
            webView.evaluateJavaScript("void window.clearDictationStop(true); true;", completionHandler: nil)
        }

        if let writer = wavWriter {
            writer.discard()
        } else if let pendingWavURL {
            try? FileManager.default.removeItem(at: pendingWavURL)
        }

        clearSessionReferences()
    }

    /// Releases the `WKWebView` (e.g., on memory warning while idle or view controller deallocation).
    func teardown() {
        cancelCapture()
        failPageReadyContinuations(with: CaptureError.cancelled)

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

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pageReadyContinuations.append(continuation)
        }
    }

    private func resumePageReadyContinuations() {
        let pending = pageReadyContinuations
        pageReadyContinuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    private func failPageReadyContinuations(with error: Error) {
        let pending = pageReadyContinuations
        pageReadyContinuations.removeAll()
        for continuation in pending {
            continuation.resume(throwing: error)
        }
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

        switch type {
        case "started":
            let sampleRate = (payload["rate"] as? Double) ?? Double(payload["rate"] as? Int ?? 16000)
            guard let url = pendingWavURL else {
                finishStart(with: .failure(CaptureError.cancelled))
                return
            }
            do {
                wavWriter = try AudioWAVWriter(url: url, sampleRate: sampleRate)
                let generation = captureGeneration
                liveFallbackTask?.cancel()
                liveFallbackTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(350))
                    guard let self, self.captureGeneration == generation else { return }
                    self.notifyLiveIfNeeded()
                }
                finishStart(with: .success(()))
            } catch {
                isCapturing = false
                finishStart(with: .failure(CaptureError.writerCreationFailed(error.localizedDescription)))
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
            }
            if isCapturing {
                let peakDouble = (payload["peak"] as? Double) ?? 0
                let clamped = Float(min(max(peakDouble, 0), 1))
                onLevelCallback?(clamped)
            }

        case "stopped":
            finishStop()

        case "error":
            let messageText = (payload["message"] as? String) ?? "Microphone capture error."
            if startContinuation != nil {
                isCapturing = false
                finishStart(with: .failure(CaptureError.startFailed(messageText)))
            } else if isCapturing {
                isCapturing = false
                let errorCallback = onErrorCallback
                if let writer = wavWriter {
                    writer.discard()
                }
                clearSessionReferences()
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
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoadingPage = false
        isPageLoaded = true
        webView.evaluateJavaScript("void window.clearDictationPrewarm(); true;", completionHandler: nil)
        resumePageReadyContinuations()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoadingPage = false
        isPageLoaded = false
        failPageReadyContinuations(with: CaptureError.pageLoadFailed(error.localizedDescription))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoadingPage = false
        isPageLoaded = false
        failPageReadyContinuations(with: CaptureError.pageLoadFailed(error.localizedDescription))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isPageLoaded = false
        isLoadingPage = false
        failPageReadyContinuations(with: CaptureError.webContentTerminated)

        if startContinuation != nil {
            isCapturing = false
            finishStart(with: .failure(CaptureError.webContentTerminated))
        } else if isCapturing {
            isCapturing = false
            let callback = onErrorCallback
            wavWriter?.discard()
            clearSessionReferences()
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
      let isRecording = false;
      let mediaStream = null;
      let audioCtx = null;
      let workletModuleLoaded = false;
      let sourceNode = null;
      let sinkNode = null;
      let workletNode = null;
      let scriptNode = null;
      let workletBlobURL = null;
      let interruptionTimer = null;
      let flushResolver = null;
      let scriptFlushFn = null;

      function post(payload) {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.capture) {
            window.webkit.messageHandlers.capture.postMessage(payload);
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

      function postPCM(int16Array, peak) {
        if (!int16Array || int16Array.length === 0) return;
        post({
          type: 'pcm',
          data: int16ToBase64(int16Array),
          peak: Math.min(1, Math.max(0, Number.isFinite(peak) ? peak : 0))
        });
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
              this.phase = 0;
              this.lastSample = 0;
              this.hasLast = false;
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
              if (this.outIndex >= this.chunkSize) {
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

              if (Math.abs(this.ratio - 1) < 1e-6) {
                for (let i = 0; i < channel.length; i++) {
                  this.pushSample(channel[i]);
                }
                return true;
              }

              // Exact linear interpolation resampling with continuous phase across blocks.
              const len = channel.length;
              let pos = this.phase;
              while (pos < len - 1) {
                let interpolated;
                if (pos < 0) {
                  const frac = pos + 1;
                  interpolated = this.lastSample + (channel[0] - this.lastSample) * frac;
                } else {
                  const idx = Math.floor(pos);
                  const frac = pos - idx;
                  interpolated = channel[idx] + (channel[idx + 1] - channel[idx]) * frac;
                }
                this.pushSample(interpolated);
                pos += this.ratio;
              }
              this.phase = pos - len;
              this.lastSample = channel[len - 1];
              return true;
            }
          }
          registerProcessor('cleardictation-processor', ClearDictationProcessor);
        `;
      }

      function attachScriptProcessorFallback(ctx, source, sink, outputRate, sessionId) {
        const ratio = ctx.sampleRate / outputRate;
        let outBuffer = new Int16Array(CHUNK_SAMPLES);
        let outIndex = 0;
        let peak = 0;
        let phase = 0;
        let lastSample = 0;
        let hasLast = false;

        function pushSample(sample) {
          const abs = sample < 0 ? -sample : sample;
          if (abs > peak) peak = abs;
          const clamped = Math.max(-1, Math.min(1, sample));
          outBuffer[outIndex++] = clamped < 0 ? Math.round(clamped * 32768) : Math.round(clamped * 32767);
          if (outIndex >= CHUNK_SAMPLES) {
            const payload = outBuffer.slice(0, outIndex);
            const currentPeak = peak;
            outIndex = 0;
            peak = 0;
            postPCM(payload, currentPeak);
          }
        }

        const processor = ctx.createScriptProcessor(4096, 1, 1);
        let sentLive = false;
        processor.onaudioprocess = (event) => {
          if (sessionId !== activeSessionId) return;
          const channel = event.inputBuffer.getChannelData(0);
          if (!channel || channel.length === 0) return;

          if (!sentLive) {
            sentLive = true;
            post({ type: 'live' });
          }

          if (Math.abs(ratio - 1) < 1e-6) {
            for (let i = 0; i < channel.length; i++) {
              pushSample(channel[i]);
            }
            return;
          }

          const len = channel.length;
          let pos = phase;
          while (pos < len - 1) {
            let interpolated;
            if (pos < 0) {
              const frac = pos + 1;
              interpolated = lastSample + (channel[0] - lastSample) * frac;
            } else {
              const idx = Math.floor(pos);
              const frac = pos - idx;
              interpolated = channel[idx] + (channel[idx + 1] - channel[idx]) * frac;
            }
            pushSample(interpolated);
            pos += ratio;
          }
          phase = pos - len;
          lastSample = channel[len - 1];
        };

        source.connect(processor);
        processor.connect(sink);
        scriptNode = processor;

        scriptFlushFn = () => {
          if (outIndex > 0) {
            const payload = outBuffer.slice(0, outIndex);
            const currentPeak = peak;
            outIndex = 0;
            peak = 0;
            postPCM(payload, currentPeak);
          }
        };
      }

      async function ensureAudioContext() {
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
            if (!workletBlobURL) {
              const blob = new Blob([makeWorkletSource()], { type: 'application/javascript' });
              workletBlobURL = URL.createObjectURL(blob);
            }
            await audioCtx.audioWorklet.addModule(workletBlobURL);
            workletModuleLoaded = true;
          } catch (_) {
            workletModuleLoaded = false;
          }
        }

        return audioCtx;
      }

      window.clearDictationPrewarm = function () {
        ensureAudioContext()
          .then((ctx) => {
            if (ctx && ctx.state === 'running' && !isRecording) {
              return ctx.suspend();
            }
          })
          .catch(() => {});
        return true;
      };

      async function teardownSessionAudio() {
        if (interruptionTimer) {
          clearInterval(interruptionTimer);
          interruptionTimer = null;
        }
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
        if (mediaStream) {
          try {
            mediaStream.getTracks().forEach((track) => {
              track.onended = null;
              track.stop();
            });
          } catch (_) {}
          mediaStream = null;
        }
        if (audioCtx && audioCtx.state === 'running') {
          try { audioCtx.onstatechange = null; } catch (_) {}
          try { await audioCtx.suspend(); } catch (_) {}
        }
      }

      async function startCaptureAsync(options) {
        const sessionId = ++activeSessionId;
        isRecording = false;
        await teardownSessionAudio();

        if (sessionId !== activeSessionId) return;

        const voiceIsolation = Boolean(options && options.voiceIsolation);

        try {
          if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
            throw new Error('Microphone capture is unavailable in this keyboard.');
          }

          // Kick off AudioContext + Worklet prep in parallel with getUserMedia hardware spinup.
          const ctxPromise = ensureAudioContext();
          const stream = await navigator.mediaDevices.getUserMedia({
            audio: {
              channelCount: 1,
              echoCancellation: voiceIsolation,
              noiseSuppression: voiceIsolation,
              autoGainControl: false
            }
          });

          if (sessionId !== activeSessionId) {
            stream.getTracks().forEach((t) => t.stop());
            return;
          }

          mediaStream = stream;

          const audioTrack = stream.getAudioTracks()[0];
          if (audioTrack) {
            audioTrack.onended = () => {
              if (isRecording && sessionId === activeSessionId) {
                isRecording = false;
                teardownSessionAudio().then(() => {
                  post({ type: 'error', message: 'Microphone was interrupted.' });
                });
              }
            };
          }

          const ctx = await ctxPromise;

          if (sessionId !== activeSessionId) {
            stream.getTracks().forEach((t) => t.stop());
            return;
          }

          if (ctx.state === 'suspended' || ctx.state === 'interrupted') {
            try {
              await ctx.resume();
            } catch (_) {
              try { await ctx.close(); } catch (_) {}
              audioCtx = null;
              sinkNode = null;
              workletModuleLoaded = false;
              const freshCtx = await ensureAudioContext();
              if (freshCtx.state === 'suspended' || freshCtx.state === 'interrupted') {
                await freshCtx.resume();
              }
            }
          }
          const activeCtx = audioCtx || ctx;

          // If prewarm ran before gesture and worklet failed to load while suspended, retry once now.
          if (!workletModuleLoaded && activeCtx.audioWorklet && typeof AudioWorkletNode !== 'undefined') {
            try {
              if (!workletBlobURL) {
                const blob = new Blob([makeWorkletSource()], { type: 'application/javascript' });
                workletBlobURL = URL.createObjectURL(blob);
              }
              await activeCtx.audioWorklet.addModule(workletBlobURL);
              workletModuleLoaded = true;
            } catch (_) {
              workletModuleLoaded = false;
            }
          }

          const outputRate = activeCtx.sampleRate > TARGET_RATE ? TARGET_RATE : activeCtx.sampleRate;
          sourceNode = activeCtx.createMediaStreamSource(stream);
          if (!sinkNode) {
            sinkNode = activeCtx.createGain();
            sinkNode.gain.value = 0;
            sinkNode.connect(activeCtx.destination);
          }

          let usingWorklet = false;
          if (workletModuleLoaded) {
            try {
              const node = new AudioWorkletNode(activeCtx, 'cleardictation-processor', {
                numberOfInputs: 1,
                numberOfOutputs: 1,
                channelCount: 1,
                processorOptions: {
                  inputRate: activeCtx.sampleRate,
                  targetRate: outputRate,
                  chunkSize: CHUNK_SAMPLES
                }
              });

              node.port.onmessage = (event) => {
                if (sessionId !== activeSessionId) return;
                const data = event.data;
                if (!data) return;
                if (data.type === 'live') {
                  post({ type: 'live' });
                } else if (data.type === 'chunk' && data.buffer) {
                  postPCM(new Int16Array(data.buffer), data.peak);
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
              usingWorklet = true;
            } catch (_) {
              usingWorklet = false;
            }
          }

          if (!usingWorklet) {
            attachScriptProcessorFallback(activeCtx, sourceNode, sinkNode, outputRate, sessionId);
          }

          isRecording = true;

          // Lightweight 250ms interruption watcher to resume AudioContext after system sounds/alerts.
          interruptionTimer = setInterval(() => {
            if (!isRecording || sessionId !== activeSessionId || !audioCtx) return;
            if (audioCtx.state === 'suspended' || audioCtx.state === 'interrupted') {
              audioCtx.resume().catch(() => {});
            }
          }, 250);

          activeCtx.onstatechange = () => {
            if (!isRecording || sessionId !== activeSessionId || !audioCtx) return;
            if (audioCtx.state === 'suspended' || audioCtx.state === 'interrupted') {
              audioCtx.resume().catch(() => {});
            }
          };

          post({ type: 'started', rate: outputRate });
        } catch (err) {
          isRecording = false;
          await teardownSessionAudio();
          const msg = (err && err.name === 'NotAllowedError')
            ? 'Microphone permission denied. Allow mic access for Clear Dictation.'
            : ((err && err.message) ? err.message : 'Could not start microphone.');
          post({ type: 'error', message: msg });
        }
      }

      window.clearDictationStart = function (options) {
        startCaptureAsync(options).catch((err) => {
          const msg = (err && err.message) ? err.message : 'Could not start microphone.';
          post({ type: 'error', message: msg });
        });
        return true;
      };

      async function stopCaptureAsync(immediate) {
        const sessionId = activeSessionId;
        const wasRecording = isRecording;
        isRecording = false;

        if (interruptionTimer) {
          clearInterval(interruptionTimer);
          interruptionTimer = null;
        }

        if (wasRecording && !immediate) {
          // Brief drain so the final syllable in hardware audio buffers is captured before flush.
          await new Promise((resolve) => setTimeout(resolve, 90));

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
                }, 160);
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

        await teardownSessionAudio();
        if (!immediate) {
          post({ type: 'stopped' });
        }
      }

      window.clearDictationStop = function (immediate) {
        stopCaptureAsync(immediate).catch(() => {
          if (!immediate) {
            post({ type: 'stopped' });
          }
        });
        return true;
      };
    })();
    </script>
    </body>
    </html>
    """
}
